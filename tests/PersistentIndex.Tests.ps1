# Offline regression tests. Loads function definitions only, never Shell.Application.
param(
    [string]$SourceDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) 'src'),
    [string]$WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) ('DCIMRescueTests-' + [guid]::NewGuid().ToString('N'))),
    [switch]$KeepWorkDirectory
)
$autoWorkDirectory = -not $PSBoundParameters.ContainsKey('WorkDirectory')
$ErrorActionPreference = 'Stop'
$SourceDirectory = (Get-Item -LiteralPath $SourceDirectory).FullName
New-Item -ItemType Directory -Path $WorkDirectory -Force | Out-Null
$WorkDirectory = (Get-Item -LiteralPath $WorkDirectory).FullName
$script:TestsPassed = 0
$script:TestResults = New-Object 'System.Collections.Generic.List[object]'

function Assert($Condition, [string]$Message) { if (-not $Condition) { throw "ASSERTION FAILED: $Message" } }
function Assert-Throws([scriptblock]$Action) {
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    Assert $threw 'Expected an error.'
}
function Test-Case([string]$Name, [scriptblock]$Action) {
    & $Action
    $script:TestsPassed++
    $script:TestResults.Add([pscustomobject]@{ Test = $Name; Result = 'PASS' })
    Write-Host "PASS $Name"
}

