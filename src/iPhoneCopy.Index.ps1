# Persistent, device-independent copy plans. No Shell/COM objects are serialized.

function ConvertTo-IndexInteger($Value, [string]$Field) {
    if ($Value -isnot [byte] -and $Value -isnot [int16] -and $Value -isnot [int32] -and
        $Value -isnot [int64] -and $Value -isnot [uint16] -and $Value -isnot [uint32] -and
        $Value -isnot [uint64]) { throw "Invalid index: $Field must be a non-negative integer." }
    if ($Value -lt 0) { throw "Invalid index: $Field must be a non-negative integer." }
    [uint64]$Value
}

function Test-IndexPathPart($Value) {
    # Loaded names are used below the destination, including when replacing incomplete files.
    $null -eq (Get-FileNameProblem $Value)
}

function ConvertTo-ValidatedUnreadable($Value) {
    # Optional list of files left out because their names could not be read. Never used as paths.
    if ($null -eq $Value) { return , @() }
    if ($Value -isnot [array]) { throw 'Invalid index: Unreadable must be an array.' }
    $list = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in $Value) {
        $problem = if ($null -eq $entry) { 'missing entry' } else { Get-FileNameProblem $entry.Folder }
        if ($problem) { throw "Invalid index: unreadable file entry has an unsafe folder name ($problem)." }
        if ($null -ne $entry.Name -and $entry.Name -isnot [string]) { throw 'Invalid index: unreadable file name must be text.' }
        if ($entry.Reason -isnot [string]) { throw 'Invalid index: unreadable file entry needs a reason.' }
        $list.Add([pscustomobject]@{ Folder = $entry.Folder; Name = [string]$entry.Name; Size = (ConvertTo-IndexInteger $entry.Size 'Unreadable size'); Reason = $entry.Reason })
    }
    , $list.ToArray()
}

