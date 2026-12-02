# DCIM Rescue - shared logic used by both the window (GUI) and the command line.
#
# Talks to the iPhone through Windows' built-in MTP support (Shell.Application COM),
# the same way File Explorer does, so no extra software is needed besides Apple's USB driver.
# Every file is checked by size after copying; failed files are retried, and re-running
# only copies what is still missing.

if (-not ('IPhoneCopier.Power' -as [type])) {
    Add-Type -Namespace IPhoneCopier -Name Power -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);
'@
}

$script:Shell = New-Object -ComObject Shell.Application
$script:LogSink = $null
$script:ProgressSink = $null
$script:StopCheck = $null
$script:LogFile = $null

# ---------------------------------------------------------------- helpers

function Set-KeepAwake([bool]$On) {
    # ES_CONTINUOUS | ES_SYSTEM_REQUIRED keeps the PC from sleeping; ES_CONTINUOUS alone releases it
    $flags = if ($On) { [uint32]'0x80000001' } else { [uint32]'0x80000000' }
    [void][IPhoneCopier.Power]::SetThreadExecutionState($flags)
}

function Initialize-Run($Destination, $Log, $Progress, $ShouldStop) {
    $script:LogSink = $Log
    $script:ProgressSink = $Progress
    $script:StopCheck = $ShouldStop
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $script:LogFile = Join-Path $Destination 'iphone-copy-log.txt'
}

function Write-Log([string]$Message, [string]$Level = 'Info') {
    $line = "[{0:HH:mm:ss}] {1}" -f (Get-Date), $Message
    if ($script:LogFile) { try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch {} }
    if ($script:LogSink) { $null = & $script:LogSink $line $Level }
}

function Send-Progress($Phase, $Index, $Total, $BytesDone = 0, $TotalBytes = 0, $Speed = 0, $Current = '') {
    if (-not $script:ProgressSink) { return }
    $eta = if ($Speed -gt 0) { [TimeSpan]::FromSeconds([math]::Max(0, ($TotalBytes - $BytesDone) / $Speed)) } else { $null }
    $null = & $script:ProgressSink ([pscustomobject]@{
        Phase = $Phase; Index = $Index; Total = $Total; BytesDone = $BytesDone; TotalBytes = $TotalBytes
        Speed = $Speed; Eta = $eta; Current = $Current
    })
}

function Test-Stop { [bool]($script:StopCheck -and (& $script:StopCheck)) }

function Wait-Seconds([int]$Seconds) {
    for ($t = 0; $t -lt $Seconds * 4 -and -not (Test-Stop); $t++) { Start-Sleep -Milliseconds 250 }
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    "{0:N1} MB" -f ($Bytes / 1MB)
}

function Get-ItemFileName($Item) {
    # .Name hides extensions when Explorer is set to do so - the real file name is in System.FileName
    try { $n = $Item.ExtendedProperty('System.FileName'); if ($n) { return [string]$n } } catch {}
    [string]$Item.Name
}

function Get-ItemFileSize($Item, [switch]$RequireKnownSize) {
    # .Size is 32-bit and overflows on big videos; System.Size is 64-bit
    try { $s = $Item.ExtendedProperty('System.Size'); if ($null -ne $s -and "$s" -ne '') { return [uint64]$s } } catch {}
    try { if ($null -ne $Item.Size) { return [uint64]$Item.Size } } catch {}
    if ($RequireKnownSize) { throw 'Could not read a file size; the index was not saved.' }
    return [uint64]0
}

function Test-FileUnlocked($Path) {
    try { $fs = [IO.File]::Open($Path, 'Open', 'Read', 'None'); $fs.Close(); $true } catch { $false }
}

function Test-AlreadyCopied($Target, [uint64]$Size) {
    if (-not (Test-Path -LiteralPath $Target)) { return $false }
    $len = (Get-Item -LiteralPath $Target).Length
    if ($Size -gt 0) { $len -eq $Size } else { $len -gt 0 }
}

# ---------------------------------------------------------------- finding the iPhone

