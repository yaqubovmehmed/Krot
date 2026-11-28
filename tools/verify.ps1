<#
.SYNOPSIS
    Offline security and integrity checks for the Krot package.
    No network access. Safe to run from a downloaded ZIP.
#>
param([string]$RepositoryRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath($RepositoryRoot)
$fails = [System.Collections.Generic.List[string]]::new()

function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { $fails.Add($Message) }
}

# 1. Parse every PowerShell file.
$psFiles = @(Get-ChildItem -LiteralPath $root -Recurse -Filter '*.ps1' -File)
foreach ($f in $psFiles) {
    $errs = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs)
    Assert ($errs.Count -eq 0) ("Parse error: " + $f.FullName)
}
Write-Host ('Parse check: ' + $psFiles.Count + ' files')

# 2. Hash verification.
$sumFile = Join-Path $root 'SHA256SUMS.txt'
Assert (Test-Path -LiteralPath $sumFile) 'SHA256SUMS.txt is missing'
if (Test-Path -LiteralPath $sumFile) {
    $expected = @{}
    foreach ($line in [IO.File]::ReadAllLines($sumFile)) {
        if ($line -match '^([0-9a-fA-F]{64})\s+(.+)$') {
            $expected[$Matches[2].Trim().Replace('\', [IO.Path]::DirectorySeparatorChar)] = $Matches[1].ToLowerInvariant()
        }
    }
    Assert ($expected.Count -gt 0) 'No hashes found'
    foreach ($rel in $expected.Keys) {
        $file = Join-Path $root $rel
        Assert (Test-Path -LiteralPath $file) ("Missing: " + $rel)
        if (Test-Path -LiteralPath $file) {
            $actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
            Assert ($actual -eq $expected[$rel]) ("Hash mismatch: " + $rel)
        }
    }
    Write-Host ('Hash check: ' + $expected.Count + ' files')
}

# 3. Forbidden patterns: no remote code, no autostart, no encoded commands.
$binaryFiles = @(Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object { $_.Extension -in @('.ps1', '.cmd', '.json') -and $_.Name -ne 'verify.ps1' })
$forbidden = @(
    'Invoke-Expression',
    '\bIEX\b',
    'Invoke-WebRequest',
    'Invoke-RestMethod',
    'DownloadString',
    'DownloadFile',
    'FromBase64String',
    '-EncodedCommand',
    'Set-ExecutionPolicy\s+.*LocalMachine',
    'Register-ScheduledTask',
    'New-ScheduledTask',
    'schtasks\s+/create',
    'New-ItemProperty\s+.*:\\Run',
    'Set-ItemProperty\s+.*:\\Run'
)
foreach ($f in $binaryFiles) {
    $text = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
    foreach ($pattern in $forbidden) {
        if ($text -match $pattern) { $fails.Add(('Forbidden pattern in {0}: {1}' -f $f.Name, $pattern)) }
    }
}
Write-Host ('Pattern check: ' + $binaryFiles.Count + ' files')

# 4. No personal paths or identities in executable content.
# The username is resolved at runtime instead of being stored in this file.
$userPattern = 'C:\\Users\\' + [regex]::Escape($env:USERNAME)
foreach ($f in $binaryFiles) {
    $text = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
    if ($text -match $userPattern -or $text -match 'D:\\krot' -or $text -match '[^\x00-\x7F]') {
        $fails.Add(('Personal path or non-ASCII text in ' + $f.FullName))
    }
}
Write-Host 'Privacy check: OK'

# 5. Internal engine tests in a temp folder.
$engine = Join-Path $root 'src\krot.ps1'
if (Test-Path -LiteralPath $engine) {
    $output = & $engine -SelfTest *>&1 | Out-String
    if ($output -notmatch 'Result: 34/34') { Write-Host $output; $fails.Add('Self-test did not report 34/34') }
    Write-Host ('Self-test: ' + ($output.Trim().Split("`n")[-1]).Trim())
}

if ($fails.Count -gt 0) {
    Write-Host 'VERIFY FAILED' -ForegroundColor Red
    foreach ($m in $fails) { Write-Host ('  - ' + $m) -ForegroundColor Red }
    exit 1
}
Write-Host 'VERIFY OK' -ForegroundColor Green
