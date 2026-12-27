# DCIM Rescue - window version. Start it with "DCIM Rescue.bat" (it needs -STA).
# The copy runs in a background runspace so the window stays responsive; the two sides talk
# through the synchronized $sync hashtable (log queue, progress, stop flag, result).

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$corePath = Join-Path $PSScriptRoot 'iPhoneCopy.Core.ps1'
. $corePath   # on the UI thread only used for the quick "is the phone connected?" check
$indexPath = Join-Path $PSScriptRoot 'iPhoneCopy.Index.ps1'
. $indexPath
# Indexes hold every photo file name, so keep them with the settings in the user profile,
# not in the program folder (which may be read-only or shared).
$indexDirectory = Join-Path $env:APPDATA 'DCIMRescue\indexes'
try { New-Item -ItemType Directory -Path $indexDirectory -Force -ErrorAction Stop | Out-Null } catch {}

# ---------------------------------------------------------------- settings

$settingsFile = Join-Path $env:APPDATA 'DCIMRescue\settings.json'
$settings = $null
try { $settings = Get-Content -LiteralPath $settingsFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}

function Save-Settings {
    try {
        New-Item -ItemType Directory -Path (Split-Path $settingsFile) -Force | Out-Null
        [pscustomobject]@{ Destination = $txtDest.Text; Retries = [int]$numRetries.Value; OpenWhenDone = $chkOpen.Checked } |
            ConvertTo-Json | Set-Content -LiteralPath $settingsFile -Encoding UTF8
    } catch {}
}

# ---------------------------------------------------------------- state shared with the worker

$sync = [hashtable]::Synchronized(@{
    Queue    = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    Progress = $null
    Running  = $false
    Stop     = $false
    Result   = $null
    Mode     = $null
    Index    = $null   # retained across workers; only Generate, Load and Clear replace it
})
$script:worker = $null
$script:deviceStatus = $null
$script:displayedIndex = $null

# ---------------------------------------------------------------- window

$C = @{
    Accent = [Drawing.Color]::FromArgb(0, 113, 227)
    Text   = [Drawing.Color]::FromArgb(29, 29, 31)
    Muted  = [Drawing.Color]::FromArgb(110, 110, 115)
    Green  = [Drawing.Color]::FromArgb(40, 160, 70)
    Orange = [Drawing.Color]::FromArgb(230, 140, 0)
    Red    = [Drawing.Color]::FromArgb(215, 45, 45)
    LogBg  = [Drawing.Color]::FromArgb(248, 248, 250)
}
$logColors = @{ Info = $C.Muted; Ok = $C.Green; Warn = $C.Orange; Error = $C.Red; Title = $C.Accent }

$form = New-Object Windows.Forms.Form
$form.Text = 'DCIM Rescue'
$form.ClientSize = New-Object Drawing.Size(760, 700)
$form.MinimumSize = New-Object Drawing.Size(720, 660)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object Drawing.Font('Segoe UI', 9.5)
$form.BackColor = [Drawing.Color]::White
$form.ForeColor = $C.Text
try { $form.Icon = [Drawing.Icon]::ExtractAssociatedIcon((Get-Process -Id $PID).Path) } catch {}

function Add-Control($Control, $X, $Y, $W, $H, $Parent = $form, $Anchor = 'Top, Left') {
    $Control.Location = New-Object Drawing.Point($X, $Y)
    $Control.Size = New-Object Drawing.Size($W, $H)
    $Control.Anchor = $Anchor
    $Parent.Controls.Add($Control)
    $Control
}

$lblTitle = Add-Control (New-Object Windows.Forms.Label) 20 14 600 34
$lblTitle.Text = 'DCIM Rescue'
$lblTitle.Font = New-Object Drawing.Font('Segoe UI Semibold', 17)

$lblSub = Add-Control (New-Object Windows.Forms.Label) 22 50 700 20
$lblSub.Text = 'Copies all photos, videos and screenshots from your iPhone over USB - with checking, retries and resume.'
$lblSub.ForeColor = $C.Muted

# 1. phone
$grpPhone = Add-Control (New-Object Windows.Forms.GroupBox) 20 80 720 64 $form 'Top, Left, Right'
$grpPhone.Text = '1. Phone'
$lblDot = Add-Control (New-Object Windows.Forms.Label) 14 24 26 28 $grpPhone
$lblDot.Text = [string][char]0x25CF
$lblDot.Font = New-Object Drawing.Font('Segoe UI', 15)
$lblDevice = Add-Control (New-Object Windows.Forms.Label) 42 30 540 22 $grpPhone 'Top, Left, Right'
$btnRefresh = Add-Control (New-Object Windows.Forms.Button) 596 24 110 30 $grpPhone 'Top, Right'
$btnRefresh.Text = 'Refresh'

# 2. destination
$grpDest = Add-Control (New-Object Windows.Forms.GroupBox) 20 152 720 64 $form 'Top, Left, Right'
$grpDest.Text = '2. Save to folder'
$txtDest = Add-Control (New-Object Windows.Forms.TextBox) 16 27 566 26 $grpDest 'Top, Left, Right'
$btnBrowse = Add-Control (New-Object Windows.Forms.Button) 596 24 110 30 $grpDest 'Top, Right'
$btnBrowse.Text = 'Browse...'