function Get-IPhoneState {
    # Returns @{ Status = 'NotFound' | 'Locked' | 'Ready'; Name; Root }
    $dev = $null
    try { $dev = @($script:Shell.NameSpace(17).Items()) | Where-Object { $_.Name -match 'iPhone|iPad|Apple' } | Select-Object -First 1 } catch {}
    if (-not $dev) { return @{ Status = 'NotFound' } }

    $storage = $null; $children = @()
    try {
        $storage = @($dev.GetFolder.Items()) | Select-Object -First 1   # "Internal Storage"
        if ($storage) { $children = @($storage.GetFolder.Items()) }
    } catch {}
    # a locked or not-yet-trusted phone shows up with empty storage
    if ($children.Count -eq 0) { return @{ Status = 'Locked'; Name = $dev.Name } }

    # older iOS: Internal Storage\DCIM\100APPLE, newer iOS: Internal Storage\202506_a
    $dcim = $children | Where-Object { $_.Name -eq 'DCIM' } | Select-Object -First 1
    $root = if ($dcim) { $dcim.GetFolder } else { $storage.GetFolder }
    @{ Status = 'Ready'; Name = $dev.Name; Root = $root }
}

function Wait-IPhoneRoot {
    $warned = $false
    while (-not (Test-Stop)) {
        $state = Get-IPhoneState
        if ($state.Status -eq 'Ready') { $script:LastDeviceName = $state.Name; return $state.Root }
        if (-not $warned) {
            Write-Log "Can't see the iPhone's photos. Unlock the phone, tap 'Trust' and check the cable. Waiting..." 'Warn'
            $warned = $true
        }
        Wait-Seconds 3
    }
    $null
}

function Get-IPhoneSubFolder([string]$Name) {
    $root = Wait-IPhoneRoot
    if (-not $root) { return $null }
    $f = @($root.Items()) | Where-Object { $_.IsFolder -and $_.Name -eq $Name } | Select-Object -First 1
    if ($f) { $f.GetFolder } else { $null }
}

function Get-FileIndex($Folder) {
    $map = @{}
    if ($Folder) { foreach ($it in @($Folder.Items())) { if (-not $it.IsFolder) { $map[(Get-ItemFileName $it)] = $it } } }
    $map
}

