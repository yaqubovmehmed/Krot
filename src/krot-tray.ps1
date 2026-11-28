<#
.SYNOPSIS
    Krot tray - a background icon with no window.
    Double-click starts a hidden cleanup, with a start and a finish notification.
    No autostart, no scheduled task.
#>
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$Root        = $PSScriptRoot
$KrotScript  = Join-Path $Root 'krot.ps1'
$IconPath    = Join-Path $Root 'krot.ico'
$StateDir    = Join-Path $env:LOCALAPPDATA 'krot'
$StatusPath  = Join-Path $StateDir 'status.json'
$PowerShell  = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

# Only one tray instance
$createdNew = $false
$singleton = [Threading.Mutex]::new($true, 'Local\KrotTraySingleton', [ref]$createdNew)
if (-not $createdNew) {
    Write-Warning 'Krot tray is already running.'
    exit 0
}

function Format-Size {
    param([double]$Bytes)
    $ci = [Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -ge 1GB) { return ([string]::Format($ci, '{0:N2} GB', ($Bytes / 1GB))) }
    if ($Bytes -ge 1MB) { return ([string]::Format($ci, '{0:N1} MB', ($Bytes / 1MB))) }
    if ($Bytes -ge 1KB) { return ([string]::Format($ci, '{0:N1} KB', ($Bytes / 1KB))) }
    return ([string]::Format($ci, '{0} B', [int]$Bytes))
}

# Prefer a Windows toast; fall back to the tray balloon notification
function Send-Notice {
    param(
        [Parameter(Mandatory)][string]$Title,
        [string]$Body = ''
    )
    $done = $false
    try {
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
        $texts = $xml.GetElementsByTagName('text')
        [void]$texts.Item(0).AppendChild($xml.CreateTextNode($Title))
        [void]$texts.Item(1).AppendChild($xml.CreateTextNode($Body))
        $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
        $aumid = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($aumid).Show($toast)
        $done = $true
    } catch { }
    if (-not $done -and $script:ni) {
        try { $script:ni.ShowBalloonTip(6000, $Title, $Body, [Windows.Forms.ToolTipIcon]::Info) } catch { }
    }
}

function Get-ResultText {
    param($Status)
    if (-not $Status) { return 'No result file found. Check the logs.' }
    if ($Status.status -eq 'error') {
        return ('Error: ' + [string]$Status.error)
    }
    $total = Format-Size -Bytes ([double]$Status.totalBytes)
    if ($Status.mode -eq 'report') {
        return ('Report ready. Can free: ' + $total)
    }
    $cache = [int]$Status.cacheDeleted + [int]$Status.cacheMoved
    $orph = [int]$Status.orphansDeleted
    $hold = [int]$Status.orphansMoved
    $skip = [int]$Status.cacheSkipped + [int]$Status.orphansSkipped
    $body = ("Cache: {0}. Orphans: {1} deleted, {2} quarantined. Freed: {3}" -f $cache, $orph, $hold, $total)
    if ($skip -gt 0) { $body += (" | skipped: {0}" -f $skip) }
    return $body
}

# ---- ikonka -----------------------------------------------------------------
$script:ni = New-Object System.Windows.Forms.NotifyIcon
$script:ni.Icon = [Drawing.Icon]::new($IconPath)
$script:ni.Text = 'Krot - double-click to clean'
$script:ni.Visible = $true

$script:busy = $false
$script:proc = $null
$script:runStarted = ''

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000

$timer.add_Tick({
    if (-not $script:proc) { return }
    if (-not $script:proc.HasExited) { return }

    $timer.Stop()
    $started = $script:runStarted
    $script:proc.Dispose()
    $script:proc = $null
    $script:busy = $false
    $script:ni.Text = 'Krot - double-click to clean'

    $s = $null
    if (Test-Path -LiteralPath $StatusPath) {
        try { $s = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    }
    $fresh = $false
    if ($s -and $s.started) {
        try {
            $fresh = ([datetimeoffset]::Parse([string]$s.started) -ge [datetimeoffset]::Parse($started).AddSeconds(-2))
        } catch { }
    }
    $title = if ($s -and $s.status -eq 'error') { 'Krot: error' } else { 'Krot: finished' }
    if ($fresh) { $body = Get-ResultText -Status $s }
    else { $body = 'Process finished, but no fresh result file was found.' }
    Send-Notice -Title $title -Body $body
})

function Start-Cleanup {
    if ($script:busy) {
        Send-Notice -Title 'Krot' -Body 'Already running. Please wait.'
        return
    }
    $script:busy = $true
    $script:runStarted = (Get-Date).ToString('o')
    $script:ni.Text = 'Krot - working...'
    Send-Notice -Title 'Krot started' -Body 'Scanning cache and old leftovers...'

    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $PowerShell
    $psi.Arguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode quarantine -IncludeOrphans' -f $KrotScript)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden

    try {
        $script:proc = [Diagnostics.Process]::Start($psi)
        $timer.Start()
    } catch {
        $script:busy = $false
        $script:ni.Text = 'Krot - double-click to clean'
        Send-Notice -Title 'Krot: error' -Body ('Failed to start: ' + $_.Exception.Message)
    }
}

$script:ni.add_DoubleClick({ Start-Cleanup })

# ---- kichik menyu ------------------------------------------------------------
$menu = New-Object System.Windows.Forms.ContextMenuStrip

$mRun = New-Object System.Windows.Forms.ToolStripMenuItem 'Start cleanup'
$mRun.add_Click({ Start-Cleanup })
[void]$menu.Items.Add($mRun)

$mLog = New-Object System.Windows.Forms.ToolStripMenuItem 'Open log'
$mLog.add_Click({
    $log = Join-Path (Join-Path $StateDir 'logs') ((Get-Date).ToString('yyyy-MM-dd') + '.log')
    if (Test-Path -LiteralPath $log) { Start-Process notepad.exe -ArgumentList ('"' + $log + '"') }
    else { Send-Notice -Title 'Krot' -Body 'No log file for today.' }
})
[void]$menu.Items.Add($mLog)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$mExit = New-Object System.Windows.Forms.ToolStripMenuItem 'Exit'
$mExit.add_Click({
    $timer.Stop()
    $script:ni.Visible = $false
    $script:ni.Dispose()
    $menu.Dispose()
    $ctx.Exit()
})
[void]$menu.Items.Add($mExit)

$script:ni.ContextMenuStrip = $menu

$ctx = New-Object System.Windows.Forms.ApplicationContext
try {
    [Windows.Forms.Application]::Run($ctx)
} finally {
    $timer.Dispose()
    $script:ni.Visible = $false
    $script:ni.Dispose()
    $menu.Dispose()
    $singleton.Dispose()
}