# options
$lblRetries = Add-Control (New-Object Windows.Forms.Label) 22 229 110 22
$lblRetries.Text = 'Retries per file:'
$numRetries = Add-Control (New-Object Windows.Forms.NumericUpDown) 134 226 52 26
$numRetries.Minimum = 1; $numRetries.Maximum = 20; $numRetries.Value = 5
$chkOpen = Add-Control (New-Object Windows.Forms.CheckBox) 214 227 260 24
$chkOpen.Text = 'Open the folder when finished'
$chkOpen.Checked = $true

# 3. persistent index
$grpIndex = Add-Control (New-Object Windows.Forms.GroupBox) 20 262 720 120 $form 'Top, Left, Right'
$grpIndex.Text = '3. Persistent Index'
$btnGenerateIndex = Add-Control (New-Object Windows.Forms.Button) 16 22 150 28 $grpIndex
$btnGenerateIndex.Text = 'Generate Index'
$btnLoadIndex = Add-Control (New-Object Windows.Forms.Button) 176 22 130 28 $grpIndex
$btnLoadIndex.Text = 'Load Index'
$btnClearIndex = Add-Control (New-Object Windows.Forms.Button) 316 22 130 28 $grpIndex
$btnClearIndex.Text = 'Clear Index'
$btnClearIndex.Enabled = $false
$lblScanCheckpoint = Add-Control (New-Object Windows.Forms.Label) 460 18 244 34 $grpIndex 'Top, Left, Right'
$lblScanCheckpoint.ForeColor = $C.Muted
$lblIndexFile = Add-Control (New-Object Windows.Forms.Label) 16 56 688 20 $grpIndex 'Top, Left, Right'
$lblIndexFile.Text = 'No index loaded. Copy and check scan the phone fresh every time.'
$lblIndexFile.AutoEllipsis = $true
$lblIndexInfo = Add-Control (New-Object Windows.Forms.Label) 16 76 688 20 $grpIndex 'Top, Left, Right'
$lblIndexInfo.AutoEllipsis = $true
$lblIndexWarning = Add-Control (New-Object Windows.Forms.Label) 16 96 688 20 $grpIndex 'Top, Left, Right'
$lblIndexWarning.ForeColor = $C.Orange
$lblIndexWarning.AutoEllipsis = $true
# Shown only for a partial index, next to its warning.
$btnRescanUnreadable = Add-Control (New-Object Windows.Forms.Button) 556 90 148 26 $grpIndex 'Top, Right'
$btnRescanUnreadable.Text = 'Rescan unreadable'
$btnRescanUnreadable.Visible = $false

# 4. actions
$btnCopy = Add-Control (New-Object Windows.Forms.Button) 20 392 180 42
$btnCopy.Text = 'Start copying'
$btnCopy.Font = New-Object Drawing.Font('Segoe UI Semibold', 10.5)
$btnCopy.BackColor = $C.Accent
$btnCopy.ForeColor = [Drawing.Color]::White
$btnCopy.FlatStyle = 'Flat'
$btnCopy.FlatAppearance.BorderSize = 0
$btnVerify = Add-Control (New-Object Windows.Forms.Button) 210 392 150 42
$btnVerify.Text = 'Check the copy'
$btnStop = Add-Control (New-Object Windows.Forms.Button) 370 392 100 42
$btnStop.Text = 'Stop'
$btnStop.Enabled = $false
$btnFolders = Add-Control (New-Object Windows.Forms.Button) 480 392 110 42
$btnFolders.Text = 'Folders...'
$btnFolders.Enabled = $false
$btnOpen = Add-Control (New-Object Windows.Forms.Button) 600 392 140 42 $form 'Top, Right'
$btnOpen.Text = 'Open folder'

$progressBar = Add-Control (New-Object Windows.Forms.ProgressBar) 20 448 720 20 $form 'Top, Left, Right'
$progressBar.Maximum = 1000
$progressBar.MarqueeAnimationSpeed = 30
$lblStatus = Add-Control (New-Object Windows.Forms.Label) 20 474 720 22 $form 'Top, Left, Right'
$lblStatus.Text = 'Ready. Unlock your iPhone, then press "Start copying".'

$rtbLog = Add-Control (New-Object Windows.Forms.RichTextBox) 20 502 720 182 $form 'Top, Bottom, Left, Right'
$rtbLog.ReadOnly = $true
$rtbLog.BackColor = $C.LogBg
$rtbLog.BorderStyle = 'FixedSingle'
$rtbLog.Font = New-Object Drawing.Font('Consolas', 9)
$rtbLog.HideSelection = $false

