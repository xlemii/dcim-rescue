# Offline tests: function definitions only, fake phone/Shell objects, tiny local files.
param(
    [string]$SourceDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) 'src'),
    [string]$WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) ('DCIMRescueCopyTests-' + [guid]::NewGuid().ToString('N'))),
    [string]$LegacyIndexPath,
    [string]$LegacySourceDirectory,
    [switch]$KeepWorkDirectory
)
$autoWorkDirectory = -not $PSBoundParameters.ContainsKey('WorkDirectory')
$ErrorActionPreference = 'Stop'
$SourceDirectory = (Get-Item -LiteralPath $SourceDirectory).FullName
New-Item -ItemType Directory -Path $WorkDirectory -Force | Out-Null
$WorkDirectory = (Get-Item -LiteralPath $WorkDirectory).FullName
$results = New-Object 'System.Collections.Generic.List[object]'
function Assert($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Test-Case([string]$Name, [scriptblock]$Action) {
    & $Action
    $results.Add([pscustomobject]@{ Test = $Name; Result = 'PASS' })
    Write-Host "PASS $Name"
}
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $SourceDirectory 'iPhoneCopy.Core.ps1'), [ref]$tokens, [ref]$errors)
Assert ($errors.Count -eq 0) 'Core syntax error.'
. ([scriptblock]::Create(($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`r`n"))
. (Join-Path $SourceDirectory 'iPhoneCopy.Index.ps1')
$script:RealCopy = ${function:Copy-IPhoneItem}
function Set-KeepAwake([bool]$On) { }
function Get-IPhoneFileList { throw 'No scan is allowed in these loaded-index tests.' }
function Get-IPhoneState {
    $script:Discoveries++
    if ($script:ForbidDiscovery) { throw 'Unexpected phone access.' }
    if ($script:DiscoveryError) { $script:DiscoveryError = $false; throw 'Simulated discovery failure.' }
    @{ Status = 'Ready'; Name = 'Fake phone'; Root = $script:Root }
}
function Wait-Seconds([int]$Seconds) {
    $script:Retries++
    if ($script:ReplacementRoot) { $script:Root = $script:ReplacementRoot; $script:ReplacementRoot = $null }
    if ($script:CancelRetry) { $script:StopRequested = $true }
}
function New-TestFile([string]$Name, [uint64]$Size = 4) {
    $item = [pscustomobject]@{ Name = $Name; Size = $Size; IsFolder = $false }
    $item | Add-Member ScriptMethod ExtendedProperty { param($p) if ($p -eq 'System.FileName') { $this.Name } else { $this.Size } }
    $item
}
function New-TestFolder([object[]]$Entries, [string]$Lookup = 'Direct') {
    $folder = [pscustomobject]@{ Entries = $Entries; Lookup = $Lookup; Reads = 0; Lookups = 0; FailReads = $false; CancelRead = $false }
    $folder | Add-Member ScriptMethod Items {
        $this.Reads++
        if ($this.FailReads) { throw 'Simulated disconnected folder.' }
        if ($this.CancelRead) { $script:StopRequested = $true }
        , $this.Entries
    }
    $folder | Add-Member ScriptMethod ParseName {
        param($name)
        $this.Lookups++
        switch ($this.Lookup) {
            Throw { throw 'This driver does not implement ParseName.' }
            Null { return $null }
            Wrong { return (New-TestFile 'WRONG.JPG') }
            Folder { return [pscustomobject]@{ Name = $name; IsFolder = $true } }
        }
        $this.Entries | Where-Object Name -eq $name | Select-Object -First 1
    }
    $folder
}
function Reset-Fixture([string]$Lookup = 'Direct') {
    $script:Destination = Join-Path $WorkDirectory ([guid]::NewGuid().ToString('N'))
    $script:Discoveries = 0; $script:Retries = 0; $script:Transfers = 0
    $script:ForbidDiscovery = $false; $script:DiscoveryError = $false; $script:CancelRetry = $false
    $script:StopRequested = $false; $script:StopAfterTransfer = $false; $script:FailTransfers = 0
    $script:ReplacementRoot = $null; $script:ExpectedItem = $null
    $script:FolderA = New-TestFolder @((New-TestFile 'ONE.JPG'), (New-TestFile 'TWO.JPG')) $Lookup
    $script:FolderB = New-TestFolder @((New-TestFile 'THREE.JPG')) $Lookup
    $script:Root = New-TestFolder @(
        [pscustomobject]@{ Name = '202612_a'; IsFolder = $true; GetFolder = $script:FolderA },
        [pscustomobject]@{ Name = '202612_b'; IsFolder = $true; GetFolder = $script:FolderB }
    )
    # The original full-index schema, without the optional NEW2 ScanStartedAt field.
    $data = [pscustomobject]@{
        Format = 'DCIMRescue.PersistentIndex'; Version = 1; GeneratedAt = [DateTimeOffset]::Now.ToString('o')
        DeviceName = 'Fake phone'; FileCount = 3; TotalBytes = 12
        Files = @(
            [pscustomobject]@{ Folder = '202612_a'; Name = 'ONE.JPG'; Size = 4 },
            [pscustomobject]@{ Folder = '202612_a'; Name = 'TWO.JPG'; Size = 4 },
            [pscustomobject]@{ Folder = '202612_b'; Name = 'THREE.JPG'; Size = 4 }
        )
    }
    $path = Join-Path $WorkDirectory ([guid]::NewGuid().ToString('N') + '.json')
    $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
    $script:State = @{ Index = (Import-PersistentIndex $path) }
    $script:StopCheck = { $script:StopRequested }
    $script:LogFile = $null; $script:LogSink = $null; $script:ProgressSink = $null
}
function Copy-IPhoneItem($Item, [string]$DestDir, [string]$Target, [uint64]$Expected, [int]$StallSeconds) {
    $script:Transfers++
    if ($script:FailTransfers -gt 0) { $script:FailTransfers--; return 'Failed' }
    if ($script:ExpectedItem) { Assert ([object]::ReferenceEquals($Item, $script:ExpectedItem)) 'Reused a stale item after reconnect.' }
    Assert ($Expected -le 64) 'Fixture must be small.'
    [IO.File]::WriteAllBytes($Target, (New-Object byte[] ([int]$Expected)))
    if ($script:StopAfterTransfer) { $script:StopRequested = $true; return 'Stopped' }
    'Ok'
}
function Invoke-TestTask([string]$Mode = 'Copy', [int]$MaxRetries = 3, [AllowNull()][string[]]$CopyFolders = $null) {
    $arguments = @{
        Mode = $Mode; State = $script:State; IndexDirectory = $WorkDirectory
        Destination = $script:Destination; MaxRetries = $MaxRetries; ShouldStop = { $script:StopRequested }
    }
    if ($PSBoundParameters.ContainsKey('CopyFolders')) { $arguments.CopyFolders = $CopyFolders }
    Invoke-IndexedTask @arguments
}

Test-Case 'Old JSON copies across folders without full source-folder enumeration or repeated discovery' {
    Reset-Fixture
    $result = Invoke-TestTask
    Assert ($result.Copied -eq 3 -and $result.Failed.Count -eq 0) 'Copy failed.'
    Assert ($script:Discoveries -eq 1 -and $script:Root.Reads -eq 1) 'Repeated device/root discovery.'
    Assert ($script:FolderA.Reads -eq 0 -and $script:FolderB.Reads -eq 0) 'Direct lookup enumerated all source files.'
    Assert ($script:FolderA.Lookups -eq 2 -and $script:FolderB.Lookups -eq 1) 'Wrong lookup count.'
    $script:ForbidDiscovery = $true
    $result = Invoke-TestTask
    Assert ($result.Skipped -eq 3 -and $script:Transfers -eq 3) 'Completed files were transferred again.'
    Assert ((Invoke-TestTask Verify).Matching -eq 3) 'Loaded-index verification failed.'
}
Test-Case 'Selected indexed folders limit copying and unreadable reporting to that selection' {
    Reset-Fixture
    $script:State.Index.Data | Add-Member -NotePropertyName Unreadable -NotePropertyValue @([pscustomobject]@{
        Folder = '202612_a'; Name = ''; Size = 4; Reason = 'name unavailable'
    })
    New-Item -ItemType Directory -Path $script:Destination -Force | Out-Null
    $reportPath = Join-Path $script:Destination 'iphone-copy-unreadable.txt'
    Set-Content -LiteralPath $reportPath -Value 'existing unreadable report'
    $result = Invoke-TestTask -CopyFolders @('202612_b')
    Assert ($result.Total -eq 1 -and $result.Copied -eq 1 -and $result.Unreadable.Count -eq 0) 'Copy included files or unreadable entries outside the selected folder.'
    Assert ($script:FolderA.Lookups -eq 0 -and $script:FolderB.Lookups -eq 1) 'Copy accessed an unselected source folder.'
    Assert ((Get-Content -LiteralPath $reportPath -Raw).Trim() -eq 'existing unreadable report') 'A selective copy removed an unreadable report from an earlier run.'

    Reset-Fixture
    $script:State.Index.Data | Add-Member -NotePropertyName Unreadable -NotePropertyValue @([pscustomobject]@{
        Folder = '202612_a'; Name = ''; Size = 4; Reason = 'name unavailable'
    })
    $result = Invoke-TestTask -CopyFolders @('202612_a')
    Assert ($result.Total -eq 2 -and $result.Copied -eq 2 -and $result.Unreadable.Count -eq 1) 'Copy did not include the selected folder unreadable report.'
    Assert ((Get-Content -LiteralPath (Join-Path $script:Destination 'iphone-copy-unreadable.txt') -Raw) -match '202612_a') 'Selected unreadable files were not reported.'
}
Test-Case 'Selected folders keep failures of other folders in the failed-files list' {
    Reset-Fixture
    New-Item -ItemType Directory -Path $script:Destination -Force | Out-Null
    $failPath = Join-Path $script:Destination 'iphone-copy-failed.txt'
    Set-Content -LiteralPath $failPath -Value @('202612_a\ONE.JPG', '202612_b\THREE.JPG') -Encoding UTF8
    $result = Invoke-TestTask -CopyFolders @('202612_b')
    Assert ($result.Copied -eq 1 -and $result.Failed.Count -eq 0) 'Selected folder was not copied.'
    Assert ((@(Get-Content -LiteralPath $failPath -Encoding UTF8) -join '|') -eq '202612_a\ONE.JPG') 'Failures of an unselected folder were lost, or fixed ones were kept.'

    $script:FailTransfers = 1
    Remove-Item -LiteralPath (Join-Path $script:Destination '202612_b\THREE.JPG')
    $result = Invoke-TestTask -CopyFolders @('202612_b') -MaxRetries 1
    Assert ($result.Failed.Count -eq 1) 'The simulated transfer did not fail.'
    Assert ((@(Get-Content -LiteralPath $failPath -Encoding UTF8) -join '|') -eq '202612_a\ONE.JPG|202612_b\THREE.JPG') 'New and earlier failures were not merged.'

    $result = Invoke-TestTask
    Assert ($result.Failed.Count -eq 0 -and -not (Test-Path -LiteralPath $failPath)) 'A complete copy did not clear the failed-files list.'
}
$guiAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $SourceDirectory 'iPhoneCopyGUI.ps1'), [ref]$tokens, [ref]$errors)
Assert ($errors.Count -eq 0) 'GUI syntax error.'
$guiAst.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -in 'Get-VerifyAdvice', 'Get-KeptFolderSelection' } |
    ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