function ConvertTo-ValidatedIndex($Data, [switch]$SeparateUnusableNames) {
    # -SeparateUnusableNames moves entries with unusable file names (e.g. empty, from older scan
    # progress) to Unreadable instead of rejecting everything. Folder names are always checked.
    if ($null -eq $Data -or $Data.Format -cne 'DCIMRescue.PersistentIndex' -or
        (ConvertTo-IndexInteger $Data.Version 'Version') -ne 1) {
        throw 'Invalid or unsupported DCIM Rescue index format.'
    }
    $generated = [DateTimeOffset]::MinValue
    if ($Data.GeneratedAt -isnot [string] -or
        -not [DateTimeOffset]::TryParseExact($Data.GeneratedAt, 'o', [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$generated)) {
        throw 'Invalid index: GeneratedAt must be an ISO 8601 timestamp with a time zone.'
    }
    if ($Data.DeviceName -isnot [string] -or [string]::IsNullOrWhiteSpace($Data.DeviceName)) {
        throw 'Invalid index: missing device name.'
    }
    if ($Data.Files -isnot [array]) { throw 'Invalid index: Files must be an array.' }
    $count = ConvertTo-IndexInteger $Data.FileCount 'FileCount'
    $expectedBytes = ConvertTo-IndexInteger $Data.TotalBytes 'TotalBytes'
    if ($count -ne $Data.Files.Count) { throw 'Invalid index: file count does not match Files.' }
    $seen = @{}
    $files = New-Object 'System.Collections.Generic.List[object]'
    $unreadable = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in (ConvertTo-ValidatedUnreadable $Data.Unreadable)) { $unreadable.Add($entry) }
    [decimal]$bytes = 0
    [decimal]$keptBytes = 0
    foreach ($file in $Data.Files) {
        $folderProblem = Get-FileNameProblem $file.Folder
        if ($folderProblem) { throw "Invalid index: unsafe or missing folder name '$($file.Folder)' ($folderProblem)." }
        $size = ConvertTo-IndexInteger $file.Size 'Size'
        $bytes += [decimal]$size
        if ($bytes -gt [decimal][uint64]::MaxValue) { throw 'Invalid index: total size is too large.' }
        $nameProblem = Get-FileNameProblem $file.Name
        $key = "$($file.Folder)\$($file.Name)"
        if (-not $nameProblem -and $seen.ContainsKey($key)) {
            if (-not $SeparateUnusableNames) { throw "Invalid index: duplicate file $key." }
            $nameProblem = 'duplicate name in this folder'
        }
        if ($nameProblem) {
            $entry = [pscustomobject]@{ Folder = $file.Folder; Name = [string]$file.Name; Size = $size; Reason = $nameProblem }
            if (-not $SeparateUnusableNames) {
                throw ("Invalid index: unsafe or missing file name: {0}. Scan the phone again, or remove this entry." -f (Format-UnreadableEntry $entry))
            }
            $unreadable.Add($entry); continue
        }
        $seen[$key] = $true
        $keptBytes += [decimal]$size
        $files.Add([pscustomobject]@{ Folder = $file.Folder; Name = $file.Name; Size = $size })
    }
    if ($bytes -ne [decimal]$expectedBytes) { throw 'Invalid index: total size does not match Files.' }
    $validated = [pscustomobject]@{
        Format = 'DCIMRescue.PersistentIndex'; Version = 1
        GeneratedAt = $generated.ToString('o'); DeviceName = $Data.DeviceName
        FileCount = $files.Count; TotalBytes = [uint64]$keptBytes; Files = $files.ToArray()
    }
    # Only partial indexes carry this optional field, so complete ones stay byte-for-byte as before.
    if ($unreadable.Count -gt 0) { $validated | Add-Member NoteProperty Unreadable $unreadable.ToArray() }
    if ($null -ne $Data.ScanStartedAt) {
        $started = [DateTimeOffset]::MinValue
        if ($Data.ScanStartedAt -isnot [string] -or
            -not [DateTimeOffset]::TryParseExact($Data.ScanStartedAt, 'o', [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::None, [ref]$started) -or $started -gt $generated) {
            throw 'Invalid index: invalid scan start time.'
        }
        $validated | Add-Member NoteProperty ScanStartedAt $started.ToString('o')
    }
    $validated
}

function Import-PersistentIndex([string]$Path) {
    $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
    # PowerShell 5.1 unwraps top-level JSON arrays, so check the document shape first.
    if ($json -isnot [string] -or -not $json.TrimStart().StartsWith('{')) { throw 'Invalid index: expected a JSON object.' }
    $data = $json | ConvertFrom-Json -ErrorAction Stop
    $validated = ConvertTo-ValidatedIndex $data
    [pscustomobject]@{ Path = (Get-Item -LiteralPath $Path -ErrorAction Stop).FullName; Data = $validated }
}

function Get-ScanCheckpointPath([string]$Directory) {
    Join-Path $Directory 'DCIMRescue.scan-progress.json'
}

function Import-ScanCheckpoint([string]$Directory) {
    $path = Get-ScanCheckpointPath $Directory
    $json = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop
    if ($json -isnot [string] -or -not $json.TrimStart().StartsWith('{')) { throw 'Invalid scan progress: expected a JSON object.' }
    $data = $json | ConvertFrom-Json -ErrorAction Stop
    if ($data.Format -cne 'DCIMRescue.ScanProgress' -or (ConvertTo-IndexInteger $data.Version 'Version') -ne 1) {
        throw 'Invalid or unsupported scan progress format. It is not a completed index.'
    }
    # Reuse the full index's metadata/path checks, but never expose the result as an active index.
    # Unusable file names (e.g. empty ones saved by older versions) are separated, not fatal, so
    # the scan can resume by reading only their folders again.
    $validated = ConvertTo-ValidatedIndex ([pscustomobject]@{
        Format = 'DCIMRescue.PersistentIndex'; Version = 1
        GeneratedAt = $data.UpdatedAt; ScanStartedAt = $data.StartedAt; DeviceName = $data.DeviceName
        FileCount = $data.FileCount; TotalBytes = $data.TotalBytes; Files = $data.Files; Unreadable = $data.Unreadable
    }) -SeparateUnusableNames
    if ($null -eq $validated.ScanStartedAt -or $data.Folders -isnot [array] -or $data.CompletedFolders -isnot [array] -or
        $data.CompletedFolders.Count -gt $data.Folders.Count) { throw 'Invalid scan progress: missing or invalid folder list.' }
    $seen = @{}
    foreach ($folder in $data.Folders) {
        if (-not (Test-IndexPathPart $folder) -or $seen.ContainsKey($folder)) { throw 'Invalid scan progress: unsafe or duplicate folder.' }
        $seen[$folder] = $true
    }
    $done = @{}
    for ($i = 0; $i -lt $data.CompletedFolders.Count; $i++) {
        if ($data.CompletedFolders[$i] -isnot [string] -or $data.CompletedFolders[$i] -cne $data.Folders[$i]) {
            throw 'Invalid scan progress: completed folders must be a prefix of the scan plan.'
        }
        $done[$data.CompletedFolders[$i]] = $true
    }
    $unreadable = @(Get-UnreadableList $validated.Unreadable)
    foreach ($file in @($validated.Files) + $unreadable) {
        if (-not $done.ContainsKey($file.Folder)) { throw 'Invalid scan progress: files from an unfinished folder.' }
    }
    $folders = @($data.Folders)
    $completedFolders = @($data.CompletedFolders)
    $files = @($validated.Files)
    $rescan = @()
    if ($unreadable.Count -gt 0) {
        # Move folders with unreadable names right after the reused ones, so completed folders stay
        # a prefix of the plan and only those folders are read again on resume.
        $affected = @{}
        foreach ($entry in $unreadable) { $affected[$entry.Folder] = $true }
        $rescan = @($completedFolders | Where-Object { $affected.ContainsKey($_) })
        $kept = @($completedFolders | Where-Object { -not $affected.ContainsKey($_) })
        $folders = $kept + $rescan + @($folders | Select-Object -Skip $completedFolders.Count)
        $completedFolders = $kept
        $files = @($files | Where-Object { -not $affected.ContainsKey($_.Folder) })
    }
    [decimal]$bytes = 0
    foreach ($file in $files) { $bytes += [decimal]$file.Size }
    [pscustomobject]@{
        Format = 'DCIMRescue.ScanProgress'; Version = 1; StartedAt = $validated.ScanStartedAt
        UpdatedAt = $validated.GeneratedAt; DeviceName = $validated.DeviceName
        Folders = $folders; CompletedFolders = $completedFolders
        FileCount = $files.Count; TotalBytes = [uint64]$bytes; Files = $files
        Unreadable = @(); RescanFolders = $rescan
    }
}

function Save-ScanCheckpoint([string]$Path, $Data) {
    $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $json = $Data | ConvertTo-Json -Depth 6 -ErrorAction Stop
        [IO.File]::WriteAllText($temp, $json, (New-Object Text.UTF8Encoding($true)))
        # A process interruption leaves either the previous checkpoint or the complete new one.
        if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temp, $Path) }
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
}