function Get-IPhoneFileList([switch]$RequireComplete, $ResumeCheckpoint = $null, [scriptblock]$OnCheckpoint) {
    # Lists every file on the phone as { Folder, Name, Size }. Returns $null when stopped.
    # Persistent plans must not silently skip inaccessible folders or enumeration errors.
    if ($RequireComplete) { $ErrorActionPreference = 'Stop' }
    $root = Wait-IPhoneRoot
    if (-not $root) { return $null }
    if ($null -ne $ResumeCheckpoint) { $folders = @($ResumeCheckpoint.Folders) }
    else {
        $rootItems = $root.Items()
        if ($RequireComplete -and $null -eq $rootItems) { throw 'Could not read the phone folders; the index was not saved.' }
        $rootEntries = @($rootItems)
        if ($RequireComplete -and $rootEntries.Count -ne $rootItems.Count) { throw 'Incomplete folder enumeration; the index was not saved.' }
        $folders = @($rootEntries | Where-Object { $_.IsFolder } | ForEach-Object { $_.Name } | Sort-Object)
    }
    Write-Log ("{0} folders in the scan plan, reading the file list (this can take a few minutes)..." -f $folders.Count) 'Title'

    $list = New-Object System.Collections.Generic.List[object]
    $completed = New-Object 'System.Collections.Generic.List[string]'
    if ($null -ne $ResumeCheckpoint) {
        foreach ($file in $ResumeCheckpoint.Files) { $list.Add($file) }
        foreach ($folderName in $ResumeCheckpoint.CompletedFolders) { $completed.Add($folderName) }
        Write-Log ("Resuming: {0}/{1} folders already saved ({2} files). Completed folders will not be scanned again." -f $completed.Count, $folders.Count, $list.Count) 'Title'
    } elseif ($OnCheckpoint) { $null = & $OnCheckpoint $folders $completed.ToArray() $list }
    for ($i = $completed.Count; $i -lt $folders.Count; $i++) {
        if (Test-Stop) { return $null }
        $fn = $folders[$i]
        Send-Progress 'Scan' ($i + 1) $folders.Count
        $sub = Get-IPhoneSubFolder $fn
        if (Test-Stop) { return $null }
        if (-not $sub) {
            if ($RequireComplete) { throw "Can't open $fn; the index was not saved." }
            Write-Log "  Can't open $fn - skipped" 'Error'; continue
        }
        $n = 0
        $folderStart = $list.Count
        $items = $sub.Items()
        if ($RequireComplete -and $null -eq $items) { throw "Can't read $fn; the index was not saved." }
        $entries = @($items)
        if ($RequireComplete -and $entries.Count -ne $items.Count) { throw "Incomplete enumeration of $fn; the index was not saved." }
        foreach ($it in $entries) {
            if (Test-Stop) { return $null }
            if ($it.IsFolder) { continue }
            $list.Add([pscustomobject]@{ Folder = $fn; Name = (Get-ItemFileName $it); Size = (Get-ItemFileSize $it -RequireKnownSize:$RequireComplete) })
            $n++
        }
        Write-Log ("  {0}: {1} files" -f $fn, $n)
        if (Test-Stop) { return $null }
        if ($OnCheckpoint) {
            if ((Get-IPhoneState).Status -ne 'Ready') {
                # The phone locked or disconnected while this folder was read, so its list may be
                # incomplete. Drop it, wait for the phone and read the folder again instead of failing.
                Write-Log "  The phone is not readable; $fn will be scanned again when it is back." 'Warn'
                $list.RemoveRange($folderStart, $list.Count - $folderStart)
                if (-not (Wait-IPhoneRoot)) { return $null }
                $i--; continue
            }
            $completed.Add($fn)
            $null = & $OnCheckpoint $folders $completed.ToArray() $list
        }
    }
    if (Test-Stop) { return $null }
    if ($RequireComplete -and (Get-IPhoneState).Status -ne 'Ready') { throw 'The phone disconnected before the scan completed; the index was not saved.' }
    , $list
}

# ---------------------------------------------------------------- copying

function Get-IPhoneCopyItem([hashtable]$Cache, [string]$FolderName, [string]$FileName) {
    # Live Shell objects belong to one copy run/connection, never to the saved JSON.
    if (-not $Cache.ContainsKey('Folders')) {
        $root = Wait-IPhoneRoot
        if (-not $root -or (Test-Stop)) { return $null }
        $folders = @{}
        foreach ($entry in @($root.Items())) {
            if (Test-Stop) { return $null }
            if ($entry.IsFolder) { $folders[[string]$entry.Name] = $entry }
        }
        $Cache.Folders = $folders
    }
    if ($Cache.FolderName -ne $FolderName) {
        $entry = $Cache.Folders[$FolderName]
        if (-not $entry) { return $null }
        Write-Log ("Opening phone folder: {0}" -f $FolderName)
        $Cache.Folder = $entry.GetFolder
        $Cache.FolderName = $FolderName
        $Cache.FileIndex = $null
    }
    if (-not $Cache.Folder -or (Test-Stop)) { return $null }

    if ($null -eq $Cache.FileIndex) {
        # Some phone drivers support direct lookup; others require enumeration.
        # Validate the returned name so display-name/extension settings cannot pick another file.
        try {
            $item = $Cache.Folder.ParseName($FileName)
            if ($item -and -not $item.IsFolder -and (Get-ItemFileName $item) -eq $FileName) { return $item }
        } catch { }
        Write-Log ("  Direct file lookup unavailable; reading {0} once for this connection..." -f $FolderName)
        $Cache.FileIndex = Get-FileIndex $Cache.Folder
    }
    $Cache.FileIndex[$FileName]
}