$toolTip = New-Object Windows.Forms.ToolTip
$toolTip.SetToolTip($btnCopy, 'Copies everything that is not in the folder yet. Safe to run again - finished files are skipped.')
$toolTip.SetToolTip($btnVerify, 'Compares the current index with the folder (name and size). Scans first if no index is loaded. Copies nothing.')
$toolTip.SetToolTip($btnGenerateIndex, 'Scans or resumes saved progress. Each complete folder is saved on the PC. A full JSON index is published only after the scan finishes.')
$toolTip.SetToolTip($btnLoadIndex, 'Choose a saved JSON index. You are responsible for selecting the correct phone/library.')
$toolTip.SetToolTip($btnClearIndex, 'Clears the active index only. Saved JSON files are kept.')
$toolTip.SetToolTip($btnFolders, 'Choose which indexed folders Start copying will copy. Check the copy still checks the entire index.')
$toolTip.SetToolTip($btnRescanUnreadable, 'Reads again only the phone folders with unreadable file names and saves a new index. Other folders are not rescanned; the old index file is kept.')
$toolTip.SetToolTip($numRetries, 'How many times to retry a file that fails (e.g. the phone locked or the cable wiggled).')

$txtDest.Text = if ($settings -and $settings.Destination) { $settings.Destination } else { Join-Path ([Environment]::GetFolderPath('MyPictures')) 'iPhone' }
if ($settings -and $settings.Retries) { $numRetries.Value = [math]::Min(20, [math]::Max(1, [int]$settings.Retries)) }
if ($settings -and $null -ne $settings.OpenWhenDone) { $chkOpen.Checked = [bool]$settings.OpenWhenDone }

# ---------------------------------------------------------------- UI helpers

function Add-LogLine([string]$Line, [string]$Level) {
    $rtbLog.SelectionStart = $rtbLog.TextLength
    $rtbLog.SelectionLength = 0
    $rtbLog.SelectionColor = if ($logColors[$Level]) { $logColors[$Level] } else { $C.Muted }
    $rtbLog.AppendText($Line + "`r`n")
}

function Get-IndexFolders($Index) {
    @($Index.Data.Files | ForEach-Object { [string]$_.Folder } | Sort-Object -Unique)
}

function Get-KeptFolderSelection([string[]]$Selected, [string[]]$Folders) {
    # Carries a selection over to a rescanned index. $null means all folders.
    if ($null -eq $Selected) { return $null }
    $kept = [string[]]@($Selected | Where-Object { $Folders -contains $_ })
    if ($kept.Count -eq $Folders.Count) { return $null }
    , $kept
}

function Get-VerifyAdvice([string[]]$BadFiles, $Selected) {
    # "Start copying" fixes only the selected folders, so say when some problems are outside them.
    $outside = 0
    if ($null -ne $Selected) { $outside = @($BadFiles | Where-Object { $Selected -notcontains ($_ -split '\\', 2)[0] }).Count }
    if ($outside -eq 0) { return 'Press "Start copying" - it will copy only those.' }
    if ($outside -eq $BadFiles.Count) { return 'All of them are in folders you have not selected. To copy them, select their folders with "Folders..." first.' }
    "$outside of them are in folders you have not selected. ""Start copying"" will copy only the rest; to copy all of them, select their folders with ""Folders..."" first."
}

function Show-FolderSelectionDialog {
    if ($null -eq $sync.Index) { return }
    $folders = @(Get-IndexFolders $sync.Index)
    if ($folders.Count -eq 0) { return }

    $dialog = New-Object Windows.Forms.Form
    $dialog.Text = 'Choose folders to copy'
    $dialog.ClientSize = New-Object Drawing.Size(440, 390)
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.StartPosition = 'CenterParent'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.ShowInTaskbar = $false

    $lblPrompt = Add-Control (New-Object Windows.Forms.Label) 16 12 408 22 $dialog
    $lblPrompt.Text = 'Select the indexed folders to include in the next copy.'
    $folderList = Add-Control (New-Object Windows.Forms.CheckedListBox) 16 40 408 292 $dialog
    $folderList.CheckOnClick = $true
    for ($i = 0; $i -lt $folders.Count; $i++) {
        [void]$folderList.Items.Add($folders[$i])
        $checked = $null -eq $script:selectedFolders -or ($script:selectedFolders -contains $folders[$i])
        $folderList.SetItemChecked($i, $checked)
    }

    $btnSelectAll = Add-Control (New-Object Windows.Forms.Button) 16 348 92 28 $dialog
    $btnSelectAll.Text = 'Select all'
    $btnSelectAll.Add_Click({
        for ($i = 0; $i -lt $folderList.Items.Count; $i++) { $folderList.SetItemChecked($i, $true) }
    })
    $btnSelectNone = Add-Control (New-Object Windows.Forms.Button) 116 348 98 28 $dialog
    $btnSelectNone.Text = 'Select none'
    $btnSelectNone.Add_Click({
        for ($i = 0; $i -lt $folderList.Items.Count; $i++) { $folderList.SetItemChecked($i, $false) }
    })
    $btnCancelFolders = Add-Control (New-Object Windows.Forms.Button) 238 348 86 28 $dialog
    $btnCancelFolders.Text = 'Cancel'
    $btnCancelFolders.DialogResult = [Windows.Forms.DialogResult]::Cancel
    $btnApplyFolders = Add-Control (New-Object Windows.Forms.Button) 334 348 90 28 $dialog
    $btnApplyFolders.Text = 'Apply'
    $btnApplyFolders.DialogResult = [Windows.Forms.DialogResult]::OK
    $dialog.AcceptButton = $btnApplyFolders
    $dialog.CancelButton = $btnCancelFolders

    try {
        if ($dialog.ShowDialog($form) -eq [Windows.Forms.DialogResult]::OK) {
            $selected = New-Object 'System.Collections.Generic.List[string]'
            for ($i = 0; $i -lt $folderList.Items.Count; $i++) {
                if ($folderList.GetItemChecked($i)) { $selected.Add([string]$folderList.Items[$i]) }
            }
            if ($selected.Count -eq $folders.Count) { $script:selectedFolders = $null }
            else { $script:selectedFolders = [string[]]$selected.ToArray() }
            Update-IndexStatus
        }
    } finally { $dialog.Dispose() }
}

