<#
.SYNOPSIS
    Installs Krot into %LOCALAPPDATA%\krot and creates a desktop shortcut.
    No autostart, no scheduled task, no admin rights, no network access.
#>
$ErrorActionPreference = 'Stop'

$Bundle = $PSScriptRoot
$Src    = Join-Path $Bundle 'src'
$Target = Join-Path $env:LOCALAPPDATA 'krot'
$Desktop = [Environment]::GetFolderPath('Desktop')
$StartMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
$PowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Send-Toast {
    param([string]$Title, [string]$Body)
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

function Test-BundleIntegrity {
    param([string]$Root, [string]$SumFile)
    if (-not (Test-Path -LiteralPath $SumFile)) { throw 'SHA256SUMS.txt is missing.' }
    $expected = @{}
    foreach ($line in [IO.File]::ReadAllLines($SumFile)) {
        if ($line -match '^([0-9a-fA-F]{64})\s+(.+)$') {
            $expected[$Matches[2].Trim().Replace('\', [IO.Path]::DirectorySeparatorChar)] = $Matches[1].ToLowerInvariant()
        }
    }
    if ($expected.Count -eq 0) { throw 'SHA256SUMS.txt contains no hashes.' }

    foreach ($rel in $expected.Keys) {
        $file = Join-Path $Root $rel
        if (-not (Test-Path -LiteralPath $file)) { throw "Missing file: $rel" }
        $actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $expected[$rel]) { throw "Integrity check failed: $rel" }
    }

    $listed = @($expected.Keys | ForEach-Object { $_.Replace([IO.Path]::DirectorySeparatorChar, '\') })
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $Root 'src') -File) {
        $rel = 'src\' + $file.Name
        if ($rel -notin $listed) { throw "Unlisted file in src: $($file.Name)" }
    }
}

function New-Shortcut {
    param(
        [string]$Path,
        [string]$Target,
        [string]$Arguments,
        [string]$Icon,
        [string]$Description
    )
    $wsh = New-Object -ComObject WScript.Shell
    $lnk = $wsh.CreateShortcut($Path)
    $lnk.TargetPath = $Target
    $lnk.Arguments = $Arguments
    $lnk.WorkingDirectory = $TargetDir
    $lnk.IconLocation = "$Icon,0"
    $lnk.Description = $Description
    $lnk.Save()
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($lnk)
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($wsh)
}

try {
    Test-BundleIntegrity -Root $Bundle -SumFile (Join-Path $Bundle 'SHA256SUMS.txt')
    Write-Host 'Integrity check: OK'

    New-Item -ItemType Directory -Path $Target -Force | Out-Null
    foreach ($file in Get-ChildItem -LiteralPath $Src -File) {
        Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $Target $file.Name) -Force
    }

    $configSource = Join-Path $Bundle 'config.json'
    $configTarget = Join-Path $Target 'config.json'
    if (-not (Test-Path -LiteralPath $configTarget)) { Copy-Item -LiteralPath $configSource -Destination $configTarget }

    $cleanScript = Join-Path $Target 'krot-clean.ps1'
    $trayScript  = Join-Path $Target 'krot-tray.ps1'
    $icon        = Join-Path $Target 'krot.ico'
    $cleanArgs   = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $cleanScript
    $trayArgs    = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $trayScript

    $TargetDir = $Target
    New-Shortcut -Path (Join-Path $Desktop 'Krot.lnk') -Target $PowerShell -Arguments $cleanArgs -Icon $icon -Description 'Krot - safe cache cleaner'
    if (Test-Path -LiteralPath $StartMenu) {
        New-Shortcut -Path (Join-Path $StartMenu 'Krot.lnk') -Target $PowerShell -Arguments $cleanArgs -Icon $icon -Description 'Krot - safe cache cleaner'
        New-Shortcut -Path (Join-Path $StartMenu 'Krot Tray.lnk') -Target $PowerShell -Arguments $trayArgs -Icon $icon -Description 'Krot - tray icon'
    }

    Write-Host ('Installed to: ' + $Target)
    Write-Host 'Desktop shortcut: Krot.lnk'
    Write-Host 'No autostart and no scheduled task were created.'
    Send-Toast -Title 'Krot installed' -Body 'Desktop shortcut created. Double-click it to clean.'
} catch {
    Write-Host ('INSTALL FAILED: ' + $_.Exception.Message) -ForegroundColor Red
    Send-Toast -Title 'Krot: install failed' -Body $_.Exception.Message
    exit 1
}