Test-Case 'Check advice mentions problems outside the selected folders' {
    $bad = @('a\1.JPG', 'b\2.JPG')
    Assert ((Get-VerifyAdvice $bad $null) -like 'Press "Start copying"*') 'Advice changed when all folders are selected.'
    Assert ((Get-VerifyAdvice $bad ([string[]]@('a', 'b'))) -like 'Press "Start copying"*') 'Advice changed when every problem is in a selected folder.'
    Assert ((Get-VerifyAdvice $bad ([string[]]@('a'))) -like '1 of them are in folders*') 'Unselected problems were not counted.'
    Assert ((Get-VerifyAdvice $bad ([string[]]@('c'))) -like 'All of them*') 'Advice suggests a copy that cannot help.'
}
Test-Case 'Folder selection survives a rescan and drops folders no longer in the index' {
    Assert ($null -eq (Get-KeptFolderSelection $null @('a', 'b'))) 'All folders must stay all folders.'
    Assert (((Get-KeptFolderSelection @('a', 'x') @('a', 'b')) -join '|') -eq 'a') 'Selection was not kept.'
    Assert ($null -eq (Get-KeptFolderSelection @('a', 'b') @('a', 'b'))) 'A full selection must mean all folders.'
    $none = Get-KeptFolderSelection @('x') @('a', 'b')
    Assert ($null -ne $none -and $none.Count -eq 0) 'A vanished selection must not turn into all folders.'
}
Test-Case 'Empty folder selection is rejected instead of copying the full index' {
    Reset-Fixture
    $rejected = $false
    try { $null = Invoke-TestTask -CopyFolders ([string[]]@()) } catch { $rejected = $true }
    Assert $rejected 'An empty selection was treated as all indexed folders.'
    Assert ($script:Transfers -eq 0) 'An empty selection started copying.'
}
Test-Case 'Unsupported, null, wrong-name and folder lookup results fall back once per source folder' {
    foreach ($lookup in @('Throw', 'Null', 'Wrong', 'Folder')) {
        Reset-Fixture $lookup
        $result = Invoke-TestTask
        Assert ($result.Copied -eq 3) "Fallback failed: $lookup"
        Assert ($script:FolderA.Reads -eq 1 -and $script:FolderB.Reads -eq 1) 'Fallback reread a source folder.'
        Assert ($script:FolderA.Lookups -eq 1 -and $script:FolderB.Lookups -eq 1) 'Repeated unsupported lookup.'
        Assert ($script:Discoveries -eq 1) 'Fallback rediscovered phone at each folder.'
    }
}
Test-Case 'Failed transfer clears both direct and enumerated source references before reconnect' {
    foreach ($lookup in @('Direct', 'Throw')) {
        Reset-Fixture $lookup
        $script:State.Index.Data.Files = @($script:State.Index.Data.Files[0])
        $oldFolder = $script:FolderA
        $script:ExpectedItem = New-TestFile 'ONE.JPG'
        $fresh = New-TestFolder @($script:ExpectedItem) $lookup
        $script:ReplacementRoot = New-TestFolder @([pscustomobject]@{ Name = '202612_a'; IsFolder = $true; GetFolder = $fresh })
        $script:FailTransfers = 1
        $result = Invoke-TestTask
        Assert ($result.Copied -eq 1 -and $script:Retries -eq 1 -and $script:Discoveries -eq 2) 'Retry did not reconnect.'
        Assert ($fresh.Lookups -eq 1) 'New connection was not used.'
    }
}
Test-Case 'Missing files and folder/discovery exceptions retry with fresh source references' {
    foreach ($failure in @('Missing', 'Enumeration', 'Discovery')) {
        Reset-Fixture
        $script:State.Index.Data.Files = @($script:State.Index.Data.Files[0])
        $good = $script:Root
        if ($failure -eq 'Missing') { $script:Root = New-TestFolder @() }
        if ($failure -eq 'Enumeration') { $script:Root = New-TestFolder @(); $script:Root.FailReads = $true }
        if ($failure -eq 'Discovery') { $script:DiscoveryError = $true }
        $script:ReplacementRoot = $good
        $result = Invoke-TestTask
        Assert ($result.Copied -eq 1 -and $script:Retries -eq 1 -and $script:Discoveries -eq 2) "Recovery failed: $failure"
    }
}
Test-Case 'Exhausted retries do not leave stale references for the next file' {
    Reset-Fixture
    $script:FailTransfers = 1
    $result = Invoke-TestTask -MaxRetries 1
    Assert ($result.Failed.Count -eq 1 -and $result.Copied -eq 2 -and $script:Discoveries -eq 2) 'Next file reused failed connection.'
}
Test-Case 'Stop during lookup or retry does not start another transfer' {
    Reset-Fixture; $script:Root.CancelRead = $true
    Assert ((Invoke-TestTask).Stopped -and $script:Transfers -eq 0) 'Stop during lookup was ignored.'
    Reset-Fixture; $script:FailTransfers = 1; $script:CancelRetry = $true
    Assert ((Invoke-TestTask).Stopped -and $script:Transfers -eq 1) 'Retry ignored Stop.'
}
Test-Case 'Stop retains the loaded JSON in memory while a new run refreshes live objects' {
    Reset-Fixture
    $saved = $script:State.Index
    $script:StopAfterTransfer = $true
    Assert ((Invoke-TestTask).Stopped) 'Expected Stop.'
    # Prove the next run uses the in-memory plan, without reopening the JSON file.
    Remove-Item -LiteralPath $saved.Path
    $script:StopRequested = $false; $script:StopAfterTransfer = $false
    $result = Invoke-TestTask
    Assert ($result.Copied -eq 2 -and $result.Skipped -eq 1 -and $script:Discoveries -eq 2) 'Restart did not reuse plan/refresh connection.'
    Assert ([object]::ReferenceEquals($saved, $script:State.Index)) 'Active index was replaced.'
}