# Syntax-check the real files using the current Windows PowerShell parser.
Test-Case 'PowerShell syntax (all source scripts)' {
    foreach ($file in Get-ChildItem -LiteralPath $SourceDirectory -Filter '*.ps1') {
        $tokens = $null; $parseErrors = $null
        [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
        Assert ($parseErrors.Count -eq 0) ($file.Name + ': ' + ($parseErrors.Message -join '; '))
    }
}
$tokens = $null; $parseErrors = $null
$coreAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $SourceDirectory 'iPhoneCopy.Core.ps1'), [ref]$tokens, [ref]$parseErrors)
$coreFunctions = ($coreAst.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`r`n"
. ([scriptblock]::Create($coreFunctions))
. (Join-Path $SourceDirectory 'iPhoneCopy.Index.ps1')
$script:RealScan = ${function:Get-IPhoneFileList}
function Get-IPhoneFileList([switch]$RequireComplete, $ResumeCheckpoint = $null, [scriptblock]$OnCheckpoint) {
    $script:Scans++
    & $script:RealScan -RequireComplete:$RequireComplete -ResumeCheckpoint $ResumeCheckpoint -OnCheckpoint $OnCheckpoint
}
function Set-KeepAwake([bool]$On) { $script:Awake = $On }
function Wait-Seconds([int]$Seconds) { $script:RetryWaits++; if ($script:ReconnectOnWait) { $script:DeviceReady = $true } }
function Get-IPhoneState {
    $script:DiscoveryCalls++
    if ($script:ForbidDiscovery) { throw 'Unexpected device access with a loaded index.' }
    if ($script:DeviceReady) { return @{ Status = 'Ready'; Name = 'Test iPhone 16 Pro'; Root = $script:FakeRoot } }
    @{ Status = 'NotFound' }
}
function New-FakeFolder([object[]]$Entries) {
    $folder = [pscustomobject]@{ Entries = $Entries; FailRead = $false; NullRead = $false; Reads = 0 }
    $folder | Add-Member ScriptMethod Items {
        $this.Reads++
        if ($this.FailRead) { throw 'Simulated MTP enumeration failure.' }
        if ($this.NullRead) { return $null }
        , $this.Entries
    }
    $folder
}
function New-FakeFile([string]$Name, $Size) {
    # Name can be blanked to simulate a driver that reports no name; NameAfterReads > 0 restores
    # RealName on that System.FileName read. PathDisplay simulates System.ItemPathDisplay.
    $file = [pscustomobject]@{ Name = $Name; Size = $Size; IsFolder = $false; StopOnSize = $false; DisconnectOnSize = $false
        RealName = $Name; NameReads = 0; NameAfterReads = 0; PathDisplay = $null }
    $file | Add-Member ScriptMethod ExtendedProperty {
        param($Property)
        if ($Property -eq 'System.FileName') {
            $this.NameReads++
            if ($this.NameAfterReads -gt 0 -and $this.NameReads -ge $this.NameAfterReads) { $this.Name = $this.RealName }
            return $this.Name
        }
        if ($Property -eq 'System.ItemPathDisplay') { return $this.PathDisplay }
        if ($Property -eq 'System.Size') {
            if ($this.StopOnSize) { $script:StopRequested = $true }
            if ($this.DisconnectOnSize) { $script:DeviceReady = $false; $this.DisconnectOnSize = $false }
            return $this.Size
        }
    }
    $file
}
function Copy-IPhoneItem($Item, [string]$DestDir, [string]$Target, [uint64]$Expected, [int]$StallSeconds) {
    $script:Copies++
    if ($script:EtaTestDelay -gt 0) { Start-Sleep -Milliseconds $script:EtaTestDelay; $script:EtaTestDelay = 0 }
    if ($script:FailTransfers -gt 0) { $script:FailTransfers--; return 'Failed' }
    Assert ($Expected -le 64) 'Tests must never write large photo fixtures.'
    [IO.File]::WriteAllBytes($Target, (New-Object byte[] ([int]$Expected)))
    if ($script:StopAfterTransfer) { $script:StopRequested = $true; return 'Stopped' }
    'Ok'
}
function Reset-Fixture {
    $script:CaseRoot = Join-Path $WorkDirectory ([guid]::NewGuid().ToString('N'))
    $script:IndexDirectory = Join-Path $script:CaseRoot 'indexes'
    $script:Destination = Join-Path $script:CaseRoot 'backup'
    New-Item -ItemType Directory -Path $script:IndexDirectory -Force | Out-Null
    $script:Scans = 0; $script:Copies = 0; $script:RetryWaits = 0; $script:DiscoveryCalls = 0
    $script:EtaTestDelay = 0
    $script:StopRequested = $false; $script:StopAfterTransfer = $false; $script:FailTransfers = 0
    $script:ForbidDiscovery = $false; $script:DeviceReady = $true; $script:CancelWhenTemp = $false; $script:ReconnectOnWait = $false
    $script:LastDeviceName = $null
    $script:NameRetryDelaysMs = @(0, 0) # name re-reads without real pauses
    $script:State = [hashtable]::Synchronized(@{ Index = $null })
    $script:Logs = New-Object 'System.Collections.Generic.List[string]'
    $script:FakeSub = New-FakeFolder @((New-FakeFile 'IMG_0001.JPG' 3), (New-FakeFile 'IMG_0002.MOV' 4), (New-FakeFile 'IMG_0003.AAE' 5))
    $script:FakeRoot = New-FakeFolder @([pscustomobject]@{ Name = '202612_a'; IsFolder = $true; GetFolder = $script:FakeSub })
    $script:LogCallback = { param($line, $level) $script:Logs.Add($line) }
    $script:StopCallback = {
        if ($script:CancelWhenTemp -and @(Get-ChildItem -LiteralPath $script:IndexDirectory -Filter '.dcim-index-*.tmp' -Force).Count -gt 0) { return $true }
        $script:StopRequested
    }
}
function Invoke-TestTask([string]$Mode, [switch]$FreshScan) {
    Invoke-IndexedTask -Mode $Mode -State $script:State -IndexDirectory $script:IndexDirectory -Destination $script:Destination -MaxRetries 3 -Log $script:LogCallback -ShouldStop $script:StopCallback -FreshScan:$FreshScan
}
function Get-SavedIndexPath {
    $saved = @(Get-ChildItem -LiteralPath $script:IndexDirectory -Filter '*.json' | Where-Object Name -ne 'DCIMRescue.scan-progress.json')
    Assert ($saved.Count -eq 1) 'Expected exactly one saved index.'
    $saved[0].FullName
}
function Assert-NoPublishedIndex {
    Assert (@(Get-ChildItem -LiteralPath $script:IndexDirectory -Force | Where-Object Name -ne 'DCIMRescue.scan-progress.json').Count -eq 0) 'Failed/cancelled scan left a full index or temporary/lock file.'
    Assert ($null -eq $script:State.Index) 'Failed/cancelled scan activated an index.'
    Assert (-not $script:Awake) 'Keep-awake was not released.'
}

Test-Case 'Generate saves and activates a complete plan without copying or creating a backup' {
    Reset-Fixture
    $result = Invoke-TestTask Generate
    Assert (-not $result.Stopped -and $result.Total -eq 3 -and $result.TotalBytes -eq 12) 'Wrong scan result.'
    Assert ($script:Scans -eq 1 -and $script:Copies -eq 0) 'Generation copied or scanned repeatedly.'
    Assert (-not (Test-Path -LiteralPath $script:Destination)) 'Generation created the backup directory.'
    Assert (Test-Path -LiteralPath $script:State.Index.Path) 'Index not saved.'
    Assert ([IO.Path]::GetFileName($script:State.Index.Path) -match '^TestiPhone16Pro_\d{8}_\d{6}.*\.json$') 'Device/timestamp filename missing.'
    Assert (-not $script:Awake) 'Keep-awake not released.'
}
Test-Case 'JSON round trip preserves Unicode names, zero bytes and sizes over 4 GB' {
    Reset-Fixture
    $unicodeName = ([string][char]0x7167) + ([string][char]0x7247) + '.MOV'
    $script:FakeSub.Entries = @((New-FakeFile $unicodeName ([uint64](5GB + 17))), (New-FakeFile 'EMPTY.AAE' 0))
    $null = Invoke-TestTask Generate
    $loaded = Import-PersistentIndex $script:State.Index.Path
    Assert ($loaded.Data.Files[0].Name -ceq $unicodeName) 'Unicode name changed.'
    Assert ($loaded.Data.Files[0].Size -eq (5GB + 17) -and $loaded.Data.Files[1].Size -eq 0) 'Size precision was lost.'
    Assert ($loaded.Data.GeneratedAt -ceq $script:State.Index.Data.GeneratedAt) 'Timestamp changed.'
    Assert ($loaded.Data.TotalBytes -eq (5GB + 17)) 'Total bytes changed.'
}
Test-Case 'Empty and single-file indexes retain array shape' {
    foreach ($n in @(0, 1)) {
        Reset-Fixture
        if ($n -eq 0) { $script:FakeSub.Entries = @() }
        else { $script:FakeSub.Entries = @(New-FakeFile 'ONE.JPG' 3) }
        $null = Invoke-TestTask Generate
        $loaded = Import-PersistentIndex $script:State.Index.Path
        Assert ($loaded.Data.Files -is [array] -and $loaded.Data.Files.Count -eq $n) 'Files lost its array shape.'
        $script:State.Index = $loaded; $script:ForbidDiscovery = $true
        $result = Invoke-TestTask Verify
        Assert ($result.Total -eq $n -and $script:Scans -eq 1) 'Loaded small/empty plan rescanned.'
    }
}
Test-Case 'Cancelled scan publishes no full index' {
    Reset-Fixture
    $script:FakeSub.Entries[-1].StopOnSize = $true
    $result = Invoke-TestTask Generate
    Assert $result.Stopped 'Cancel at end of scan was ignored.'
    Assert-NoPublishedIndex
}
Test-Case 'Cancellation during save removes the temporary file' {
    Reset-Fixture; $script:CancelWhenTemp = $true
    $result = Invoke-TestTask Generate
    Assert $result.Stopped 'Cancel during save was ignored.'
    Assert-NoPublishedIndex
}
Test-Case 'Inaccessible folder rejects a partial scan' {
    Reset-Fixture
    $script:FakeRoot.Entries += [pscustomobject]@{ Name = '202612_b'; IsFolder = $true; GetFolder = $null }
    Assert-Throws { Invoke-TestTask Generate }
    Assert-NoPublishedIndex
}
Test-Case 'Enumeration error, null enumeration and missing size reject scans' {
    foreach ($failure in @('Throw', 'Null', 'Size')) {
        Reset-Fixture
        switch ($failure) {
            Throw { $script:FakeSub.FailRead = $true }
            Null { $script:FakeSub.NullRead = $true }
            Size { $script:FakeSub.Entries[-1].Size = $null }
        }
        Assert-Throws { Invoke-TestTask Generate }
        Assert-NoPublishedIndex
    }
}
Test-Case 'Disconnect during a folder waits for the phone and rescans that folder' {
    Reset-Fixture
    $script:FakeSub.Entries[-1].DisconnectOnSize = $true
    $script:ReconnectOnWait = $true
    $result = Invoke-TestTask Generate
    Assert (-not $result.Stopped -and $result.Total -eq 3 -and $result.TotalBytes -eq 12) 'Rescan after reconnect gave a wrong index.'
    Assert ($script:FakeSub.Reads -eq 2 -and $script:RetryWaits -ge 1) 'Folder was not read again after the phone came back.'
    Assert ($script:State.Index.Data.FileCount -eq 3) 'Interrupted folder was saved twice or not at all.'
}
Test-Case 'Failed and cancelled regeneration preserve the previous active index' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $previous = $script:State.Index
    $script:FakeSub.FailRead = $true
    Assert-Throws { Invoke-TestTask Generate }
    Assert ([object]::ReferenceEquals($previous, $script:State.Index)) 'Failed scan replaced index.'
    $script:FakeSub.FailRead = $false; $script:StopRequested = $true
    $null = Invoke-TestTask Generate
    Assert ([object]::ReferenceEquals($previous, $script:State.Index)) 'Cancelled scan replaced index.'
    Assert (@(Get-ChildItem -LiteralPath $script:IndexDirectory | Where-Object Name -ne 'DCIMRescue.scan-progress.json').Count -eq 1) 'Unexpected saved index.'
}
Test-Case 'Save failure stops before copying and does not activate an index' {
    Reset-Fixture
    $script:IndexDirectory = Join-Path $script:CaseRoot 'absent'
    Assert-Throws { Invoke-TestTask Copy }
    Assert ($script:Copies -eq 0 -and $null -eq $script:State.Index) 'Copy proceeded after save failure.'
    $script:IndexDirectory = Join-Path $script:CaseRoot 'not-a-directory'
    [IO.File]::WriteAllText($script:IndexDirectory, 'This fixture forces a write error.')
    Assert-Throws { Invoke-TestTask Copy }
    Assert ($script:Copies -eq 0 -and $null -eq $script:State.Index) 'Copy proceeded after a disk-write error.'
}
Test-Case 'Repeated generation does not overwrite an existing JSON' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $firstPath = $script:State.Index.Path; $firstHash = (Get-FileHash -LiteralPath $firstPath).Hash
    $null = Invoke-TestTask Generate
    Assert ($firstPath -ne $script:State.Index.Path) 'Reused an existing filename.'
    Assert ((Get-FileHash -LiteralPath $firstPath).Hash -eq $firstHash) 'Original JSON was overwritten.'
}
Test-Case 'Corrupt JSON, unsupported schema and invalid metadata are rejected' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $validJson = Get-Content -LiteralPath $script:State.Index.Path -Raw
    $badPath = Join-Path $script:CaseRoot 'bad.json'
    foreach ($content in @('{broken', '[]', '{}', 'null', ('[' + $validJson + ']'))) {
        [IO.File]::WriteAllText($badPath, $content)
        Assert-Throws { Import-PersistentIndex $badPath }
    }
    $mutations = @(
        { param($d) $d.Version = 99 },
        { param($d) $d.Format = 'other' },
        { param($d) $d.GeneratedAt = 'yesterday' },
        { param($d) $d.FileCount++ },
        { param($d) $d.TotalBytes++ },
        { param($d) $d.Files[0].Size = -1 },
        { param($d) $d.Files[0].Size = 1.5 },
        { param($d) $d.Files[0].Size = '3' },
        { param($d) $d.Files[0].Name = '..\outside.jpg' },
        { param($d) $d.Files[0].Folder = 'C:\outside' },
        { param($d) $d.Files[0].Name = 'CON.jpg' },
        { param($d) $d.Files[0].Name = 'file.jpg:stream' },
        { param($d) $d.Files[1].Name = $d.Files[0].Name },
        { param($d) $d.Files = $null }
    )
    foreach ($mutation in $mutations) {
        $data = $validJson | ConvertFrom-Json
        & $mutation $data
        $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $badPath -Encoding UTF8
        Assert-Throws { Import-PersistentIndex $badPath }
    }
}
Test-Case 'Copy without an index scans fresh every time and never keeps a stale snapshot active' {
    Reset-Fixture
    $result = Invoke-TestTask Copy
    Assert ($result.Copied -eq 3 -and $result.Failed.Count -eq 0) 'Initial copy failed.'
    Assert ($script:Scans -eq 1 -and (Test-Path -LiteralPath (Get-SavedIndexPath))) 'Copy did not save its index.'
    Assert ($null -eq $script:State.Index) 'An automatic scan became the active index.'
    # A photo taken after the first copy must be picked up by the next copy.
    $script:FakeSub.Entries += New-FakeFile 'IMG_0004.HEIC' 6
    $result = Invoke-TestTask Copy
    Assert ($script:Scans -eq 2 -and $result.Skipped -eq 3 -and $result.Copied -eq 1) 'Second copy missed the new photo.'
    Assert (-not (($script:Logs -join '|') -match 'Using saved index')) 'Fresh scan was reported as a saved snapshot.'
}
Test-Case 'Generated index is reused and files deleted from the phone are skipped without retries' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $script:FakeSub.Entries = @($script:FakeSub.Entries[0], $script:FakeSub.Entries[1])
    $result = Invoke-TestTask Copy
    Assert ($script:Scans -eq 1) 'Active index was not reused.'
    Assert ($result.Copied -eq 2 -and $result.Failed.Count -eq 0 -and $result.NotOnPhone.Count -eq 1) 'Deleted file was not reported as gone.'
    Assert ($script:RetryWaits -eq 0) 'Deleted file was retried.'
    Assert (($script:Logs -join '|') -match 'Photos added or changed later') 'Snapshot warning missing.'
}
Test-Case 'Check without an index scans and saves, then loaded checks need no phone' {
    Reset-Fixture
    $result = Invoke-TestTask Verify
    Assert ($result.Missing.Count -eq 3 -and $script:Copies -eq 0) 'Verify copied or missed absent files.'
    Assert ($null -eq $script:State.Index) 'An automatic scan became the active index.'
    $script:State.Index = Import-PersistentIndex (Get-SavedIndexPath)
    $script:ForbidDiscovery = $true
    New-Item -ItemType Directory -Path (Join-Path $script:Destination '202612_a') -Force | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $script:Destination '202612_a\IMG_0001.JPG'), (New-Object byte[] 3))
    [IO.File]::WriteAllBytes((Join-Path $script:Destination '202612_a\IMG_0002.MOV'), (New-Object byte[] 2))
    $result = Invoke-TestTask Verify
    Assert ($result.Matching -eq 1 -and $result.WrongSize.Count -eq 1 -and $result.Missing.Count -eq 1) 'Wrong verification result.'
    Assert ($script:Scans -eq 1) 'Loaded check rescanned.'
}
Test-Case 'Stop during copy retains the index and next copy resumes without a full scan' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $script:StopAfterTransfer = $true
    $first = Invoke-TestTask Copy
    $saved = $script:State.Index
    Assert ($first.Stopped -and $null -ne $saved) 'Stopped copy lost index.'
    $script:StopRequested = $false; $script:StopAfterTransfer = $false
    $result = Invoke-TestTask Copy
    Assert ($result.Skipped -eq 1 -and $result.Copied -eq 2) 'Resume did not skip the finished file.'
    Assert ($script:Scans -eq 1 -and [object]::ReferenceEquals($saved, $script:State.Index)) 'Resume regenerated/replaced the index.'
}
Test-Case 'Clear keeps disk files and restores scanning on next task' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $path = $script:State.Index.Path
    Clear-PersistentIndex $script:State
    Assert ($null -eq $script:State.Index -and (Test-Path -LiteralPath $path)) 'Clear deleted a file or retained index.'
    $null = Invoke-TestTask Verify
    Assert ($script:Scans -eq 2) 'Clear did not restore scanning.'
}
Test-Case 'Retry and refreshed folder lookup still work with an active index' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $before = $script:DiscoveryCalls; $script:FailTransfers = 1
    $result = Invoke-TestTask Copy
    Assert ($result.Copied -eq 3 -and $script:Copies -eq 4 -and $script:RetryWaits -eq 1) 'Retry behavior changed.'
    Assert ($script:DiscoveryCalls -ge ($before + 2) -and $script:Scans -eq 1) 'Retry did not refresh the source folder or did a full scan.'
}
Test-Case 'Exhausted retries report failure without clearing the index' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $saved = $script:State.Index; $script:FailTransfers = 100
    $result = Invoke-TestTask Copy
    Assert ($result.Failed.Count -eq 3 -and (Test-Path -LiteralPath (Join-Path $script:Destination 'iphone-copy-failed.txt'))) 'Failed file reporting changed.'
    Assert ([object]::ReferenceEquals($saved, $script:State.Index)) 'Failed copy cleared the index.'
}
Test-Case 'Stop is honored during a loaded-index verification' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $script:StopCalls = 0
    $result = Invoke-IPhoneVerify -Destination $script:Destination -FileList $script:State.Index.Data.Files -ShouldStop { $script:StopCalls++; $script:StopCalls -gt 1 }
    Assert ($result.Stopped -and $result.Missing.Count -eq 1) 'Verification ignored Stop.'
}
Test-Case 'Original command-line calls still scan when FileList is omitted' {
    Reset-Fixture
    $result = Invoke-IPhoneCopy -Destination $script:Destination -ListOnly
    Assert ($result.Total -eq 3 -and $script:Scans -eq 1 -and $script:Copies -eq 0) 'CLI list behavior changed.'
    $result = Invoke-IPhoneVerify -Destination $script:Destination
    Assert ($result.Missing.Count -eq 3 -and $script:Scans -eq 2) 'CLI verify behavior changed.'
}

