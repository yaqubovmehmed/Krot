<#
.SYNOPSIS
    Krot hidden cleanup runner. No terminal window.
    Shows a start notification and a result notification.
#>
$ErrorActionPreference = 'Stop'

$Root       = $PSScriptRoot
$KrotScript = Join-Path $Root 'krot.ps1'
$StatusPath = Join-Path $env:LOCALAPPDATA 'krot\status.json'

$createdNew = $false
$singleton = [Threading.Mutex]::new($true, 'Local\KrotCleanupRunning', [ref]$createdNew)

function Send-Toast {
    param([Parameter(Mandatory)][string]$Title, [string]$Body = '')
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
    } catch { }
}

function Format-Size {
    param([double]$Bytes)
    $ci = [Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -ge 1GB) { return ([string]::Format($ci, '{0:N2} GB', ($Bytes / 1GB))) }
    if ($Bytes -ge 1MB) { return ([string]::Format($ci, '{0:N1} MB', ($Bytes / 1MB))) }
    if ($Bytes -ge 1KB) { return ([string]::Format($ci, '{0:N1} KB', ($Bytes / 1KB))) }
    return ([string]::Format($ci, '{0} B', [int]$Bytes))
}

function Get-ResultText {
    param($Status)
    if (-not $Status) { return 'No result file found. Check the logs.' }
    if ($Status.status -eq 'error') { return ('Error: ' + [string]$Status.error) }
    $total = Format-Size -Bytes ([double]$Status.totalBytes)
    if ($Status.mode -eq 'report') { return ('Report ready. Can free: ' + $total) }
    $cache = [int]$Status.cacheDeleted + [int]$Status.cacheMoved
    $orph  = [int]$Status.orphansDeleted
    $hold  = [int]$Status.orphansMoved
    $skip  = [int]$Status.cacheSkipped + [int]$Status.orphansSkipped
    $body = ("Cache: {0}. Orphans: {1} deleted, {2} quarantined. Freed: {3}" -f $cache, $orph, $hold, $total)
    if ($skip -gt 0) { $body += (" | skipped: {0}" -f $skip) }
    return $body
}

try {
    if (-not $createdNew) {
        Send-Toast -Title 'Krot' -Body 'Already running. Please wait.'
        exit 0
    }

    Send-Toast -Title 'Krot started' -Body 'Scanning cache and old leftovers...'
    $started = (Get-Date).ToString('o')

    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode quarantine -IncludeOrphans' -f $KrotScript)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden

    $proc = [Diagnostics.Process]::Start($psi)
    $proc.WaitForExit()

    $s = $null
    if (Test-Path -LiteralPath $StatusPath) {
        try { $s = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    }
    $fresh = $false
    if ($s -and $s.started) {
        try { $fresh = ([datetimeoffset]::Parse([string]$s.started) -ge [datetimeoffset]::Parse($started).AddSeconds(-2)) } catch { }
    }
    $title = if ($s -and $s.status -eq 'error') { 'Krot: error' } else { 'Krot: finished' }
    if ($fresh) { $body = Get-ResultText -Status $s }
    else { $body = 'Process finished, but no fresh result file was found.' }
    Send-Toast -Title $title -Body $body
} catch {
    Send-Toast -Title 'Krot: error' -Body $_.Exception.Message
} finally {
    if ($createdNew) { $singleton.ReleaseMutex() }
    $singleton.Dispose()
}
