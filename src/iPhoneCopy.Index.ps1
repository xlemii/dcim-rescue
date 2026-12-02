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
    ($Value -is [string]) -and -not [string]::IsNullOrWhiteSpace($Value) -and
        $Value -ne '.' -and $Value -ne '..' -and
        $Value.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -lt 0 -and
        $Value -notmatch '[. ]$' -and $Value -notmatch '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)'
}

function ConvertTo-ValidatedIndex($Data) {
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
    [decimal]$bytes = 0
    foreach ($file in $Data.Files) {
        if (-not (Test-IndexPathPart $file.Folder) -or -not (Test-IndexPathPart $file.Name)) {
            throw 'Invalid index: unsafe or missing folder/file name.'
        }
        $key = "$($file.Folder)\$($file.Name)"
        if ($seen.ContainsKey($key)) { throw "Invalid index: duplicate file $key." }
        $seen[$key] = $true
        $size = ConvertTo-IndexInteger $file.Size 'Size'
        $bytes += [decimal]$size
        if ($bytes -gt [decimal][uint64]::MaxValue) { throw 'Invalid index: total size is too large.' }
        $files.Add([pscustomobject]@{ Folder = $file.Folder; Name = $file.Name; Size = $size })
    }
    if ($bytes -ne [decimal]$expectedBytes) { throw 'Invalid index: total size does not match Files.' }
    $validated = [pscustomobject]@{
        Format = 'DCIMRescue.PersistentIndex'; Version = 1
        GeneratedAt = $generated.ToString('o'); DeviceName = $Data.DeviceName
        FileCount = $files.Count; TotalBytes = [uint64]$bytes; Files = $files.ToArray()
    }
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
    $validated = ConvertTo-ValidatedIndex ([pscustomobject]@{
        Format = 'DCIMRescue.PersistentIndex'; Version = 1
        GeneratedAt = $data.UpdatedAt; ScanStartedAt = $data.StartedAt; DeviceName = $data.DeviceName
        FileCount = $data.FileCount; TotalBytes = $data.TotalBytes; Files = $data.Files
    })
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
    foreach ($file in $validated.Files) {
        if (-not $done.ContainsKey($file.Folder)) { throw 'Invalid scan progress: files from an unfinished folder.' }
    }
    [pscustomobject]@{
        Format = 'DCIMRescue.ScanProgress'; Version = 1; StartedAt = $validated.ScanStartedAt
        UpdatedAt = $validated.GeneratedAt; DeviceName = $validated.DeviceName
        Folders = @($data.Folders); CompletedFolders = @($data.CompletedFolders)
        FileCount = $validated.FileCount; TotalBytes = $validated.TotalBytes; Files = $validated.Files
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

function New-PersistentIndex([string]$Directory, [switch]$FreshScan) {
    $tempPath = $null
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
            param($folders, $completed, $files)
            [decimal]$total = 0
            foreach ($file in $files) { $total += [decimal]$file.Size }
            $deviceName = if ($resume) { $resume.DeviceName } elseif ($script:LastDeviceName) { $script:LastDeviceName } else { 'iPhone' }
            $snapshot = [pscustomobject]@{
                Format = 'DCIMRescue.ScanProgress'; Version = 1; StartedAt = $startedAt
                UpdatedAt = [DateTimeOffset]::Now.ToString('o'); DeviceName = $deviceName
                Folders = @($folders); CompletedFolders = @($completed)
                FileCount = $files.Count; TotalBytes = [uint64]$total; Files = $files.ToArray()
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
        $data = ConvertTo-ValidatedIndex ([pscustomobject]@{
            Format = 'DCIMRescue.PersistentIndex'; Version = 1; GeneratedAt = $now.ToString('o')
            ScanStartedAt = $startedAt
            DeviceName = $name; FileCount = $plan.Count; TotalBytes = [uint64]$bytes; Files = @($plan.ToArray())
        })
        $safeName = ($name -replace '[^\p{L}\p{Nd}_-]', '')
        if (-not $safeName) { $safeName = 'iPhone' }
        if ($safeName.Length -gt 60) { $safeName = $safeName.Substring(0, 60) }
        $base = '{0}_{1:yyyyMMdd_HHmmss}' -f $safeName, $now
        $path = Join-Path $directoryPath ($base + '.json')
        if (Test-Path -LiteralPath $path) { $path = Join-Path $directoryPath ($base + '_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json') }
        $tempPath = Join-Path $directoryPath ('.dcim-index-' + [guid]::NewGuid().ToString('N') + '.tmp')
        $json = $data | ConvertTo-Json -Depth 6 -ErrorAction Stop
        if (Test-Stop) { return $null }
        [IO.File]::WriteAllText($tempPath, $json, (New-Object Text.UTF8Encoding($true)))
        if (Test-Stop) { return $null }
        # Publish only a complete file. File.Move never overwrites an existing index.
        [IO.File]::Move($tempPath, $path)
        Write-Log "Index saved: $path" 'Ok'
        # Only a successfully published full index can retire the scan checkpoint.
        try { Remove-Item -LiteralPath $checkpointPath -Force -ErrorAction Stop }
        catch { Write-Log "Index saved, but scan progress could not be removed: $($_.Exception.Message)" 'Warn' }
        [pscustomobject]@{ Path = $path; Data = $data }
    } finally {
        if ($tempPath -and (Test-Path -LiteralPath $tempPath)) { Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue }
        if ($scanLock) { $scanLock.Dispose() }
        Set-KeepAwake $false
    }
}

function Clear-PersistentIndex([hashtable]$State) {
    $State.Index = $null
}

function Invoke-IndexedTask {
    param(
        [ValidateSet('Generate', 'Copy', 'Verify')][string]$Mode,
        [hashtable]$State,
        [string]$IndexDirectory,
        [string]$Destination,
        [int]$MaxRetries = 5,
        [scriptblock]$Log,
        [scriptblock]$Progress,
        [scriptblock]$ShouldStop,
        [switch]$FreshScan
    )
    $script:LogSink = $Log; $script:ProgressSink = $Progress; $script:StopCheck = $ShouldStop
    $script:LogFile = $null
    $index = $State.Index
    if ($Mode -eq 'Generate' -or $null -eq $index) {
        $index = New-PersistentIndex $IndexDirectory -FreshScan:$FreshScan
        if ($null -eq $index) { return [pscustomobject]@{ Stopped = $true } }
    }
    if ($Mode -eq 'Generate') {
        # Only an explicit Generate (or Load) makes an index active. A copy/check without a loaded
        # index uses its fresh scan for this run only, so the next run scans the phone again and
        # never silently misses photos taken in the meantime.
        $State.Index = $index
        return [pscustomobject]@{ Stopped = $false; Total = $index.Data.FileCount; TotalBytes = $index.Data.TotalBytes }
    }
    if (Test-Stop) { return [pscustomobject]@{ Stopped = $true } }
    if ($null -ne $State.Index) {
        $snapshotTime = if ($index.Data.ScanStartedAt) { $index.Data.ScanStartedAt } else { $index.Data.GeneratedAt }
        Write-Log ("Using saved index: {0} (scan started {1}). Photos added or changed later may be absent or out of date." -f
            [IO.Path]::GetFileName($index.Path), $snapshotTime) 'Warn'
    }
    $argsForRun = @{
        Destination = $Destination; FileList = $index.Data.Files
        Log = $Log; Progress = $Progress; ShouldStop = $ShouldStop
    }
    if ($Mode -eq 'Verify') { Invoke-IPhoneVerify @argsForRun }
    else { Invoke-IPhoneCopy @argsForRun -MaxRetries $MaxRetries }
}