function Update-DeviceStatus {
    $state = Get-IPhoneState
    switch ($state.Status) {
        'Ready'  { $lblDot.ForeColor = $C.Green;  $lblDevice.Text = "$($state.Name) is connected and unlocked - ready to copy." }
        'Locked' { $lblDot.ForeColor = $C.Orange; $lblDevice.Text = "$($state.Name) found, but photos are hidden. Unlock the phone and tap 'Trust'." }
        default  { $lblDot.ForeColor = $C.Red;    $lblDevice.Text = "No iPhone found. Connect the cable (and install 'Apple Devices' from Microsoft Store)." }
    }
    $script:deviceStatus = $state.Status
}

function Set-Busy([bool]$Busy) {
    foreach ($ctl in @($btnCopy, $btnVerify, $btnBrowse, $btnRefresh, $txtDest, $numRetries, $btnGenerateIndex, $btnLoadIndex, $btnFolders)) { $ctl.Enabled = -not $Busy }
    $btnClearIndex.Enabled = -not $Busy -and $null -ne $sync.Index
    $btnRescanUnreadable.Enabled = -not $Busy
    $btnFolders.Enabled = -not $Busy -and $null -ne $sync.Index
    $btnStop.Enabled = $Busy
    $btnCopy.BackColor = if ($Busy) { [Drawing.Color]::FromArgb(160, 190, 230) } else { $C.Accent }
}

function Update-IndexStatus([switch]$KeepSelection) {
    $current = $sync.Index
    if (-not [object]::ReferenceEquals($script:displayedIndex, $current)) {
        # A rescan replaces the index of the same phone, so the folder selection still applies.
        $script:selectedFolders = if ($KeepSelection -and $null -ne $current) { Get-KeptFolderSelection $script:selectedFolders (Get-IndexFolders $current) } else { $null }
    }
    $script:displayedIndex = $current
    if ($null -eq $current) {
        $lblIndexFile.Text = 'No index loaded. Copy and check scan the phone fresh every time.'
        $lblIndexInfo.Text = ''; $lblIndexWarning.Text = ''
        $btnRescanUnreadable.Visible = $false
        $btnFolders.Enabled = $false
        $toolTip.SetToolTip($lblIndexFile, '')
        $toolTip.SetToolTip($lblIndexInfo, '')
    } else {
        $folders = @(Get-IndexFolders $current)
        $lblIndexFile.Text = 'Index: ' + [IO.Path]::GetFileName($current.Path)
        $toolTip.SetToolTip($lblIndexFile, $current.Path)
        $created = [DateTimeOffset]::Parse($current.Data.GeneratedAt).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss zzz')
        $lblIndexInfo.Text = 'Generated: {0}   |   Files: {1:N0}   |   Size: {2}' -f $created, $current.Data.FileCount, (Format-Size $current.Data.TotalBytes)
        $selectedCount = if ($null -eq $script:selectedFolders) { $folders.Count } else { @($script:selectedFolders | Where-Object { $folders -contains $_ }).Count }
        $lblIndexInfo.Text += "   |   Copy folders: $selectedCount/$($folders.Count)"
        $toolTip.SetToolTip($lblIndexInfo, "$($lblIndexInfo.Text) ($($current.Data.TotalBytes) bytes)")
        if ($current.Data.ScanStartedAt) {
            $toolTip.SetToolTip($lblIndexInfo, "$($lblIndexInfo.Text) ($($current.Data.TotalBytes) bytes); scan started: $($current.Data.ScanStartedAt)")
        }
        $unreadableCount = @(Get-UnreadableList $current.Data.Unreadable).Count
        if ($unreadableCount -gt 0) {
            $lblIndexInfo.Text += "   |   PARTIAL: $unreadableCount unreadable"
            $lblIndexWarning.Text = "PARTIAL index: $unreadableCount files have unreadable names and will not be copied. Copy them with File Explorer."
            $toolTip.SetToolTip($lblIndexWarning, ((@(Get-UnreadableList $current.Data.Unreadable) | Select-Object -First 20 | ForEach-Object { Format-UnreadableEntry $_ }) -join "`n"))
            $btnRescanUnreadable.Visible = $true
            $lblIndexWarning.Width = $btnRescanUnreadable.Left - $lblIndexWarning.Left - 8
        } else {
            $btnRescanUnreadable.Visible = $false
            $lblIndexWarning.Width = $lblIndexInfo.Width
            $lblIndexWarning.Text = 'Saved snapshot: photos taken later are not included. Clear the index or generate a new one to refresh.'
            $toolTip.SetToolTip($lblIndexWarning, '')
        }
        $btnFolders.Enabled = -not $sync.Running
    }
    $btnClearIndex.Enabled = -not $sync.Running -and $null -ne $current
}