function Publish-PersistentIndex([string]$DirectoryPath, $Data, [DateTimeOffset]$Now) {
    # Writes a validated index as a new JSON file and returns its path, or $null when stopped.
    $tempPath = $null
    try {
        $safeName = ($Data.DeviceName -replace '[^\p{L}\p{Nd}_-]', '')
        if (-not $safeName) { $safeName = 'iPhone' }
        if ($safeName.Length -gt 60) { $safeName = $safeName.Substring(0, 60) }
        $base = '{0}_{1:yyyyMMdd_HHmmss}' -f $safeName, $Now
        $path = Join-Path $DirectoryPath ($base + '.json')
        if (Test-Path -LiteralPath $path) { $path = Join-Path $DirectoryPath ($base + '_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json') }
        $tempPath = Join-Path $DirectoryPath ('.dcim-index-' + [guid]::NewGuid().ToString('N') + '.tmp')
        $json = $Data | ConvertTo-Json -Depth 6 -ErrorAction Stop
        if (Test-Stop) { return $null }
        [IO.File]::WriteAllText($tempPath, $json, (New-Object Text.UTF8Encoding($true)))
        if (Test-Stop) { return $null }
        # Publish only a complete file. File.Move never overwrites an existing index.
        [IO.File]::Move($tempPath, $path)
        Write-Log "Index saved: $path" 'Ok'
        $path
    } finally {
        if ($tempPath -and (Test-Path -LiteralPath $tempPath)) { Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue }
    }
}