Test-Case 'Large JSON index (25000 files) loads with exact counts and sizes' {
    Reset-Fixture
    $files = New-Object 'System.Collections.Generic.List[object]'
    for ($i = 0; $i -lt 25000; $i++) {
        $files.Add([pscustomobject]@{ Folder = '202612_a'; Name = ('IMG_{0:D5}.MOV' -f $i); Size = [uint64](5GB + $i) })
    }
    $data = [pscustomobject]@{
        Format = 'DCIMRescue.PersistentIndex'; Version = 1; GeneratedAt = [DateTimeOffset]::Now.ToString('o')
        DeviceName = 'Large simulated library'; FileCount = 25000
        TotalBytes = [uint64]([decimal]25000 * 5GB + [decimal]24999 * 25000 / 2); Files = $files.ToArray()
    }
    $path = Join-Path $script:IndexDirectory 'large.json'
    $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
    $loaded = Import-PersistentIndex $path
    Assert ($loaded.Data.FileCount -eq 25000 -and $loaded.Data.TotalBytes -eq $data.TotalBytes -and $loaded.Data.Files[-1].Size -eq (5GB + 24999)) 'Large index lost metadata.'
}

function Add-ResumeFixture {
    $script:SecondSub = New-FakeFolder @((New-FakeFile 'B_0001.JPG' 6), (New-FakeFile 'B_0002.MOV' 7))
    $script:ThirdSub = New-FakeFolder @((New-FakeFile 'C_0001.JPG' 8))
    $script:FakeRoot.Entries += @(
        [pscustomobject]@{ Name = '202612_b'; IsFolder = $true; GetFolder = $script:SecondSub },
        [pscustomobject]@{ Name = '202612_c'; IsFolder = $true; GetFolder = $script:ThirdSub }
    )
}
function Prepare-InterruptedScan {
    Reset-Fixture; Add-ResumeFixture
    $script:SecondSub.FailRead = $true
    Assert-Throws { Invoke-TestTask Generate }
    $progress = Import-ScanCheckpoint $script:IndexDirectory
    Assert ($progress.CompletedFolders.Count -eq 1 -and $progress.FileCount -eq 3) 'First complete folder was not checkpointed.'
    Assert-NoPublishedIndex
}

