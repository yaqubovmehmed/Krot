<#
.SYNOPSIS
    Removes Krot shortcuts and installed files. Keeps logs and quarantine by default.
#>
$ErrorActionPreference = 'Stop'

$Target = Join-Path $env:LOCALAPPDATA 'krot'
$Desktop = [Environment]::GetFolderPath('Desktop')
$StartMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'

foreach ($p in @(
    (Join-Path $Desktop 'Krot.lnk'),
    (Join-Path $StartMenu 'Krot.lnk'),
    (Join-Path $StartMenu 'Krot Tray.lnk')
)) {
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
}

if (Test-Path -LiteralPath $Target) {
    $keep = @('logs', 'quarantine', 'keep.txt', 'status.json')
    foreach ($item in Get-ChildItem -LiteralPath $Target -Force) {
        if ($item.Name -in $keep) { continue }
        Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host 'Krot shortcuts and program files removed.'
Write-Host 'Logs and quarantine were kept. Delete them manually if you want.'