# Exercise the real completion loop with a fake local CopyHere, never a device API.
function Reset-PollFixture([string]$Mode) {
    $script:PollPath = Join-Path $WorkDirectory ([guid]::NewGuid().ToString('N') + '.bin')
    $script:PollMode = $Mode; $script:PollSleeps = New-Object 'System.Collections.Generic.List[int]'
    $script:StopRequested = $false; $script:HeldFile = $null
    $script:StopCheck = { $script:StopRequested }
    $dest = [pscustomobject]@{}
    $dest | Add-Member ScriptMethod CopyHere {
        param($item, $flags)
        if ($script:PollMode -eq 'Delayed') { return }
        $length = if ($script:PollMode -eq 'Partial') { 2 } else { 4 }
        [IO.File]::WriteAllBytes($script:PollPath, (New-Object byte[] $length))
        if ($script:PollMode -eq 'Locked') { $script:HeldFile = [IO.File]::Open($script:PollPath, 'Open', 'ReadWrite', 'None') }
    }
    $script:Shell = [pscustomobject]@{ Destination = $dest }
    $script:Shell | Add-Member ScriptMethod NameSpace { param($path) $this.Destination }
}
function Start-Sleep([int]$Milliseconds) {
    $script:PollSleeps.Add($Milliseconds)
    if ($script:PollMode -eq 'Delayed') { [IO.File]::WriteAllBytes($script:PollPath, (New-Object byte[] 4)) }
    if ($script:PollMode -eq 'Locked' -and $script:HeldFile) { $script:HeldFile.Dispose(); $script:HeldFile = $null }
    if ($script:PollMode -eq 'Stop') { $script:StopRequested = $true }
    Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $Milliseconds
}
Test-Case 'Completed small files need no mandatory sleep; delayed files use short polling' {
    Reset-PollFixture 'Complete'
    $result = & $script:RealCopy $null $WorkDirectory $script:PollPath 4 10
    Assert ($result -eq 'Ok' -and $script:PollSleeps.Count -eq 0) 'Complete small file still had a mandatory wait.'
    Reset-PollFixture 'Delayed'
    $result = & $script:RealCopy $null $WorkDirectory $script:PollPath 4 10
    Assert ($result -eq 'Ok' -and $script:PollSleeps.Count -eq 1 -and $script:PollSleeps[0] -eq 25) 'Delayed small file did not use short polling.'
}
Test-Case 'Exact size, unlocked destination, stalled transfers and Stop remain required' {
    Reset-PollFixture 'Locked'
    try {
        $result = & $script:RealCopy $null $WorkDirectory $script:PollPath 4 10
        Assert ($result -eq 'Ok' -and $script:PollSleeps.Count -ge 1) 'A locked target was accepted.'
    } finally { if ($script:HeldFile) { $script:HeldFile.Dispose() } }
    Reset-PollFixture 'Partial'
    Assert ((& $script:RealCopy $null $WorkDirectory $script:PollPath 4 1) -eq 'Failed') 'Partial file was accepted.'
    Reset-PollFixture 'Stop'
    Assert ((& $script:RealCopy $null $WorkDirectory $script:PollPath 8 10) -eq 'Stopped') 'Completion loop ignored Stop.'
}
Test-Case 'Unknown-size files still wait three real seconds despite faster polling' {
    Reset-PollFixture 'Complete'
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $result = & $script:RealCopy $null $WorkDirectory $script:PollPath 0 10
    Assert ($result -eq 'Ok' -and $watch.Elapsed.TotalSeconds -ge 3) 'Unknown-size file was accepted prematurely.'
    Assert ($script:PollSleeps.Contains(25) -and $script:PollSleeps.Contains(100)) 'Adaptive intervals were not exercised.'
}
Remove-Item Function:\Start-Sleep