Test-Case 'Resume after an error reuses complete folders and publishes only the full plan' {
    Prepare-InterruptedScan
    $saved = Import-ScanCheckpoint $script:IndexDirectory
    $script:State = [hashtable]::Synchronized(@{ Index = $null })
    $script:FakeSub.FailRead = $true # Any attempt to rescan folder A must fail.
    $script:SecondSub.FailRead = $false
    $result = Invoke-TestTask Generate
    Assert ($result.Total -eq 6 -and $result.TotalBytes -eq 33) 'Resumed metadata is incomplete.'
    Assert ($script:FakeSub.Reads -eq 1 -and $script:SecondSub.Reads -eq 2 -and $script:ThirdSub.Reads -eq 1) 'Wrong folders were rescanned.'
    Assert (-not (Test-Path -LiteralPath (Get-ScanCheckpointPath $script:IndexDirectory))) 'Completed scan progress was not retired.'
    Assert ($script:State.Index.Data.ScanStartedAt -ceq $saved.StartedAt) 'Resume lost the original scan start time.'
    $null = Import-PersistentIndex $script:State.Index.Path
}
Test-Case 'Stop halfway through a folder replays only that folder without duplicates' {
    Reset-Fixture; Add-ResumeFixture
    $script:SecondSub.Entries[0].StopOnSize = $true
    $result = Invoke-TestTask Generate
    Assert $result.Stopped 'Scan did not stop.'
    $progress = Import-ScanCheckpoint $script:IndexDirectory
    Assert ($progress.CompletedFolders.Count -eq 1 -and $progress.Files.Count -eq 3) 'Unfinished folder was checkpointed.'
    $script:StopRequested = $false; $script:SecondSub.Entries[0].StopOnSize = $false
    $script:FakeSub.FailRead = $true
    $result = Invoke-TestTask Generate
    Assert ($result.Total -eq 6 -and $script:SecondSub.Reads -eq 2 -and $script:FakeSub.Reads -eq 1) 'Mid-folder resume was incorrect.'
    Assert (@($script:State.Index.Data.Files | Group-Object Folder,Name | Where-Object Count -gt 1).Count -eq 0) 'Duplicate files after resume.'
}
Test-Case 'Disk progress resumes in a separate PowerShell process with no in-memory scan state' {
    Prepare-InterruptedScan
    $childPath = Join-Path $script:CaseRoot 'resume-child.ps1'
    $childScript = @'
param([string]$SourceDirectory, [string]$IndexDirectory)
$ErrorActionPreference = 'Stop'
$t = $null; $e = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $SourceDirectory 'iPhoneCopy.Core.ps1'), [ref]$t, [ref]$e)
$defs = ($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`n"
. ([scriptblock]::Create($defs))
. (Join-Path $SourceDirectory 'iPhoneCopy.Index.ps1')
function Set-KeepAwake([bool]$On) { }
function Get-IPhoneState { @{ Status = 'Ready'; Name = 'Offline child fixture'; Root = 'Fake root' } }
function Get-IPhoneSubFolder([string]$Name) {
    if ($Name -eq '202612_a') { throw 'Completed folder was rescanned in the new process.' }
    $entries = if ($Name -eq '202612_b') {
        @([pscustomobject]@{ IsFolder = $false; Name = 'B_0001.JPG'; Size = 6 }, [pscustomobject]@{ IsFolder = $false; Name = 'B_0002.MOV'; Size = 7 })
    } else { @([pscustomobject]@{ IsFolder = $false; Name = 'C_0001.JPG'; Size = 8 }) }
    $folder = [pscustomobject]@{ Entries = @($entries) }
    $folder | Add-Member ScriptMethod Items { , $this.Entries }
    $folder
}
function Copy-IPhoneItem { throw 'Transfers are forbidden in the resume child.' }
$state = [hashtable]::Synchronized(@{ Index = $null })
$result = Invoke-IndexedTask -Mode Generate -State $state -IndexDirectory $IndexDirectory
if ($result.Total -ne 6 -or $result.TotalBytes -ne 33) { throw 'Incorrect resumed plan.' }
Write-Output 'CHILD_RESUME_OK'
'@
    [IO.File]::WriteAllText($childPath, $childScript)
    $childOutput = & (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -STA -File $childPath -SourceDirectory $SourceDirectory -IndexDirectory $script:IndexDirectory
    Assert ($LASTEXITCODE -eq 0 -and $childOutput -contains 'CHILD_RESUME_OK') 'Separate process could not resume.'
    Assert (@(Get-ChildItem -LiteralPath $script:IndexDirectory -Filter '*.json').Count -eq 1) 'Child did not produce exactly one full index.'
}
Test-Case 'Progress cannot be loaded as a full index; corruption is rejected before scanning' {
    Prepare-InterruptedScan
    $path = Get-ScanCheckpointPath $script:IndexDirectory
    Assert-Throws { Import-PersistentIndex $path }
    $json = Get-Content -LiteralPath $path -Raw
    $mutations = @(
        { param($d) $d.CompletedFolders = @('202612_b') },
        { param($d) $d.Folders = @('..', '202612_b', '202612_c') },
        { param($d) $d.Folders = @('202612_a', '202612_a') },
        { param($d) $d.Files[0].Folder = '202612_b' },
        { param($d) $d.FileCount++ },
        { param($d) $d.TotalBytes++ },
        { param($d) $d.StartedAt = $null }
    )
    foreach ($mutation in $mutations) {
        $data = $json | ConvertFrom-Json; & $mutation $data
        $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
        Assert-Throws { Import-ScanCheckpoint $script:IndexDirectory }
    }
    [IO.File]::WriteAllText($path, '{broken')
    $before = $script:DiscoveryCalls
    Assert-Throws { Invoke-TestTask Generate }
    Assert ($script:DiscoveryCalls -eq $before -and (Get-Content -LiteralPath $path -Raw) -ceq '{broken') 'Bad checkpoint was used or overwritten automatically.'
    $script:SecondSub.FailRead = $false
    $result = Invoke-TestTask Generate -FreshScan
    Assert ($result.Total -eq 6 -and $script:FakeSub.Reads -eq 2) 'Explicit fresh scan did not recover from invalid progress.'
}
Test-Case 'Resume keeps the saved snapshot; fresh scan explicitly refreshes completed folders' {
    foreach ($fresh in @($false, $true)) {
        Prepare-InterruptedScan
        $script:FakeSub.Entries += New-FakeFile 'NEW.JPG' 9
        $script:SecondSub.FailRead = $false
        $result = Invoke-TestTask Generate -FreshScan:$fresh
        $expected = if ($fresh) { 7 } else { 6 }
        Assert ($result.Total -eq $expected) 'Resume/fresh semantics are wrong.'
        $expectedReads = if ($fresh) { 2 } else { 1 }
        Assert ($script:FakeSub.Reads -eq $expectedReads) 'Completed folder was refreshed unexpectedly or not refreshed when requested.'
    }
}
Test-Case 'Cancellation during final publication keeps all scan work for the next attempt' {
    Reset-Fixture; $script:CancelWhenTemp = $true
    $result = Invoke-TestTask Generate
    Assert $result.Stopped 'Final save cancellation was ignored.'
    $progress = Import-ScanCheckpoint $script:IndexDirectory
    Assert ($progress.CompletedFolders.Count -eq $progress.Folders.Count -and $progress.FileCount -eq 3) 'Finished scan was lost before JSON publication.'
    $script:CancelWhenTemp = $false; $script:FakeSub.FailRead = $true
    $result = Invoke-TestTask Generate
    Assert ($result.Total -eq 3 -and $script:FakeSub.Reads -eq 1) 'Completed checkpoint rescanned before publication.'
}
Test-Case 'A failed atomic checkpoint replacement preserves the previous file and removes the temporary file' {
    Prepare-InterruptedScan
    $path = Get-ScanCheckpointPath $script:IndexDirectory
    $hash = (Get-FileHash -LiteralPath $path).Hash
    $data = Import-ScanCheckpoint $script:IndexDirectory
    $held = [IO.File]::Open($path, 'Open', 'Read', 'None')
    try { Assert-Throws { Save-ScanCheckpoint $path $data } } finally { $held.Dispose() }
    Assert ((Get-FileHash -LiteralPath $path).Hash -eq $hash) 'Failed replacement damaged the previous checkpoint.'
    Assert (@(Get-ChildItem -LiteralPath $script:IndexDirectory -Filter '*.tmp' -Force).Count -eq 0) 'Failed replacement left a temporary file.'
}
Test-Case 'A second scan cannot overwrite progress while the scan lock is held' {
    Prepare-InterruptedScan
    $path = Get-ScanCheckpointPath $script:IndexDirectory
    $hash = (Get-FileHash -LiteralPath $path).Hash
    $held = [IO.File]::Open(($path + '.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try { Assert-Throws { Invoke-TestTask Generate -FreshScan } } finally { $held.Dispose() }
    Assert ((Get-FileHash -LiteralPath $path).Hash -eq $hash) 'Concurrent scan replaced progress.'
}
Test-Case 'Copy and verify resume an incomplete scan before using its full index' {
    foreach ($mode in @('Copy', 'Verify')) {
        Prepare-InterruptedScan
        $script:SecondSub.FailRead = $false; $script:FakeSub.FailRead = $true
        # Copy may enumerate a completed source folder to locate files for transfer. This
        # differs from full metadata rescanning, counted by the progress log/scan function.
        if ($mode -eq 'Copy') {
            New-Item -ItemType Directory -Path (Join-Path $script:Destination '202612_a') -Force | Out-Null
            foreach ($file in $script:FakeSub.Entries) {
                [IO.File]::WriteAllBytes((Join-Path (Join-Path $script:Destination '202612_a') $file.Name), (New-Object byte[] ([int]$file.Size)))
            }
        }
        $result = Invoke-TestTask $mode
        Assert ($result.Total -eq 6 -and $script:FakeSub.Reads -eq 1) 'Task did not resume before using the completed plan.'
        Assert ($null -eq $script:State.Index -and (Test-Path -LiteralPath (Get-SavedIndexPath))) 'Resumed scan was not saved, or became the active index.'
        if ($mode -eq 'Copy') { Assert ($result.Copied -eq 3 -and $result.Skipped -eq 3) 'Resumed copy result is wrong.' }
        else { Assert ($result.Missing.Count -eq 6 -and $script:Copies -eq 0) 'Resumed verify result is wrong.' }
    }
}
Test-Case 'Clear and an early Stop keep the checkpoint on disk' {
    Prepare-InterruptedScan
    $path = Get-ScanCheckpointPath $script:IndexDirectory
    $hash = (Get-FileHash -LiteralPath $path).Hash
    Clear-PersistentIndex $script:State
    $script:StopRequested = $true
    $result = Invoke-TestTask Generate
    Assert ($result.Stopped -and (Get-FileHash -LiteralPath $path).Hash -eq $hash) 'Clear or early Stop destroyed progress.'
}

function New-BlankName($File) { $File.Name = ''; $File }
function Add-IssueFolder([object[]]$Entries) {
    # Mirrors issue #5: a current-month folder with two files whose names the driver did not report.
    $script:IssueSub = New-FakeFolder $Entries
    $script:FakeRoot.Entries += [pscustomobject]@{ Name = '202612__'; IsFolder = $true; GetFolder = $script:IssueSub }
}
function Get-CaughtMessage([scriptblock]$Action) {
    try { & $Action | Out-Null } catch { return $_.Exception.Message }
    throw 'ASSERTION FAILED: Expected an error.'
}

Test-Case 'File name checks reject unsafe names and accept normal ones' {
    $bad = @($null, '', '   ', '.', '..', 'a<b.jpg', 'a:b.jpg', 'x/y.jpg', 'x\y.jpg', 'IMG.JPG.', 'IMG.JPG ',
        'CON', 'con.jpg', 'NUL.txt', 'COM1.MOV', 'LPT9', 5)
    foreach ($name in $bad) { Assert ($null -ne (Get-FileNameProblem $name)) "Unsafe name accepted: '$name'." }
    $good = @('IMG_0001.HEIC', (([string][char]0x7167) + '.MOV'), 'CONSOLE.JPG', 'COM10.JPG', '.hidden', 'a b.jpg')
    foreach ($name in $good) { Assert ($null -eq (Get-FileNameProblem $name)) "Safe name rejected: '$name'." }
    Assert ((Get-FileNameProblem '') -eq 'empty name' -and (Get-FileNameProblem $null) -eq 'missing name') 'Reasons are not specific.'
    Assert ((Get-FileNameProblem 'CON.jpg') -eq 'reserved Windows name' -and (Get-FileNameProblem 'a.') -eq 'ends with a period or space') 'Reasons are not specific.'
}
Test-Case 'Empty file names are left out with details instead of blocking the index (issue #5)' {
    Reset-Fixture
    Add-IssueFolder @((New-FakeFile 'IMG_9001.HEIC' 9), (New-BlankName (New-FakeFile 'IMG_9002.HEIC' 295819)), (New-BlankName (New-FakeFile 'IMG_9003.MOV' 262101)))
    $result = Invoke-TestTask Generate
    Assert (-not $result.Stopped -and $result.Total -eq 4 -and $result.TotalBytes -eq 21) 'Valid files were not indexed.'
    Assert ($result.Unreadable.Count -eq 2) 'Unreadable files were not reported.'
    $entry = $script:State.Index.Data.Unreadable[0]
    Assert ($entry.Folder -ceq '202612__' -and $entry.Name -ceq '' -and $entry.Size -eq 295819 -and $entry.Reason -eq 'empty name') 'Unreadable entry lacks details.'
    Assert (-not (Test-Path -LiteralPath (Get-ScanCheckpointPath $script:IndexDirectory))) 'Scan progress was not retired.'
    Assert ($script:IssueSub.Reads -eq 2 -and $script:FakeSub.Reads -eq 1) 'Only the affected folder should be read again.'
    $log = $script:Logs -join "`n"
    Assert ($log -match '202612__\\\(no name\) - 295819 bytes - empty name' -and $log -match 'PARTIAL index') 'Log does not name the folder, size and reason.'
    $loaded = Import-PersistentIndex $script:State.Index.Path
    Assert ($loaded.Data.FileCount -eq 4 -and @($loaded.Data.Unreadable).Count -eq 2 -and $loaded.Data.Unreadable[1].Size -eq 262101) 'Partial index did not round-trip.'
}
Test-Case 'A name missing for a moment is read again, also from the display path' {
    foreach ($case in @('ItemRetry', 'FolderRetry', 'DisplayPath')) {
        Reset-Fixture
        $file = New-BlankName (New-FakeFile 'IMG_9002.HEIC' 7)
        switch ($case) {
            ItemRetry { $file.NameAfterReads = 2 }   # first read empty, short re-read works
            FolderRetry { $file.NameAfterReads = 4 } # all three reads empty, works when the folder is read again
            DisplayPath { $file.PathDisplay = 'This PC\Apple iPhone\Internal Storage\202612__\IMG_9002.HEIC' }
        }
        Add-IssueFolder @((New-FakeFile 'IMG_9001.HEIC' 9), $file)
        $result = Invoke-TestTask Generate
        Assert ($result.Total -eq 5 -and $result.Unreadable.Count -eq 0) "$case did not recover the name."
        Assert (@($script:State.Index.Data.Files | Where-Object Name -ceq 'IMG_9002.HEIC').Count -eq 1) "$case indexed the wrong name."
        $expectedReads = if ($case -eq 'FolderRetry') { 2 } else { 1 }
        Assert ($script:IssueSub.Reads -eq $expectedReads) "$case read the folder $($script:IssueSub.Reads) times."
        Assert ($null -eq $script:State.Index.Data.Unreadable) "$case saved a partial index."
    }
}
Test-Case 'Duplicate and unsafe names on the phone are reported instead of failing the scan' {
    Reset-Fixture
    Add-IssueFolder @((New-FakeFile 'IMG_1.JPG' 1), (New-FakeFile 'img_1.jpg' 2), (New-FakeFile 'CON.JPG' 3), (New-FakeFile 'bad:name.JPG' 4))
    $result = Invoke-TestTask Generate
    Assert ($result.Total -eq 4 -and $result.Unreadable.Count -eq 3) 'Duplicate or unsafe names were not separated.'
    $reasons = @($result.Unreadable | ForEach-Object Reason)
    Assert ($reasons -contains 'duplicate name in this folder' -and $reasons -contains 'reserved Windows name' -and $reasons -contains 'invalid Windows characters') 'Reasons are missing.'
}
Test-Case 'Copy with a partial index copies the rest, resumes and never claims a complete backup' {
    Reset-Fixture
    Add-IssueFolder @((New-FakeFile 'IMG_9001.HEIC' 9), (New-BlankName (New-FakeFile 'IMG_9002.HEIC' 295819)), (New-BlankName (New-FakeFile 'IMG_9003.MOV' 262101)))
    $null = Invoke-TestTask Generate
    $report = Join-Path $script:Destination 'iphone-copy-unreadable.txt'
    $script:StopAfterTransfer = $true
    $first = Invoke-TestTask Copy
    Assert ($first.Stopped -and (Test-Path -LiteralPath $report)) 'Stopped partial copy lost the report.'
    $script:StopRequested = $false; $script:StopAfterTransfer = $false; $script:Logs.Clear()
    $result = Invoke-TestTask Copy
    Assert ($result.Copied -eq 3 -and $result.Skipped -eq 1 -and $result.Failed.Count -eq 0 -and $result.Unreadable.Count -eq 2) 'Resumed partial copy is wrong.'
    Assert ($script:Copies -eq 4) 'Unreadable files were transferred.'
    $text = Get-Content -LiteralPath $report -Raw
    Assert ($text -match '202612__\\\(no name\) - 295819 bytes - empty name' -and $text -match '262101') 'Report lacks the left-out files.'
    $log = $script:Logs -join "`n"
    Assert ($log -match 'PARTIAL BACKUP' -and $log -notmatch 'All files copied successfully') 'Partial backup was reported as complete.'
    $verify = Invoke-TestTask Verify
    Assert ($verify.Matching -eq 4 -and $verify.Unreadable.Count -eq 2 -and (($script:Logs -join "`n") -match 'The backup is PARTIAL')) 'Check did not flag the partial backup.'
    # Names readable again: a new index is complete and the stale report is removed.
    foreach ($file in $script:IssueSub.Entries) { $file.Name = $file.RealName; if ($file.Size -gt 64) { $file.Size = 8 } }
    Clear-PersistentIndex $script:State; $script:Logs.Clear()
    $result = Invoke-TestTask Copy
    Assert ($result.Unreadable.Count -eq 0 -and $result.Copied -eq 2 -and -not (Test-Path -LiteralPath $report)) 'Complete copy kept the old report.'
    Assert (($script:Logs -join "`n") -match 'All files copied successfully') 'Complete copy not reported as complete.'
}
Test-Case 'Scan progress with empty names from older versions resumes by reading only that folder (issue #5)' {
    Reset-Fixture; Add-ResumeFixture
    $script:ThirdSub.FailRead = $true
    Assert-Throws { Invoke-TestTask Generate }
    $path = Get-ScanCheckpointPath $script:IndexDirectory
    $data = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $data.PSObject.Properties.Remove('Unreadable') # the format written before this fix
    $data.Files = @($data.Files) + @([pscustomobject]@{ Folder = '202612_a'; Name = ''; Size = 5 }, [pscustomobject]@{ Folder = '202612_a'; Name = ''; Size = 6 })
    $data.FileCount = $data.Files.Count; $data.TotalBytes = 3 + 4 + 5 + 6 + 7 + 5 + 6
    $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
    $progress = Import-ScanCheckpoint $script:IndexDirectory
    Assert ((@($progress.CompletedFolders) -join ',') -ceq '202612_b' -and (@($progress.Folders) -join ',') -ceq '202612_b,202612_a,202612_c') 'Affected folder was not moved back into the plan.'
    Assert ((@($progress.RescanFolders) -join ',') -ceq '202612_a' -and $progress.FileCount -eq 2 -and $progress.TotalBytes -eq 13) 'Wrong resumable state.'
    $script:ThirdSub.FailRead = $false; $script:SecondSub.FailRead = $true # completed folder B must not be read again
    $result = Invoke-TestTask Generate
    Assert ($result.Total -eq 6 -and $result.TotalBytes -eq 33 -and $result.Unreadable.Count -eq 0) 'Resume did not rebuild the affected folder.'
    Assert ($script:FakeSub.Reads -eq 2 -and $script:SecondSub.Reads -eq 1) 'Wrong folders were read again.'
    $null = Import-PersistentIndex $script:State.Index.Path
}
Test-Case 'Large scan progress with a few unusable names keeps every valid entry' {
    Reset-Fixture
    $folders = @(1..80 | ForEach-Object { '2025{0:D2}_a' -f $_ }) + '202612__'
    $files = New-Object 'System.Collections.Generic.List[object]'
    foreach ($folder in $folders[0..79]) { for ($i = 0; $i -lt 194; $i++) { $files.Add([pscustomobject]@{ Folder = $folder; Name = ('IMG_{0:D4}.HEIC' -f $i); Size = 10 }) } }
    for ($i = 0; $i -lt 40; $i++) { $files.Add([pscustomobject]@{ Folder = '202612__'; Name = ('IMG_{0:D4}.HEIC' -f $i); Size = 10 }) }
    $files.Add([pscustomobject]@{ Folder = '202612__'; Name = ''; Size = 295819 })
    $files.Add([pscustomobject]@{ Folder = '202612__'; Name = ''; Size = 262101 })
    $now = [DateTimeOffset]::Now.ToString('o')
    $data = [pscustomobject]@{
        Format = 'DCIMRescue.ScanProgress'; Version = 1; StartedAt = $now; UpdatedAt = $now; DeviceName = 'Large simulated library'
        Folders = $folders; CompletedFolders = $folders; FileCount = 15562; TotalBytes = 15560 * 10 + 295819 + 262101; Files = $files.ToArray()
    }
    $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Get-ScanCheckpointPath $script:IndexDirectory) -Encoding UTF8
    $progress = Import-ScanCheckpoint $script:IndexDirectory
    Assert ($progress.FileCount -eq 15520 -and $progress.TotalBytes -eq 155200 -and @($progress.CompletedFolders).Count -eq 80) 'Valid entries were lost.'
    Assert ((@($progress.RescanFolders) -join ',') -ceq '202612__' -and @($progress.Folders)[-1] -ceq '202612__') 'Affected folder is not scheduled for a new read.'
}
Test-Case 'Invalid index errors name the folder, file, size and reason' {
    Reset-Fixture; $null = Invoke-TestTask Generate
    $validJson = Get-Content -LiteralPath $script:State.Index.Path -Raw
    $badPath = Join-Path $script:CaseRoot 'bad.json'
    $data = $validJson | ConvertFrom-Json; $data.Files[0].Name = ''
    $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $badPath -Encoding UTF8
    $message = Get-CaughtMessage { Import-PersistentIndex $badPath }
    Assert ($message -match '202612_a\\\(no name\) - 3 bytes - empty name') "Error lacks details: $message"
    foreach ($mutation in @(
        { param($d) $d | Add-Member NoteProperty Unreadable 'not a list' },
        { param($d) $d | Add-Member NoteProperty Unreadable @([pscustomobject]@{ Folder = '..'; Name = ''; Size = 1; Reason = 'empty name' }) },
        { param($d) $d | Add-Member NoteProperty Unreadable @([pscustomobject]@{ Folder = '202612_a'; Name = ''; Size = -1; Reason = 'empty name' }) }
    )) {
        $data = $validJson | ConvertFrom-Json; & $mutation $data
        $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $badPath -Encoding UTF8
        Assert-Throws { Import-PersistentIndex $badPath }
    }
}
Test-Case 'Command-line copy without an index never uses an unusable name as a path' {
    Reset-Fixture
    $script:FakeSub.Entries += @((New-FakeFile '..' 4), (New-BlankName (New-FakeFile 'IMG_9.JPG' 5)))
    $result = Invoke-IPhoneCopy -Destination $script:Destination
    Assert ($result.Copied -eq 3 -and $script:Copies -eq 3 -and $result.Unreadable.Count -eq 2) 'Unusable names reached the copy step.'
    Assert (Test-Path -LiteralPath (Join-Path $script:Destination 'iphone-copy-unreadable.txt')) 'CLI copy did not write the report.'
    $verify = Invoke-IPhoneVerify -Destination $script:Destination
    Assert ($verify.Matching -eq 3 -and $verify.Missing.Count -eq 0 -and $verify.Unreadable.Count -eq 2) 'CLI check did not report unreadable names.'
}