function Copy-IPhoneItem($Item, [string]$DestDir, [string]$Target, [uint64]$Expected, [int]$StallSeconds) {
    # Returns 'Ok', 'Failed' or 'Stopped'
    if (Test-Path -LiteralPath $Target) { Remove-Item -LiteralPath $Target -Force -ErrorAction SilentlyContinue }
    # 4 = no progress window, 16 = yes to all, 512 = no folder prompts, 1024 = no error dialogs
    $script:Shell.NameSpace($DestDir).CopyHere($Item, 4 + 16 + 512 + 1024)

    # CopyHere returns immediately - wait until the whole file is really on disk
    $appearTimeout = 60 + [math]::Ceiling($Expected / 1MB)
    $sinceStart = [Diagnostics.Stopwatch]::StartNew()
    $sinceChange = [Diagnostics.Stopwatch]::StartNew()
    $lastSize = -1
    while ($true) {
        if (Test-Stop) { return 'Stopped' }
        if (Test-Path -LiteralPath $Target) {
            $len = (Get-Item -LiteralPath $Target).Length
            if ($len -ne $lastSize) { $lastSize = $len; $sinceChange.Restart() }
            if ($Expected -gt 0) {
                if ($len -eq $Expected -and (Test-FileUnlocked $Target)) { return 'Ok' }
            } elseif ($len -gt 0 -and $sinceChange.Elapsed.TotalSeconds -ge 3 -and (Test-FileUnlocked $Target)) {
                return 'Ok'   # size unknown: done once it stopped growing for 3 s
            }
            if ($sinceChange.Elapsed.TotalSeconds -gt $StallSeconds) { return 'Failed' }
        } elseif ($sinceStart.Elapsed.TotalSeconds -gt $appearTimeout) {
            return 'Failed'
        }
        # Check immediately, then frequently for short transfers. Long transfers retain
        # the original interval. Unknown-size files still need three real seconds of stability.
        $pollMs = if ($sinceStart.Elapsed.TotalSeconds -lt 1) { 25 } elseif ($sinceStart.Elapsed.TotalSeconds -lt 5) { 100 } else { 250 }
        Start-Sleep -Milliseconds $pollMs
    }
}