function Update-ScanCheckpointStatus {
    $path = Get-ScanCheckpointPath $indexDirectory
    $lblScanCheckpoint.Text = if (Test-Path -LiteralPath $path) { "Saved scan found.`nGenerate Index to resume." } else { "Scan progress is saved`nafter each complete folder." }
    $toolTip.SetToolTip($lblScanCheckpoint, "$path`nProgress is separate from the active index. Resume with the same iPhone.")
}

function Get-ScanStartChoice {
    if (-not (Test-Path -LiteralPath (Get-ScanCheckpointPath $indexDirectory))) { return 'Fresh' }
    try { $checkpoint = Import-ScanCheckpoint $indexDirectory }
    catch {
        $answer = [Windows.Forms.MessageBox]::Show("Can't read saved scan progress:`n$($_.Exception.Message)`n`nStart a new scan and replace this progress file? Existing complete indexes will be kept.", 'DCIM Rescue', 'YesNo', 'Warning')
        if ($answer -eq 'Yes') { return 'Fresh' }
        return 'Cancel'
    }
    $rescan = @(@($checkpoint.RescanFolders) | Where-Object { $_ })
    $rescanText = if ($rescan.Count) { "`nFolders with unreadable file names, read again on resume: $($rescan -join ', ')" } else { '' }
    $message = "Saved scan: $($checkpoint.DeviceName)`nStarted: $($checkpoint.StartedAt)`nCompleted folders: $($checkpoint.CompletedFolders.Count) / $($checkpoint.Folders.Count) ($($checkpoint.FileCount) files)$rescanText`n`nYes: resume, skipping completed folders.`nNo: start fresh and replace saved scan progress.`nCancel: do nothing.`n`nResume only with the same iPhone. Added or changed photos in completed folders are not refreshed."
    $answer = [Windows.Forms.MessageBox]::Show($message, 'Resume index scan?', 'YesNoCancel', 'Question')
    if ($answer -eq 'Yes') { return 'Resume' }
    if ($answer -eq 'No') { return 'Fresh' }
    'Cancel'
}

function Get-CopyEtaText($Progress, [hashtable]$Estimate, [double]$NowSeconds) {
    # Refresh at most every 10 s, and do not repeatedly smooth the same stale progress event.
    if ($null -ne $Progress.Eta -and -not [object]::ReferenceEquals($Estimate.LastProgress, $Progress)) {
        $seconds = [math]::Max(0, $Progress.Eta.TotalSeconds)
        if ($seconds -eq 0 -or $null -eq $Estimate.Seconds) {
            $Estimate.Seconds = $seconds
            $Estimate.UpdatedAt = $NowSeconds
        } elseif ($NowSeconds - $Estimate.UpdatedAt -ge 10) {
            # A light moving average with a 10% step limit keeps outliers from jolting the display.
            $limit = [math]::Max(30, $Estimate.Seconds * 0.1)
            $change = 0.2 * ($seconds - $Estimate.Seconds)
            $Estimate.Seconds += [math]::Max(-$limit, [math]::Min($limit, $change))
            $Estimate.UpdatedAt = $NowSeconds
        }
    }
    $Estimate.LastProgress = $Progress
    if ($null -eq $Estimate.Seconds) { return 'estimating time...' }
    if ($Estimate.Seconds -le 0) { return 'finishing...' }
    $minutes = [math]::Ceiling($Estimate.Seconds / 60)
    if ($minutes -lt 60) { return ('about {0:0} min left' -f $minutes) }
    'about {0:0} h {1:0} min left' -f [math]::Floor($minutes / 60), ($minutes % 60)
}