function New-PersistentIndex([string]$Directory, [switch]$FreshScan) {
    $scanLock = $null
    Set-KeepAwake $true
    try {
        if (Test-Stop) { return $null }
        $directoryItem = Get-Item -LiteralPath $Directory -ErrorAction Stop
        if (-not $directoryItem.PSIsContainer) { throw 'The index location must be a directory.' }
        $directoryPath = $directoryItem.FullName
        $checkpointPath = Get-ScanCheckpointPath $directoryPath
        # A single checkpoint belongs to one scan at a time, even with two GUI windows open.
        $scanLock = New-Object IO.FileStream -ArgumentList ($checkpointPath + '.lock'), ([IO.FileMode]::OpenOrCreate), ([IO.FileAccess]::ReadWrite), ([IO.FileShare]::None), 4096, ([IO.FileOptions]::DeleteOnClose)
        $resume = $null
        if (-not $FreshScan -and (Test-Path -LiteralPath $checkpointPath)) {
            $resume = Import-ScanCheckpoint $directoryPath
            Write-Log 'Continuing saved scan progress. Use the same iPhone; completed folders retain their earlier contents. Start fresh to refresh them.' 'Warn'
        }
        $scanState = @{ Data = $resume }
        $startedAt = if ($resume) { $resume.StartedAt } else { [DateTimeOffset]::Now.ToString('o') }
        $saveProgress = {
            param($folders, $completed, $files, $unreadable)
            [decimal]$total = 0
            foreach ($file in $files) { $total += [decimal]$file.Size }
            $deviceName = if ($resume) { $resume.DeviceName } elseif ($script:LastDeviceName) { $script:LastDeviceName } else { 'iPhone' }
            $snapshot = [pscustomobject]@{
                Format = 'DCIMRescue.ScanProgress'; Version = 1; StartedAt = $startedAt
                UpdatedAt = [DateTimeOffset]::Now.ToString('o'); DeviceName = $deviceName
                Folders = @($folders); CompletedFolders = @($completed)
                FileCount = $files.Count; TotalBytes = [uint64]$total; Files = $files.ToArray()
                Unreadable = @(Get-UnreadableList $unreadable)
            }
            Save-ScanCheckpoint $checkpointPath $snapshot
            $scanState.Data = $snapshot
            Write-Log ("Scan progress saved: {0}/{1} complete folders, {2} files." -f $completed.Count, $folders.Count, $files.Count)
        }
        Write-Log 'Generating a complete index of the iPhone...' 'Title'
        $plan = Get-IPhoneFileList -RequireComplete -ResumeCheckpoint $resume -OnCheckpoint $saveProgress
        if ($null -eq $plan -or (Test-Stop)) { return $null }
        if ($null -eq $scanState.Data -or $scanState.Data.CompletedFolders.Count -ne $scanState.Data.Folders.Count) {
            throw 'The scan is incomplete; only scan progress was saved.'
        }
        [decimal]$bytes = 0
        foreach ($file in $plan) { $bytes += [decimal]$file.Size }
        $name = $scanState.Data.DeviceName
        $now = [DateTimeOffset]::Now
        $unreadable = @(Get-UnreadableList $scanState.Data.Unreadable)
        $indexData = [pscustomobject]@{
            Format = 'DCIMRescue.PersistentIndex'; Version = 1; GeneratedAt = $now.ToString('o')
            ScanStartedAt = $startedAt
            DeviceName = $name; FileCount = $plan.Count; TotalBytes = [uint64]$bytes; Files = @($plan.ToArray())
        }
        if ($unreadable.Count -gt 0) { $indexData | Add-Member NoteProperty Unreadable $unreadable }
        $data = ConvertTo-ValidatedIndex $indexData
        $path = Publish-PersistentIndex $directoryPath $data $now
        if ($null -eq $path) { return $null }
        if ($unreadable.Count -gt 0) {
            Write-Log ("PARTIAL index: {0} files on the phone are not in it because their names could not be read. Copy them with File Explorer, or generate the index again later." -f $unreadable.Count) 'Error'
        }
        # Only a successfully published full index can retire the scan checkpoint.
        try { Remove-Item -LiteralPath $checkpointPath -Force -ErrorAction Stop }
        catch { Write-Log "Index saved, but scan progress could not be removed: $($_.Exception.Message)" 'Warn' }
        [pscustomobject]@{ Path = $path; Data = $data }
    } finally {
        if ($scanLock) { $scanLock.Dispose() }
        Set-KeepAwake $false
    }
}