function Invoke-IPhoneCopy {
    param(
        [Parameter(Mandatory)][string]$Destination,
        [int]$MaxRetries = 5,
        [int]$StallSeconds = 90,
        [switch]$ListOnly,
        [scriptblock]$Log,
        [scriptblock]$Progress,
        [scriptblock]$ShouldStop,
        [AllowEmptyCollection()][object[]]$FileList
    )
    Initialize-Run $Destination $Log $Progress $ShouldStop
    $result = [pscustomobject]@{ Total = 0; TotalBytes = 0.0; Copied = 0; Skipped = 0; Failed = @(); NotOnPhone = @(); Stopped = $false; Elapsed = [TimeSpan]::Zero }
    $failed = New-Object System.Collections.Generic.List[string]
    $notOnPhone = New-Object System.Collections.Generic.List[string]
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $sourceCache = @{}
    Set-KeepAwake $true
    try {
        if ($PSBoundParameters.ContainsKey('FileList')) { $plan = $FileList }
        else { Write-Log "Looking for the iPhone..." 'Title'; $plan = Get-IPhoneFileList }
        if ($null -eq $plan) { $result.Stopped = $true; return $result }
        $result.Total = $plan.Count
        $result.TotalBytes = [double](($plan | Measure-Object Size -Sum).Sum)
        Write-Log ("Total in the file list: {0} files, {1}" -f $plan.Count, (Format-Size $result.TotalBytes)) 'Title'

        try {
            $free = ([IO.DriveInfo]([IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $Destination).ProviderPath))).AvailableFreeSpace
            Write-Log ("Free space at the destination: {0}" -f (Format-Size $free)) 'Title'
            if ($free -lt $result.TotalBytes) { Write-Log "WARNING: there may not be enough free space!" 'Error' }
        } catch {}
        if ($ListOnly) { return $result }

        $bytesDone = 0.0; $bytesCopied = 0.0; $i = 0; $speed = 0.0
        $transferTimer = New-Object Diagnostics.Stopwatch
        foreach ($group in ($plan | Group-Object Folder)) {
            $fn = $group.Name
            $destDir = Join-Path $Destination $fn
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null

            foreach ($f in $group.Group) {
                if (Test-Stop) { $result.Stopped = $true; return $result }
                $i++
                $target = Join-Path $destDir $f.Name
                $label = "$fn\$($f.Name)"

                if (Test-AlreadyCopied $target $f.Size) {
                    $result.Skipped++; $bytesDone += $f.Size
                    Send-Progress 'Copy' $i $plan.Count $bytesDone $result.TotalBytes $speed $label
                    continue
                }

                $status = 'Failed'
                for ($try = 1; $try -le $MaxRetries; $try++) {
                    if (Test-Stop) { $status = 'Stopped'; break }
                    try {
                        $item = Get-IPhoneCopyItem $sourceCache $fn $f.Name
                        if (Test-Stop) { $status = 'Stopped'; break }
                        if ($item) {
                            $transferTimer.Start()
                            $status = Copy-IPhoneItem $item $destDir $target $f.Size $StallSeconds
                        } elseif ($sourceCache.FolderName -eq $fn -and $null -ne $sourceCache.FileIndex -and
                                  -not $sourceCache.FileIndex.ContainsKey($f.Name)) {
                            # The folder was fully listed on this connection and the file is not in it
                            # (e.g. deleted after the index was made). Retrying cannot help, so skip it.
                            $status = 'NotOnPhone'
                        } else {
                            $status = 'Failed'
                            Write-Log "  $label not found on the phone" 'Warn'
                        }
                    }
                    catch { $status = 'Failed'; Write-Log "  error: $($_.Exception.Message)" 'Error' }
                    finally { $transferTimer.Stop() }
                    # Also clear after a final failed attempt, so the next file cannot reuse stale objects.
                    if ($status -eq 'Failed') { $sourceCache.Clear() }
                    if ($status -ne 'Failed' -or $try -eq $MaxRetries) { break }

                    $wait = [math]::Min(5 * $try, 30)
                    Write-Log ("  [{0}/{1}] {2} failed (attempt {3}/{4}), retrying in {5}s" -f $i, $plan.Count, $label, $try, $MaxRetries, $wait) 'Warn'
                    Wait-Seconds $wait
                }

                if ($status -eq 'Stopped') { $result.Stopped = $true; return $result }
                if ($status -eq 'Ok') {
                    $result.Copied++; $bytesDone += $f.Size; $bytesCopied += $f.Size
                    Write-Log ("[{0}/{1}] OK {2} ({3})" -f $i, $plan.Count, $label, (Format-Size $f.Size)) 'Ok'
                } elseif ($status -eq 'NotOnPhone') {
                    $notOnPhone.Add($label); $bytesDone += $f.Size
                    Write-Log ("[{0}/{1}] NOT ON PHONE {2} - it is in the index but no longer on the phone, skipped" -f $i, $plan.Count, $label) 'Warn'
                } else {
                    $failed.Add($label)
                    Write-Log ("[{0}/{1}] FAILED {2} after {3} attempts" -f $i, $plan.Count, $label, $MaxRetries) 'Error'
                }
                # Ignore scanning/skipping/folder lookup time and allow a short speed warm-up.
                $speed = if ($transferTimer.Elapsed.TotalSeconds -ge 10) { $bytesCopied / $transferTimer.Elapsed.TotalSeconds } else { 0 }
                Send-Progress 'Copy' $i $plan.Count $bytesDone $result.TotalBytes $speed $label
            }
        }
    } finally {
        $sourceCache.Clear()
        Set-KeepAwake $false
        $result.Elapsed = $timer.Elapsed
        $result.Failed = $failed.ToArray()
        $result.NotOnPhone = $notOnPhone.ToArray()
        Write-Log "==================== SUMMARY ====================" 'Title'
        if ($result.Stopped) { Write-Log "Stopped. Run it again to continue where it left off." 'Warn' }
        Write-Log ("Copied now: {0}   Already there: {1}   Failed: {2}   Time: {3:hh\:mm\:ss}" -f $result.Copied, $result.Skipped, $failed.Count, $result.Elapsed) 'Title'
        if ($notOnPhone.Count -gt 0) { Write-Log ("No longer on the phone (skipped): {0}. Generate a new index to refresh the list." -f $notOnPhone.Count) 'Warn' }
        $failFile = Join-Path $Destination 'iphone-copy-failed.txt'
        if ($failed.Count -gt 0) {
            $failed | Set-Content -LiteralPath $failFile -Encoding UTF8
            Write-Log "Failed files are listed in $failFile - run the copy again, only missing files will be copied." 'Warn'
        } elseif (-not $result.Stopped) {
            Remove-Item -LiteralPath $failFile -ErrorAction SilentlyContinue
            Write-Log "All files copied successfully." 'Ok'
        }
    }
    $result
}