function Get-IndexFileCount { @(Get-ChildItem -LiteralPath $script:IndexDirectory -Filter '*.json' | Where-Object Name -ne 'DCIMRescue.scan-progress.json').Count }
Test-Case 'Rescan reads only folders with unreadable names and saves a complete index (issue #5)' {
    Reset-Fixture
    Add-IssueFolder @((New-FakeFile 'IMG_9001.HEIC' 9), (New-BlankName (New-FakeFile 'IMG_9002.HEIC' 7)), (New-BlankName (New-FakeFile 'IMG_9003.MOV' 8)))
    $null = Invoke-TestTask Generate
    $old = $script:State.Index
    $oldHash = (Get-FileHash -LiteralPath $old.Path).Hash
    foreach ($file in $script:IssueSub.Entries) { $file.Name = $file.RealName }
    $readsBefore = $script:IssueSub.Reads
    $result = Invoke-TestTask Rescan
    Assert (-not $result.Stopped -and $result.Total -eq 6 -and $result.TotalBytes -eq 36 -and $result.Unreadable.Count -eq 0) 'Rescan did not recover the names.'
    Assert ($script:FakeSub.Reads -eq 1 -and $script:IssueSub.Reads -eq $readsBefore + 1) 'Rescan read folders without unreadable names.'
    Assert ($script:State.Index.Path -ne $old.Path -and (Get-FileHash -LiteralPath $old.Path).Hash -eq $oldHash -and (Get-IndexFileCount) -eq 2) 'Rescan replaced the old index file.'
    $loaded = Import-PersistentIndex $script:State.Index.Path
    Assert ($null -eq $loaded.Data.Unreadable -and $loaded.Data.ScanStartedAt -ceq $old.Data.ScanStartedAt) 'New index is not complete or lost the original scan start.'
    Assert (@($loaded.Data.Files | Where-Object { $_.Folder -ceq '202612__' }).Count -eq 3) 'Rescanned folder is incomplete.'
    Assert (($script:Logs -join "`n") -match 'all names were read') 'Rescan result was not logged.'
}
Test-Case 'Rescan keeps a partial index when names stay unreadable; errors and Stop change nothing' {
    Reset-Fixture
    Add-IssueFolder @((New-FakeFile 'IMG_9001.HEIC' 9), (New-BlankName (New-FakeFile 'IMG_9002.HEIC' 295819)))
    $null = Invoke-TestTask Generate
    $result = Invoke-TestTask Rescan
    Assert ($result.Total -eq 4 -and $result.Unreadable.Count -eq 1 -and @($script:State.Index.Data.Unreadable).Count -eq 1) 'Still-unreadable name was lost.'
    Assert ((Get-IndexFileCount) -eq 2) 'Rescan did not save a new index.'
    $before = $script:State.Index
    $script:IssueSub.FailRead = $true
    Assert-Throws { Invoke-TestTask Rescan }
    Assert ([object]::ReferenceEquals($before, $script:State.Index) -and (Get-IndexFileCount) -eq 2) 'Failed rescan changed the index.'
    $script:IssueSub.FailRead = $false; $script:StopRequested = $true
    $result = Invoke-TestTask Rescan
    Assert ($result.Stopped -and [object]::ReferenceEquals($before, $script:State.Index) -and (Get-IndexFileCount) -eq 2) 'Stopped rescan changed the index.'
    Assert (@(Get-ChildItem -LiteralPath $script:IndexDirectory -Filter '*.tmp' -Force).Count -eq 0 -and -not $script:Awake) 'Rescan left a temporary file or kept the PC awake.'
    $script:StopRequested = $false
    Reset-Fixture; $null = Invoke-TestTask Generate
    Assert-Throws { Invoke-TestTask Rescan } # a complete index has nothing to rescan
    $script:State.Index = $null
    Assert-Throws { Invoke-TestTask Rescan }
}