function Update-PartialIndex($Index, [string]$Directory) {
    # Reads again only the phone folders with unreadable names from a partial index and saves the
    # result as a new index. All other folders keep their saved snapshot; the old file is kept.
    $unreadable = @(Get-UnreadableList $Index.Data.Unreadable)
    if ($unreadable.Count -eq 0) { throw 'The loaded index has no unreadable files to rescan.' }
    $directoryItem = Get-Item -LiteralPath $Directory -ErrorAction Stop
    if (-not $directoryItem.PSIsContainer) { throw 'The index location must be a directory.' }
    $affected = @($unreadable | ForEach-Object { $_.Folder } | Sort-Object -Unique)
    Set-KeepAwake $true
    try {
        Write-Log ("Rescanning {0} folder(s) with unreadable file names: {1}" -f $affected.Count, ($affected -join ', ')) 'Title'
        Write-Log 'Use the same iPhone as for this index. Other folders keep their saved contents.' 'Warn'
        if (-not (Wait-IPhoneRoot)) { return $null }
        $fresh = @{}
        for ($i = 0; $i -lt $affected.Count; $i++) {
            if (Test-Stop) { return $null }
            Send-Progress 'Scan' ($i + 1) $affected.Count
            $read = Read-IPhoneFolderFiles $affected[$i] -RequireComplete
            if ($null -eq $read -or (Test-Stop)) { return $null }
            if ((Get-IPhoneState).Status -ne 'Ready') { throw 'The phone disconnected during the rescan; no new index was saved.' }
            $fresh[$affected[$i]] = $read
            Write-Log ("  {0}: {1} files, {2} still unreadable" -f $affected[$i], $read.Files.Count, $read.Unreadable.Count)
        }
        # Same folder order as a full scan, with the fresh result for each rescanned folder.
        $byFolder = @{}
        foreach ($file in $Index.Data.Files) {
            if (-not $byFolder.ContainsKey($file.Folder)) { $byFolder[$file.Folder] = New-Object 'System.Collections.Generic.List[object]' }
            $byFolder[$file.Folder].Add($file)
        }
        foreach ($folder in $affected) { $byFolder[$folder] = $fresh[$folder].Files }
        $files = New-Object 'System.Collections.Generic.List[object]'
        $left = New-Object 'System.Collections.Generic.List[object]'
        [decimal]$bytes = 0
        foreach ($folder in @($byFolder.Keys | Sort-Object)) {
            foreach ($file in $byFolder[$folder]) { $files.Add($file); $bytes += [decimal]$file.Size }
        }
        foreach ($folder in $affected) { foreach ($entry in $fresh[$folder].Unreadable) { $left.Add($entry) } }
        $now = [DateTimeOffset]::Now
        $indexData = [pscustomobject]@{
            Format = 'DCIMRescue.PersistentIndex'; Version = 1; GeneratedAt = $now.ToString('o')
            DeviceName = $Index.Data.DeviceName; FileCount = $files.Count; TotalBytes = [uint64]$bytes; Files = $files.ToArray()
        }
        # The snapshot is only as new as its oldest part, so the original scan start is kept.
        $started = if ($Index.Data.ScanStartedAt) { $Index.Data.ScanStartedAt } else { $Index.Data.GeneratedAt }
        $indexData | Add-Member NoteProperty ScanStartedAt $started
        if ($left.Count -gt 0) { $indexData | Add-Member NoteProperty Unreadable $left.ToArray() }
        $data = ConvertTo-ValidatedIndex $indexData
        $path = Publish-PersistentIndex $directoryItem.FullName $data $now
        if ($null -eq $path) { return $null }
        $recovered = $unreadable.Count - $left.Count
        if ($left.Count -gt 0) {
            Write-Log ("Rescan done: {0} names recovered, {1} still unreadable. The index is still PARTIAL; copy those files with File Explorer." -f [math]::Max(0, $recovered), $left.Count) 'Warn'
            foreach ($entry in $left) { Write-Log ("   {0}" -f (Format-UnreadableEntry $entry)) 'Warn' }
        } else {
            Write-Log 'Rescan done: all names were read. The new index is complete.' 'Ok'
        }
        [pscustomobject]@{ Path = $path; Data = $data }
    } finally {
        Set-KeepAwake $false
    }
}

function Clear-PersistentIndex([hashtable]$State) {
    $State.Index = $null
}