# ---------------------------------------------------------------- verifying

function Invoke-IPhoneVerify {
    param(
        [Parameter(Mandatory)][string]$Destination,
        [scriptblock]$Log,
        [scriptblock]$Progress,
        [scriptblock]$ShouldStop,
        [AllowEmptyCollection()][object[]]$FileList
    )
    Initialize-Run $Destination $Log $Progress $ShouldStop
    $result = [pscustomobject]@{ Total = 0; TotalBytes = 0.0; Matching = 0; Missing = @(); WrongSize = @(); Stopped = $false }
    Write-Log "Checking that every indexed file is in $Destination (nothing is copied)..." 'Title'

    if ($PSBoundParameters.ContainsKey('FileList')) { $plan = $FileList }
    else { $plan = Get-IPhoneFileList }
    if ($null -eq $plan) { $result.Stopped = $true; return $result }
    $result.Total = $plan.Count
    $result.TotalBytes = [double](($plan | Measure-Object Size -Sum).Sum)

    $missing = New-Object System.Collections.Generic.List[string]
    $wrong = New-Object System.Collections.Generic.List[string]
    $types = @{}
    $i = 0
    foreach ($f in $plan) {
        if (Test-Stop) { $result.Stopped = $true; break }
        $i++
        $ext = [IO.Path]::GetExtension($f.Name).ToUpper()
        $types[$ext] = 1 + [int]$types[$ext]
        $label = "$($f.Folder)\$($f.Name)"
        $target = Join-Path (Join-Path $Destination $f.Folder) $f.Name
        if (-not (Test-Path -LiteralPath $target)) { $missing.Add($label) }
        elseif ($f.Size -gt 0 -and (Get-Item -LiteralPath $target).Length -ne $f.Size) { $wrong.Add($label) }
        else { $result.Matching++ }
        if ($i % 200 -eq 0 -or $i -eq $plan.Count) { Send-Progress 'Verify' $i $plan.Count }
    }
    $result.Missing = $missing.ToArray()
    $result.WrongSize = $wrong.ToArray()

    if ($result.Stopped) { Write-Log 'Check stopped.' 'Warn'; return $result }

    Write-Log "==================== RESULT ====================" 'Title'
    Write-Log ("In the file list: {0} files, {1}" -f $result.Total, (Format-Size $result.TotalBytes)) 'Title'
    Write-Log ("Matching on disk: {0}" -f $result.Matching) 'Ok'
    $lvl = if ($missing.Count) { 'Error' } else { 'Ok' }
    Write-Log ("Missing: {0}" -f $missing.Count) $lvl
    $missing | Select-Object -First 50 | ForEach-Object { Write-Log "   MISSING  $_" 'Error' }
    $lvl = if ($wrong.Count) { 'Error' } else { 'Ok' }
    Write-Log ("Wrong size (incomplete): {0}" -f $wrong.Count) $lvl
    $wrong | Select-Object -First 50 | ForEach-Object { Write-Log "   WRONG SIZE  $_" 'Error' }
    if ($missing.Count + $wrong.Count -gt 100) { Write-Log "   (only the first 50 of each are listed)" 'Warn' }
    $typeText = ($types.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { "{0} {1}" -f $_.Key.TrimStart('.'), $_.Value }) -join ', '
    Write-Log "File types: $typeText   (screenshots are PNG)"
    $result
}
