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
    $file = [pscustomobject]@{ Name = $Name; Size = $Size; IsFolder = $false; StopOnSize = $false; DisconnectOnSize = $false }
    $file | Add-Member ScriptMethod ExtendedProperty {
        param($Property)
        if ($Property -eq 'System.FileName') { return $this.Name }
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