function Start-Worker([string]$Mode) {
    if ($script:worker) { return }
    if ($Mode -eq 'Copy' -and $sync.Index -and $null -ne $script:selectedFolders -and $script:selectedFolders.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('Select at least one indexed folder to copy.', 'DCIM Rescue', 'OK', 'Information') | Out-Null
        return
    }
    $freshScan = $false
    if ($Mode -ne 'Rescan' -and ($Mode -eq 'Generate' -or $null -eq $sync.Index)) {
        $choice = Get-ScanStartChoice
        if ($choice -eq 'Cancel') { return }
        $freshScan = $choice -eq 'Fresh'
    }
    $dest = $txtDest.Text.Trim()
    if ($Mode -ne 'Generate' -and $Mode -ne 'Rescan') {
        if (-not $dest) { [Windows.Forms.MessageBox]::Show('Choose a folder to save the photos to.', 'DCIM Rescue') | Out-Null; return }
        try { New-Item -ItemType Directory -Path $dest -Force -ErrorAction Stop | Out-Null }
        catch { [Windows.Forms.MessageBox]::Show("Can't use this folder:`n$($_.Exception.Message)", 'DCIM Rescue', 'OK', 'Error') | Out-Null; return }
    }
    Save-Settings
    $copyFolders = $null
    if ($Mode -eq 'Copy' -and $sync.Index -and $null -ne $script:selectedFolders) {
        $copyFolders = [string[]]@($script:selectedFolders)
    }

    $sync.Stop = $false; $sync.Running = $true; $sync.Result = $null; $sync.Progress = $null; $sync.Mode = $Mode
    $script:etaEstimate = @{ Seconds = $null; UpdatedAt = 0.0; LastProgress = $null }
    $script:etaClock = [Diagnostics.Stopwatch]::StartNew()
    $rtbLog.Clear()
    Set-Busy $true
    $progressBar.Style = 'Marquee'
    $lblStatus.Text = if ($Mode -eq 'Rescan') { 'Rescanning folders with unreadable file names...' } elseif ($Mode -ne 'Generate' -and $sync.Index) { 'Using the loaded index...' } else { 'Connecting to the iPhone...' }

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'   # Shell.Application COM needs STA
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        param($CorePath, $IndexPath, $IndexDirectory, $Mode, $Destination, $Retries, $FreshScan, $CopyFolders)
        try {
            . $CorePath
            . $IndexPath
            $log = { param($line, $level) $sync.Queue.Enqueue(@($line, $level)) }
            $progress = { param($p) $sync.Progress = $p }
            $stop = { $sync.Stop }
            $taskArgs = @{
                Mode = $Mode; State = $sync; IndexDirectory = $IndexDirectory; Destination = $Destination
                MaxRetries = $Retries; Log = $log; Progress = $progress; ShouldStop = $stop; FreshScan = $FreshScan
            }
            if ($null -ne $CopyFolders) { $taskArgs.CopyFolders = $CopyFolders }
            $sync.Result = Invoke-IndexedTask @taskArgs
        } catch {
            $sync.Queue.Enqueue(@("Unexpected error: $($_.Exception.Message)", 'Error'))
        } finally {
            $sync.Running = $false
        }
    }).AddArgument($corePath).AddArgument($indexPath).AddArgument($indexDirectory).AddArgument($Mode).AddArgument($dest).AddArgument([int]$numRetries.Value).AddArgument($freshScan).AddArgument($copyFolders)
    $script:worker = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke() }
}