if ($LegacySourceDirectory) {
    Test-Case 'JSON generated by the original NEW exporter loads and copies directly in NEW2' {
        Reset-Fixture
        $old = & {
            . (Join-Path $LegacySourceDirectory 'iPhoneCopy.Index.ps1')
            function Get-IPhoneFileList {
                $list = New-Object 'System.Collections.Generic.List[object]'
                foreach ($file in $script:State.Index.Data.Files) { $list.Add($file) }
                , $list
            }
            New-PersistentIndex $WorkDirectory
        }
        Assert ($null -eq $old.Data.ScanStartedAt) 'Fixture is not an original NEW index.'
        $script:State.Index = Import-PersistentIndex $old.Path
        Assert ((Invoke-TestTask).Copied -eq 3) 'Original exporter JSON did not copy.'
        $script:ForbidDiscovery = $true
        Assert ((Invoke-TestTask Verify).Matching -eq 3) 'Original exporter JSON did not verify.'
    }
}
if ($LegacyIndexPath) {
    Test-Case 'Existing user JSON loads without conversion and preserves all names and 64-bit sizes' {
        Reset-Fixture; $script:ForbidDiscovery = $true
        $originalHash = (Get-FileHash -LiteralPath $LegacyIndexPath).Hash
        $localCopy = Join-Path $WorkDirectory 'existing-NEW-index.json'
        Copy-Item -LiteralPath $LegacyIndexPath -Destination $localCopy
        $loaded = Import-PersistentIndex $localCopy
        $raw = Get-Content -LiteralPath $LegacyIndexPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Assert ($loaded.Data.FileCount -eq $raw.FileCount -and $loaded.Data.TotalBytes -eq $raw.TotalBytes) 'Totals changed.'
        for ($i = 0; $i -lt $raw.Files.Count; $i++) {
            $a = $raw.Files[$i]; $b = $loaded.Data.Files[$i]
            Assert ($a.Folder -ceq $b.Folder -and $a.Name -ceq $b.Name -and $a.Size -eq $b.Size) 'File metadata changed.'
        }
        Assert ((Get-FileHash -LiteralPath $LegacyIndexPath).Hash -eq $originalHash) 'Original JSON changed.'
        Assert ((Get-FileHash -LiteralPath $localCopy).Hash -eq $originalHash) 'Copied JSON changed.'
        Write-Host ("Compatible user index: {0} files, {1} bytes" -f $loaded.Data.FileCount, $loaded.Data.TotalBytes)
    }
}
$results | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $WorkDirectory 'results.json') -Encoding UTF8
# The default work folder is removed after a successful run; failures stop earlier and keep it
# for inspection. A folder passed with -WorkDirectory, or -KeepWorkDirectory, is always kept.
if ($autoWorkDirectory -and -not $KeepWorkDirectory) {
    Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    $WorkDirectory = '(removed)'
}
Write-Host ("{0} copy performance/compatibility tests passed under PowerShell {1}." -f $results.Count, $PSVersionTable.PSVersion)
