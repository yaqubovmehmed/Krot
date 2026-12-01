<#
.SYNOPSIS
    Normalizes line endings, generates hashes, runs verification and builds the release ZIP.
    Run from any location; all paths are relative to this script.
#>
$ErrorActionPreference = 'Stop'

$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$version = '1.0.3'
$dist = Join-Path $root 'dist'
$zip = Join-Path $dist ('krot-v' + $version + '.zip')

$utf8Bom = New-Object System.Text.UTF8Encoding($true)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

foreach ($file in Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.ps1') {
    if ($file.FullName -like '*\dist\*') { continue }
    $text = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8).Replace("`r`n", "`n").Replace("`n", "`r`n")
    [IO.File]::WriteAllText($file.FullName, $text, $utf8Bom)
}
foreach ($file in Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.cmd') {
    if ($file.FullName -like '*\dist\*') { continue }
    $text = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8).Replace("`r`n", "`n").Replace("`n", "`r`n")
    [IO.File]::WriteAllText($file.FullName, $text, $utf8NoBom)
}
foreach ($file in @((Join-Path $root 'config.json'))) {
    $text = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8).Replace("`r`n", "`n").Replace("`n", "`r`n")
    [IO.File]::WriteAllText($file, $text, $utf8NoBom)
}

$sumLines = [System.Collections.Generic.List[string]]::new()
foreach ($rel in @('src\krot.ps1', 'src\krot-tray.ps1', 'src\krot-clean.ps1', 'src\krot.ico')) {
    $hash = (Get-FileHash -LiteralPath (Join-Path $root $rel) -Algorithm SHA256).Hash.ToLowerInvariant()
    $sumLines.Add(($hash + '  ' + $rel))
}
[IO.File]::WriteAllLines((Join-Path $root 'SHA256SUMS.txt'), $sumLines, $utf8NoBom)

& (Join-Path $root 'tools\verify.ps1') -RepositoryRoot $root
if ($LASTEXITCODE -ne 0) { throw 'Verification failed; ZIP was not built.' }

New-Item -ItemType Directory -Path $dist -Force | Out-Null
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }

$stage = Join-Path $dist ('stage-' + $version)
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
New-Item -ItemType Directory -Path $stage -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage 'src') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage 'tools') -Force | Out-Null

foreach ($f in @(
    'Install.cmd', 'Uninstall.cmd', 'install.ps1', 'uninstall.ps1',
    'config.json', 'README.md', 'LICENSE', 'SECURITY.md', 'CHANGELOG.md', 'CONTRIBUTING.md', 'CODE_OF_CONDUCT.md', 'SHA256SUMS.txt'
)) {
    Copy-Item -LiteralPath (Join-Path $root $f) -Destination (Join-Path $stage $f)
}
foreach ($f in @('krot.ps1', 'krot-tray.ps1', 'krot-clean.ps1', 'krot.ico')) {
    Copy-Item -LiteralPath (Join-Path $root ('src\' + $f)) -Destination (Join-Path $stage ('src\' + $f))
}
foreach ($f in @('verify.ps1', 'Verify.cmd')) {
    Copy-Item -LiteralPath (Join-Path $root ('tools\' + $f)) -Destination (Join-Path $stage ('tools\' + $f))
}

Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -CompressionLevel Optimal
Remove-Item -LiteralPath $stage -Recurse -Force

Write-Host ('Built: ' + $zip)
Write-Host ('Size: ' + (Get-Item $zip).Length + ' bytes')