function Complete-Worker {
    $entry = $null
    while ($sync.Queue.TryDequeue([ref]$entry)) { Add-LogLine $entry[0] $entry[1] }
    try { $script:worker.PS.EndInvoke($script:worker.Handle) | Out-Null } catch {}
    $script:worker.PS.Dispose(); $script:worker.RS.Dispose()
    $script:worker = $null
    Set-Busy $false
    Update-IndexStatus -KeepSelection:($sync.Mode -eq 'Rescan')
    Update-ScanCheckpointStatus
    $progressBar.Style = 'Continuous'

    $r = @($sync.Result)[-1]
    $dest = $txtDest.Text.Trim()
    if (-not $r) { $lblStatus.Text = 'Stopped because of an error - see the log below.'; return }
    if ($r.Stopped -and $sync.Mode -eq 'Rescan') { $lblStatus.Text = 'Rescan stopped. The loaded index is unchanged.'; return }
    if ($r.Stopped) { $lblStatus.Text = 'Stopped. Completed scan folders and any loaded index are kept. Generate Index to resume.'; return }

    $unreadable = @(Get-UnreadableList $r.Unreadable)
    $unreadableText = ''
    if ($unreadable.Count -gt 0) {
        $shown = (@($unreadable | Select-Object -First 10 | ForEach-Object { Format-UnreadableEntry $_ }) -join "`n")
        $more = if ($unreadable.Count -gt 10) { "`n(and $($unreadable.Count - 10) more, see the log)" } else { '' }
        $unreadableText = "$($unreadable.Count) files on the phone have names that could not be read, so they are not in the list and were not copied:`n$shown$more`n`nPress ""Rescan unreadable"" to read only those folders again, or copy them with File Explorer."
    }

    if ($sync.Mode -eq 'Rescan') {
        $progressBar.Value = 1000
        if ($unreadable.Count -gt 0) {
            $lblStatus.Text = "Rescan saved a new index: $($r.Total) files, still $($unreadable.Count) unreadable. No files copied."
            [Windows.Forms.MessageBox]::Show("A new index was saved and loaded, but it is still PARTIAL.`n`n$unreadableText", 'DCIM Rescue', 'OK', 'Warning') | Out-Null
        } else {
            $lblStatus.Text = "Rescan saved a complete index: $($r.Total) files ($(Format-Size $r.TotalBytes)). No files copied."
            [Windows.Forms.MessageBox]::Show("All names were read. A new complete index was saved and loaded.`n`nPress ""Start copying"" to copy the missing files.", 'DCIM Rescue', 'OK', 'Information') | Out-Null
        }
        return
    }

    if ($sync.Mode -eq 'Generate') {
        $progressBar.Value = 1000
        $lblStatus.Text = "Index saved and loaded: $($r.Total) files ($(Format-Size $r.TotalBytes)). No files copied."
        if ($unreadable.Count -gt 0) {
            $lblStatus.Text = "PARTIAL index saved and loaded: $($r.Total) files, $($unreadable.Count) unreadable (see the log). No files copied."
            [Windows.Forms.MessageBox]::Show("The index was saved, but it is PARTIAL.`n`n$unreadableText", 'DCIM Rescue', 'OK', 'Warning') | Out-Null
        }
        return
    }

    if ($sync.Mode -eq 'Copy') {
        $progressBar.Value = 1000
        if ($r.Failed.Count -eq 0 -and $unreadable.Count -gt 0) {
            $lblStatus.Text = "PARTIAL backup: $($r.Total) listed files are done, but $($unreadable.Count) files with unreadable names were not copied."
            [Windows.Forms.MessageBox]::Show("Every file in the list is in the folder, but the backup is PARTIAL.`n`n$unreadableText`n`nThe list is also saved as iphone-copy-unreadable.txt in the backup folder.", 'DCIM Rescue', 'OK', 'Warning') | Out-Null
        } elseif ($r.Failed.Count -eq 0) {
            $gone = @($r.NotOnPhone).Count
            $goneText = if ($gone) { "`nNo longer on the phone (skipped): $gone" } else { '' }
            $lblStatus.Text = if ($gone) { "Done! $gone indexed files are no longer on the phone - generate a new index to refresh." } else { "Done! All $($r.Total) files are in the folder ($(Format-Size $r.TotalBytes))." }
            $listText = if ($null -eq $script:selectedFolders) { 'Files in the list' } else { 'Files in the selected folders' }
            [Windows.Forms.MessageBox]::Show("Done!`n`n${listText}: $($r.Total) ($(Format-Size $r.TotalBytes))`nCopied now: $($r.Copied)`nAlready there: $($r.Skipped)$goneText`nFailed: 0", 'DCIM Rescue', 'OK', 'Information') | Out-Null
        } else {
            $lblStatus.Text = "$($r.Failed.Count) files failed. Press ""Start copying"" again - only missing files will be copied."
            [Windows.Forms.MessageBox]::Show("$($r.Failed.Count) files could not be copied even after retries.`n`nMake sure the phone stays unlocked and press ""Start copying"" again - only the missing files will be copied.", 'DCIM Rescue', 'OK', 'Warning') | Out-Null
        }
        if ($chkOpen.Checked) { Start-Process explorer.exe $dest }
    } else {
        $bad = $r.Missing.Count + $r.WrongSize.Count
        $progressBar.Value = 1000
        if ($bad -eq 0 -and $unreadable.Count -gt 0) {
            $lblStatus.Text = "All $($r.Total) listed files match, but the backup is PARTIAL: $($unreadable.Count) files with unreadable names are missing."
            [Windows.Forms.MessageBox]::Show("All $($r.Total) files in the list are in the folder with the correct size, but the backup is PARTIAL.`n`n$unreadableText", 'DCIM Rescue', 'OK', 'Warning') | Out-Null
        } elseif ($bad -eq 0) {
            $lblStatus.Text = "Everything matches: all $($r.Total) indexed files are in the folder."
            [Windows.Forms.MessageBox]::Show("Everything in the index matches!`n`nAll $($r.Total) indexed files ($(Format-Size $r.TotalBytes)) are in the folder with the correct size.`n`nPhotos added or changed after index generation are not checked.", 'DCIM Rescue', 'OK', 'Information') | Out-Null
        } else {
            $advice = Get-VerifyAdvice (@($r.Missing) + @($r.WrongSize)) $script:selectedFolders
            $lblStatus.Text = if ($advice -like 'Press*') { "$bad files are missing or incomplete. Press ""Start copying"" to fix them." } else { "$bad files are missing or incomplete, some in folders you have not selected." }
            [Windows.Forms.MessageBox]::Show("$($r.Missing.Count) files are missing and $($r.WrongSize.Count) are incomplete.`n`n$advice", 'DCIM Rescue', 'OK', 'Warning') | Out-Null
        }
    }
}

# ---------------------------------------------------------------- events

$btnRefresh.Add_Click({ Update-DeviceStatus })

$btnBrowse.Add_Click({
    $dlg = New-Object Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Where should the photos and videos be saved?'
    $dlg.ShowNewFolderButton = $true
    if (Test-Path -LiteralPath $txtDest.Text) { $dlg.SelectedPath = $txtDest.Text }
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtDest.Text = $dlg.SelectedPath; Save-Settings }
})