# Read only the ETA formatter from the GUI; never construct/show the real application.
$tokens = $null; $parseErrors = $null
$guiAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $SourceDirectory 'iPhoneCopyGUI.ps1'), [ref]$tokens, [ref]$parseErrors)
$etaFunction = $guiAst.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Get-CopyEtaText' }
. ([scriptblock]::Create($etaFunction.Extent.Text))
function New-TestEtaProgress($Seconds) {
    $eta = if ($null -eq $Seconds) { $null } else { [TimeSpan]::FromSeconds($Seconds) }
    [pscustomobject]@{ Eta = $eta }
}
function New-TestEtaState { @{ Seconds = $null; UpdatedAt = 0.0; LastProgress = $null } }

Test-Case 'ETA retains its value on skipped files or missing speed samples' {
    $state = New-TestEtaState
    Assert ((Get-CopyEtaText (New-TestEtaProgress $null) $state 0) -eq 'estimating time...') 'Expected speed warm-up.'
    $text = Get-CopyEtaText (New-TestEtaProgress 1800) $state 10
    Assert ($text -eq 'about 30 min left') 'Wrong first estimate.'
    Assert ((Get-CopyEtaText (New-TestEtaProgress $null) $state 25) -eq $text) 'Skip reset the ETA.'
}
Test-Case 'ETA does not jump for rapid updates, outliers or repeated stale events' {
    $state = New-TestEtaState
    $null = Get-CopyEtaText (New-TestEtaProgress 3600) $state 10
    foreach ($second in 11..19) { $null = Get-CopyEtaText (New-TestEtaProgress 36000) $state $second }
    Assert ($state.Seconds -eq 3600) 'ETA refreshed more often than every ten seconds.'
    $outlier = New-TestEtaProgress 36000
    $null = Get-CopyEtaText $outlier $state 20
    Assert ($state.Seconds -le 3960) 'Large speed fluctuation jolted ETA.'
    $shown = $state.Seconds
    $null = Get-CopyEtaText $outlier $state 40
    Assert ($state.Seconds -eq $shown) 'Stale progress was repeatedly smoothed while a file was transferring.'
    $null = Get-CopyEtaText (New-TestEtaProgress 60) $state 50
    Assert ($state.Seconds -ge ($shown * 0.9)) 'Skipping many existing files caused a sudden ETA collapse.'
}
Test-Case 'ETA shows approximate minutes, handles more than 24 hours and resets for a new run' {
    $state = New-TestEtaState
    Assert ((Get-CopyEtaText (New-TestEtaProgress (27 * 3600 + 120)) $state 10) -eq 'about 27 h 2 min left') 'ETA wrapped at 24 hours.'
    Assert ((Get-CopyEtaText (New-TestEtaProgress 0) $state 11) -eq 'finishing...') 'Completion did not clear the old estimate.'
    $state = New-TestEtaState
    Assert ((Get-CopyEtaText (New-TestEtaProgress $null) $state 0) -eq 'estimating time...') 'A new run kept the previous ETA.'
}
Test-Case 'Copy progress retains measured speed when later files are already present' {
    Reset-Fixture
    $null = Invoke-TestTask Generate
    $destFolder = Join-Path $script:Destination '202612_a'
    New-Item -ItemType Directory -Path $destFolder -Force | Out-Null
    foreach ($file in $script:FakeSub.Entries | Select-Object -Skip 1) {
        [IO.File]::WriteAllBytes((Join-Path $destFolder $file.Name), (New-Object byte[] ([int]$file.Size)))
    }
    $script:EtaProgress = New-Object 'System.Collections.Generic.List[object]'
    $script:EtaTestDelay = 10500 # One real timing sample, local mock only; no phone transfer.
    $result = Invoke-IPhoneCopy -Destination $script:Destination -FileList $script:State.Index.Data.Files -Progress { param($p) $script:EtaProgress.Add($p) }
    Assert ($result.Copied -eq 1 -and $result.Skipped -eq 2) 'Copy/skip behavior changed.'
    Assert ($script:EtaProgress.Count -eq 3 -and $script:EtaProgress[0].Speed -gt 0) 'No measured speed after warm-up.'
    Assert ($script:EtaProgress[1].Speed -eq $script:EtaProgress[0].Speed -and $script:EtaProgress[2].Speed -eq $script:EtaProgress[0].Speed) 'Skipping existing files reset the measured speed.'
    Assert ($null -ne $script:EtaProgress[1].Eta) 'Skip lost the ETA.'
}

$script:TestResults | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $WorkDirectory 'results.json') -Encoding UTF8
# The default work folder is removed after a successful run; failures stop earlier and keep it
# for inspection. A folder passed with -WorkDirectory, or -KeepWorkDirectory, is always kept.
if ($autoWorkDirectory -and -not $KeepWorkDirectory) {
    Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    $WorkDirectory = '(removed)'
}
Write-Host ("{0} tests passed under PowerShell {1}. Fixtures/report: {2}" -f $script:TestsPassed, $PSVersionTable.PSVersion, $WorkDirectory)