function Invoke-IndexedTask {
    param(
        [ValidateSet('Generate', 'Rescan', 'Copy', 'Verify')][string]$Mode,
        [hashtable]$State,
        [string]$IndexDirectory,
        [string]$Destination,
        [int]$MaxRetries = 5,
        [scriptblock]$Log,
        [scriptblock]$Progress,
        [scriptblock]$ShouldStop,
        [AllowNull()][string[]]$CopyFolders,
        [switch]$FreshScan
    )
    $script:LogSink = $Log; $script:ProgressSink = $Progress; $script:StopCheck = $ShouldStop
    $script:LogFile = $null
    $index = $State.Index
    if ($Mode -eq 'Rescan') {
        if ($null -eq $index) { throw 'Load or generate a partial index first.' }
        $index = Update-PartialIndex $index $IndexDirectory
        if ($null -eq $index) { return [pscustomobject]@{ Stopped = $true } }
        $State.Index = $index
        return [pscustomobject]@{
            Stopped = $false; Total = $index.Data.FileCount; TotalBytes = $index.Data.TotalBytes
            Unreadable = @(Get-UnreadableList $index.Data.Unreadable)
        }
    }
    if ($Mode -eq 'Generate' -or $null -eq $index) {
        $index = New-PersistentIndex $IndexDirectory -FreshScan:$FreshScan
        if ($null -eq $index) { return [pscustomobject]@{ Stopped = $true } }
    }
    if ($Mode -eq 'Generate') {
        # Only an explicit Generate (or Load) makes an index active. A copy/check without a loaded
        # index uses its fresh scan for this run only, so the next run scans the phone again and
        # never silently misses photos taken in the meantime.
        $State.Index = $index
        return [pscustomobject]@{
            Stopped = $false; Total = $index.Data.FileCount; TotalBytes = $index.Data.TotalBytes
            Unreadable = @(Get-UnreadableList $index.Data.Unreadable)
        }
    }
    if (Test-Stop) { return [pscustomobject]@{ Stopped = $true } }
    if ($null -ne $State.Index) {
        $snapshotTime = if ($index.Data.ScanStartedAt) { $index.Data.ScanStartedAt } else { $index.Data.GeneratedAt }
        Write-Log ("Using saved index: {0} (scan started {1}). Photos added or changed later may be absent or out of date." -f
            [IO.Path]::GetFileName($index.Path), $snapshotTime) 'Warn'
    }
    $argsForRun = @{
        Destination = $Destination; FileList = $index.Data.Files
        Unreadable = @(Get-UnreadableList $index.Data.Unreadable)
        Log = $Log; Progress = $Progress; ShouldStop = $ShouldStop
    }
    if ($null -ne $CopyFolders) {
        if ($Mode -ne 'Copy') { throw 'Folder selection is supported only when copying.' }
        if ($CopyFolders.Count -eq 0) { throw 'Select at least one folder to copy.' }

        $availableFolders = @{}
        foreach ($file in $index.Data.Files) { $availableFolders[[string]$file.Folder] = $true }
        $selectedFolders = @{}
        foreach ($folder in $CopyFolders) {
            if (-not $availableFolders.ContainsKey($folder)) { throw "The selected folder '$folder' is not in the active index." }
            $selectedFolders[$folder] = $true
        }

        $selectedFiles = @($index.Data.Files | Where-Object { $selectedFolders.ContainsKey([string]$_.Folder) })
        if ($selectedFiles.Count -eq 0) { throw 'The selected folders contain no indexed files.' }
        $argsForRun.FileList = $selectedFiles
        $argsForRun.Unreadable = @(Get-UnreadableList $index.Data.Unreadable |
            Where-Object { $selectedFolders.ContainsKey([string]$_.Folder) })
        $argsForRun.UnreadableReport = @(Get-UnreadableList $index.Data.Unreadable)
        $argsForRun.PreserveUnreadableReport = $true
        Write-Log ("Copying selected folders: {0} of {1} folders, {2} files." -f
            $selectedFolders.Count, $availableFolders.Count, $selectedFiles.Count) 'Title'
    }
    if ($Mode -eq 'Verify') { Invoke-IPhoneVerify @argsForRun }
    else { Invoke-IPhoneCopy @argsForRun -MaxRetries $MaxRetries }
}