$btnCopy.Add_Click({ Start-Worker 'Copy' })
$btnVerify.Add_Click({ Start-Worker 'Verify' })
$btnFolders.Add_Click({ Show-FolderSelectionDialog })
$btnGenerateIndex.Add_Click({ Start-Worker 'Generate' })
$btnRescanUnreadable.Add_Click({ Start-Worker 'Rescan' })

$btnLoadIndex.Add_Click({
    $dlg = New-Object Windows.Forms.OpenFileDialog
    $dlg.Title = 'Load a DCIM Rescue index'
    $dlg.Filter = 'DCIM Rescue index (*.json)|*.json|All files (*.*)|*.*'
    $dlg.InitialDirectory = $indexDirectory
    $dlg.CheckFileExists = $true
    $dlg.Multiselect = $false
    try {
        if ($dlg.ShowDialog($form) -eq 'OK') {
            $loaded = Import-PersistentIndex $dlg.FileName
            $sync.Index = $loaded
            Update-IndexStatus
            $lblStatus.Text = 'Index loaded. Copy and check will use this saved snapshot.'
            Add-LogLine "Loaded index: $($loaded.Path)" 'Ok'
            Add-LogLine 'Later changes may be missing, especially in folders reused by a resumed scan. Select the correct index for your iPhone.' 'Warn'
        }
    } catch {
        [Windows.Forms.MessageBox]::Show("Can't load this index:`n$($_.Exception.Message)", 'DCIM Rescue', 'OK', 'Error') | Out-Null
    } finally { $dlg.Dispose() }
})

$btnClearIndex.Add_Click({
    Clear-PersistentIndex $sync
    Update-IndexStatus
    $lblStatus.Text = 'Index cleared. Saved indexes and scan progress are kept; the next copy/check can scan or resume.'
})

$btnStop.Add_Click({
    $sync.Stop = $true
    $btnStop.Enabled = $false
    $lblStatus.Text = 'Stopping...'
})

$btnOpen.Add_Click({
    $dest = $txtDest.Text.Trim()
    if (Test-Path -LiteralPath $dest) { Start-Process explorer.exe $dest }
    else { [Windows.Forms.MessageBox]::Show('This folder does not exist yet - it is created when copying starts.', 'DCIM Rescue') | Out-Null }
})

# pumps log lines and progress from the worker into the window
$uiTimer = New-Object Windows.Forms.Timer
$uiTimer.Interval = 250
$uiTimer.Add_Tick({
    if (-not [object]::ReferenceEquals($script:displayedIndex, $sync.Index)) { Update-IndexStatus -KeepSelection:($script:worker -and $sync.Mode -eq 'Rescan') }
    $entry = $null; $n = 0
    while ($n -lt 400 -and $sync.Queue.TryDequeue([ref]$entry)) { Add-LogLine $entry[0] $entry[1]; $n++ }
    if ($n -gt 0) { $rtbLog.ScrollToCaret() }

    $p = $sync.Progress
    if ($p -and $script:worker -and -not $sync.Stop) {
        switch ($p.Phase) {
            'Scan' {
                $progressBar.Style = 'Marquee'
                $lblStatus.Text = "Reading the list of files on the phone... folder $($p.Index) of $($p.Total)"
            }
            'Copy' {
                $progressBar.Style = 'Continuous'
                if ($p.TotalBytes -gt 0) { $progressBar.Value = [int][math]::Min(1000, 1000 * $p.BytesDone / $p.TotalBytes) }
                $eta = Get-CopyEtaText $p $script:etaEstimate $script:etaClock.Elapsed.TotalSeconds
                $lblStatus.Text = "{0} / {1} files   |   {2} of {3}   |   {4:N1} MB/s   |   {5}" -f $p.Index, $p.Total, (Format-Size $p.BytesDone), (Format-Size $p.TotalBytes), ($p.Speed / 1MB), $eta
            }
            'Verify' {
                $progressBar.Style = 'Continuous'
                $progressBar.Value = [int](1000 * $p.Index / [math]::Max(1, $p.Total))
                $lblStatus.Text = "Comparing file $($p.Index) of $($p.Total)..."
            }
        }
    }
    if ($script:worker -and -not $sync.Running) { Complete-Worker }
})

# re-checks the phone every few seconds while idle and not ready yet
$deviceTimer = New-Object Windows.Forms.Timer
$deviceTimer.Interval = 4000
$deviceTimer.Add_Tick({ if (-not $script:worker -and $script:deviceStatus -ne 'Ready') { Update-DeviceStatus } })

$form.Add_Shown({ Update-DeviceStatus; $uiTimer.Start(); $deviceTimer.Start() })

$form.Add_FormClosing({
    param($s, $e)
    if ($script:worker) {
        $answer = [Windows.Forms.MessageBox]::Show("A task is still running. Stop it and close?`n`nCompleted scan folders are saved for resume. The current unfinished folder will be scanned again. Saved indexes and finished copies are kept.", 'DCIM Rescue', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { $e.Cancel = $true; return }
        $sync.Stop = $true
    }
    Save-Settings
})

Update-ScanCheckpointStatus
[void]$form.ShowDialog()
$uiTimer.Stop(); $deviceTimer.Stop()
$form.Dispose()
