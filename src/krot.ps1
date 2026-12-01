<#
.SYNOPSIS
    Krot v1.0.3 - safe cache and ownerless-folder cleaner for Windows.

.DESCRIPTION
    Regenerable cache files are deleted directly. No quarantine copy is kept for them.
    Only ownerless AppData folders are quarantined when they are younger than
    orphanDeleteDays; older ones are deleted permanently. Every candidate passes
    four checks:
      1. Age      - recent files are left alone
      2. In use   - locked files are left alone
      3. Risk     - data files (.db, .json, .pst, .exe, ...) are left alone
      4. Scope    - only approved cache locations are scanned

    Ownership is inferred from registry Uninstall keys, Appx packages, Program Files,
    running processes, Run keys, Startup and desktop shortcuts. A folder whose name
    matches a known owner is never touched.

.PARAMETER Mode
    report     - measure only, change nothing (default)
    quarantine - delete cache directly; handle ownerless folders
    auto       - same as quarantine, but only when free space is below the threshold

.PARAMETER Force
    Ignore the free-space threshold.

.PARAMETER IncludeOrphans
    Also process ownerless folders. This is the riskiest category and requires consent.

.PARAMETER ScanRoot
    Scan only this folder (testing).

.PARAMETER Restore
    Restore a quarantine session by folder or manifest path.

.PARAMETER Purge
    Permanently delete expired quarantine sessions.

.PARAMETER SelfTest
    Internal tests in a temp folder. Touches nothing real.
#>
[CmdletBinding()]
param(
    [ValidateSet('report', 'quarantine', 'auto')]
    [string]$Mode = 'report',

    [switch]$Force,

    [switch]$IncludeOrphans,

    [string]$ScanRoot,

    [string]$Restore,

    [switch]$Purge,

    [switch]$SelfTest
)

# Deliberately 'Continue': one unreadable folder must not stop the whole run.
# Errors at known locations are caught explicitly.
$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
$ScriptVersion = '1.0.3'

$Root          = $PSScriptRoot
$ConfigPath    = Join-Path $Root 'config.json'
$StateDir      = Join-Path $env:LOCALAPPDATA 'krot'
$LogDir        = Join-Path $StateDir 'logs'
$QuarantineDir = Join-Path $StateDir 'quarantine'
$KeepFile      = Join-Path $StateDir 'keep.txt'
$StatusPath    = Join-Path $StateDir 'status.json'
$LogFile       = Join-Path $LogDir ((Get-Date).ToString('yyyy-MM-dd') + '.log')

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Paths can appear as 8.3 short names (for example C:\Users\RUNNER~1 on CI).
# Normalize them before any prefix comparison so exclusions and cache checks stay correct.
try {
    Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class KrotLongPath {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetLongPathName(string shortPath, StringBuilder longPath, uint length);
    public static string Convert(string path) {
        if (string.IsNullOrEmpty(path)) return path;
        var sb = new StringBuilder(1024);
        uint n = GetLongPathName(path, sb, (uint)sb.Capacity);
        if (n > sb.Capacity) { sb.Capacity = (int)n; n = GetLongPathName(path, sb, (uint)n); }
        return n == 0 ? path : sb.ToString();
    }
}
'@ -ErrorAction Stop
} catch { }

function Get-LongPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    try {
        $full = [IO.Path]::GetFullPath($Path)
        if ('KrotLongPath' -as [type]) { return [KrotLongPath]::Convert($full) }
        return $full
    } catch { return $Path }
}

foreach ($d in @($StateDir, $LogDir, $QuarantineDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# --------------------------------------------------------- protection lists ---
# Data files: never deleted automatically (HashSet for fast lookup)
$ProtectedExtensions = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($e in @(
    '.db', '.sqlite', '.sqlite3', '.mdf', '.ldf',
    '.json', '.ini', '.config', '.xml', '.yml', '.yaml', '.toml',
    '.pst', '.ost', '.mbox', '.eml',
    '.kdbx', '.pfx', '.p12', '.key', '.pem',
    '.doc', '.docx', '.xls', '.xlsx', '.pdf',
    '.psd', '.ai', '.blend', '.unity', '.uasset',
    '.exe', '.dll', '.sys', '.msi', '.lnk'
)) { [void]$ProtectedExtensions.Add($e) }

# System folders: never considered ownerless
$SystemFolderTokens = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($n in @(
    'Microsoft', 'Packages', 'Temp', 'Programs', 'Comms', 'D3DSCache', 'CrashDumps',
    'VirtualStore', 'History', 'GroupPolicy', 'IsolatedStorage', 'Package Cache',
    'tdb', 'Downloaded Installations', 'Microsoft Corporation', 'Windows', 'TempState',
    'Microsoft Help', 'Microsoft.NET', 'MSBuild', 'NuGet', 'RemoteFX', 'Squirrel',
    'Installer', 'Logs', 'Cache', 'ConnectedDevicesPlatform', 'ElevatedDiagnostics',
    'PeerDistRepub', 'PublishRoots', 'PlaceholderTileLogoFolder', 'Application Data',
    'INetCache', 'INetCookies', 'NetCache', 'Speech_OneCore', 'MicrosoftEdge',
    'Desktop', 'Documents', 'Downloads', 'OneDrive', 'Application Data', 'Temporary Internet Files',
    'Common', 'Common Files', 'Temp Folder'
)) { [void]$SystemFolderTokens.Add((($n.ToLowerInvariant()) -replace '[^a-z0-9]', '')) }

# ---------------------------------------------------------------- logging ---
function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '[{0}] [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try { [IO.File]::AppendAllText($LogFile, $line + "`r`n", $Utf8NoBom) } catch { }
    try {
        switch ($Level) {
            'WARN'  { Write-Host $line -ForegroundColor Yellow }
            'ERROR' { Write-Host $line -ForegroundColor Red }
            default { Write-Host $line }
        }
    } catch { }
}

# Tray reads the result from this file (it never parses the log).
$script:Status = [ordered]@{
    status        = 'running'
    mode          = 'report'
    started       = (Get-Date).ToString('o')
    finished      = $null
    durationSec   = 0
    cacheFound    = 0
    cacheDeleted  = 0
    cacheMoved    = 0
    cacheSkipped  = 0
    cacheBytes    = 0
    orphansFound  = 0
    orphansDeleted = 0
    orphansMoved  = 0
    orphansSkipped = 0
    orphansBytes  = 0
    totalBytes    = 0
    note          = ''
    error         = ''
}

function Write-Status {
    try {
        $json = $script:Status | ConvertTo-Json -Depth 4
        [IO.File]::WriteAllText($StatusPath, $json, $Utf8NoBom)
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

# ----------------------------------------------------------------- config ---
function Read-Config {
    $defaults = [ordered]@{
        mode             = 'report'
        minFreeSpaceGB   = 15
        quarantineDays   = 14
        tempMinAgeHours  = 1
        otherMinAgeDays  = 7
        logRetentionDays = 30
        orphanMinAgeDays = 30
        orphanMinSizeMB  = 10
        orphanDeleteDays = 30
        quarantineRoot   = ''
        deleteCacheDirectly = $true
        exclude          = @()
    }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return [pscustomobject]$defaults }
    try {
        $c = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $c) { throw 'empty config' }
        foreach ($k in $defaults.Keys) {
            if ($null -eq $c.PSObject.Properties[$k]) {
                $c | Add-Member -NotePropertyName $k -NotePropertyValue $defaults[$k] -Force
            }
        }
        # Clamp bad or negative values before they affect logs or quarantine expiry
        $c.logRetentionDays = Get-ClampedInt $c.logRetentionDays 1 365 30
        $c.quarantineDays   = Get-ClampedInt $c.quarantineDays 1 365 14
        $c.tempMinAgeHours  = Get-ClampedInt $c.tempMinAgeHours 0 8760 1
        $c.otherMinAgeDays  = Get-ClampedInt $c.otherMinAgeDays 0 3650 7
        $c.orphanMinAgeDays = Get-ClampedInt $c.orphanMinAgeDays 1 3650 30
        $c.orphanDeleteDays = Get-ClampedInt $c.orphanDeleteDays 1 3650 30
        $c.minFreeSpaceGB   = Get-ClampedInt $c.minFreeSpaceGB 0 10000 15
        $c.orphanMinSizeMB  = Get-ClampedInt $c.orphanMinSizeMB 0 100000 10
        return $c
    } catch {
        Write-Log "config.json could not be read, using defaults: $($_.Exception.Message)" -Level WARN
        return [pscustomobject]$defaults
    }
}

function Get-BoolValue {
    param($Value, [bool]$Default = $false)
    if ($null -eq $Value) { return $Default }
    if ($Value -is [bool]) { return $Value }
    $s = ([string]$Value).Trim().ToLowerInvariant()
    if ($s -in @('1', 'true', 'yes', 'y', 'ha')) { return $true }
    if ($s -in @('0', 'false', 'no', 'n', 'yoq')) { return $false }
    return $Default
}

function Get-ClampedInt {
    param($Value, [int]$Min, [int]$Max, [int]$Default)
    $n = 0
    if (-not [int]::TryParse([string]$Value, [ref]$n)) { return $Default }
    if ($n -lt $Min) { return $Min }
    if ($n -gt $Max) { return $Max }
    return $n
}

function Rotate-Logs {
    param([int]$Days = 30)
    if ($Days -lt 1) { return }
    $limit = (Get-Date).AddDays(-$Days)
    Get-ChildItem -Path $LogDir -Filter '*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $limit } |
        ForEach-Object { try { Remove-Item -LiteralPath $_.FullName -Force } catch { } }
}

# ------------------------------------------------------- o'rtonilton ro'yxat ---
function Get-KeepList {
    param([string]$KeepFile = $script:KeepFile)
    if (-not (Test-Path -LiteralPath $KeepFile)) { return @() }
    try {
        return @([IO.File]::ReadAllLines($KeepFile, [Text.Encoding]::UTF8) |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    } catch { return @() }
}

function Add-KeepEntry {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$KeepFile = $script:KeepFile
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $list = Get-KeepList -KeepFile $KeepFile
    foreach ($k in $list) {
        if ((Get-LongPath $k).Equals((Get-LongPath $Path), [StringComparison]::OrdinalIgnoreCase)) { return }
    }
    try { [IO.File]::AppendAllText($KeepFile, $Path + "`r`n", $Utf8NoBom) } catch { }
}

function Test-Kept {
    param([string]$Path, [string[]]$Keep)
    if (-not $Keep) { return $false }
    $longPath = Get-LongPath $Path
    foreach ($k in $Keep) {
        if ([string]::IsNullOrWhiteSpace($k)) { continue }
        if ($longPath.StartsWith((Get-LongPath $k), [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

# --------------------------------------------------------------- toifalar ---
function Get-Categories {
    param([int]$TempMinAgeHours = 1, [int]$OtherMinAgeDays = 7)

    $sysRoot = $env:SystemRoot
    $local   = $env:LOCALAPPDATA

    return @(
        [pscustomobject]@{
            Name = 'UserTemp'; Paths = @($env:TEMP); MinAgeHours = $TempMinAgeHours
            Filter = $null; PathMatch = $null; Note = 'User temporary files'
        }
        [pscustomobject]@{
            Name = 'WindowsTemp'; Paths = @((Join-Path $sysRoot 'Temp')); MinAgeHours = $TempMinAgeHours
            Filter = $null; PathMatch = $null; Note = 'System temporary files (admin required)'
        }
        [pscustomobject]@{
            Name = 'CrashDumps'; Paths = @((Join-Path $local 'CrashDumps')); MinAgeHours = $TempMinAgeHours
            Filter = $null; PathMatch = $null; Note = 'Application crash dumps'
        }
        [pscustomobject]@{
            Name = 'WER'; Paths = @((Join-Path $local 'Microsoft\Windows\WER')); MinAgeHours = $OtherMinAgeDays * 24
            Filter = $null; PathMatch = $null; Note = 'Windows error reports'
        }
        [pscustomobject]@{
            Name = 'DeliveryOpt'
            Paths = @(
                (Join-Path $sysRoot 'SoftwareDistribution\DeliveryOptimization'),
                (Join-Path $sysRoot 'ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization')
            )
            MinAgeHours = $TempMinAgeHours; Filter = $null; PathMatch = $null
            Note = 'Update delivery cache (admin required)'
        }
        [pscustomobject]@{
            Name = 'WinUpdate'; Paths = @((Join-Path $sysRoot 'SoftwareDistribution\Download'))
            MinAgeHours = $OtherMinAgeDays * 24; Filter = $null; PathMatch = $null
            Note = 'Windows Update downloaded packages (admin required)'
        }
        [pscustomobject]@{
            Name = 'Thumbnails'; Paths = @((Join-Path $local 'Microsoft\Windows\Explorer'))
            MinAgeHours = $TempMinAgeHours; Filter = 'thumbcache_*.db'; PathMatch = $null
            AllowProtected = $true
            Note = 'Stale thumbnail cache (Windows recreates it)'
        }
        [pscustomobject]@{
            Name = 'D3DSCache'; Paths = @((Join-Path $local 'D3DSCache')); MinAgeHours = $TempMinAgeHours
            Filter = $null; PathMatch = $null; Note = 'DirectX shader cache'
        }
        [pscustomobject]@{
            Name = 'BrowserCache'
            Paths = @(
                (Join-Path $local 'Google\Chrome\User Data'),
                (Join-Path $local 'Microsoft\Edge\User Data'),
                (Join-Path $local 'BraveSoftware\Brave-Browser\User Data'),
                (Join-Path $local 'Vivaldi\User Data'),
                (Join-Path $env:APPDATA 'Opera Software\Opera Stable')
            )
            MinAgeHours = $TempMinAgeHours; Filter = $null
            PathMatch = '(?i)\\(Cache|Code Cache|GPUCache|DawnCache|ShaderCache|GrShaderCache)\\'
            Note = 'Browser caches (pages reload)'
        }
        [pscustomobject]@{
            Name = 'DevCache'
            Paths = @(
                (Join-Path $local 'pip\Cache'),
                (Join-Path $local 'pypa'),
                (Join-Path $local 'npm-cache'),
                (Join-Path $local 'Yarn\Cache'),
                (Join-Path $local 'pnpm\store')
            )
            MinAgeHours = $OtherMinAgeDays * 24; Filter = $null; PathMatch = $null
            Note = 'Developer package caches (re-downloadable)'
        }
        [pscustomobject]@{
            Name = 'UwpCache'; Paths = @((Join-Path $local 'Packages'))
            MinAgeHours = $OtherMinAgeDays * 24; Filter = $null
            PathMatch = '(?i)\\(LocalCache\\(Temp|INetCache|CrashDumps|Microsoft\\Windows\\INetCache)|TempState)\\'
            Note = 'Store app temporary cache'
        }
        [pscustomobject]@{
            Name = 'EditorCache'
            Paths = @(
                (Join-Path $env:APPDATA 'Code\Cache'),
                (Join-Path $env:APPDATA 'Code\CachedData'),
                (Join-Path $env:APPDATA 'Code\Code Cache'),
                (Join-Path $env:APPDATA 'Code\GPUCache')
            )
            MinAgeHours = $OtherMinAgeDays * 24; Filter = $null; PathMatch = $null
            Guard = @('Code')
            Note = 'VS Code regenerable caches'
        }
        [pscustomobject]@{
            Name = 'FirefoxCache'
            Paths = @(
                (Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles'),
                (Join-Path $local 'Mozilla\Firefox\Profiles')
            )
            MinAgeHours = $TempMinAgeHours; Filter = $null
            PathMatch = '(?i)\\cache2\\'
            Guard = @('firefox')
            Note = 'Firefox web cache'
        }
        [pscustomobject]@{
            Name = 'ThunderbirdCache'
            Paths = @((Join-Path $env:APPDATA 'Thunderbird\Profiles'))
            MinAgeHours = $TempMinAgeHours; Filter = $null
            PathMatch = '(?i)\\cache2\\'
            Guard = @('thunderbird')
            Note = 'Thunderbird mail cache'
        }
        [pscustomobject]@{
            Name = 'WebViewCache'
            Paths = @((Join-Path $local 'Microsoft\EdgeWebView\Application'))
            MinAgeHours = $TempMinAgeHours; Filter = $null
            PathMatch = '(?i)\\(Cache|Code Cache|GPUCache)\\'
            Guard = @('msedgewebview2')
            Note = 'Edge WebView2 regenerable caches'
        }
        [pscustomobject]@{
            Name = 'ChatCache'
            Paths = @(
                (Join-Path $env:APPDATA 'discord'),
                (Join-Path $env:APPDATA 'Slack'),
                (Join-Path $env:APPDATA 'Microsoft\Teams'),
                (Join-Path $local 'Microsoft\Teams')
            )
            MinAgeHours = $TempMinAgeHours; Filter = $null
            PathMatch = '(?i)\\(Cache|Code Cache|GPUCache)\\'
            Guard = @('Discord', 'slack', 'Teams', 'ms-teams')
            Note = 'Chat app regenerable caches'
        }
        [pscustomobject]@{
            Name = 'GpuCache'
            Paths = @(
                (Join-Path $local 'NVIDIA\DXCache'),
                (Join-Path $local 'NVIDIA\GLCache'),
                (Join-Path $local 'AMD\DxCache'),
                (Join-Path $local 'AMD\GLCache')
            )
            MinAgeHours = $OtherMinAgeDays * 24; Filter = $null; PathMatch = $null
            Note = 'GPU shader caches (regenerated on demand)'
        }
        [pscustomobject]@{
            Name = 'DevExtraCache'
            Paths = @(
                (Join-Path $local 'go-build'),
                (Join-Path $env:USERPROFILE '.cargo\registry\cache'),
                (Join-Path $env:USERPROFILE '.gradle\caches')
            )
            MinAgeHours = $OtherMinAgeDays * 24; Filter = $null; PathMatch = $null
            Note = 'Rebuildable language tool caches'
        }
        [pscustomobject]@{
            Name = 'IconCache'
            Paths = @((Join-Path $local 'Microsoft\Windows\Explorer'))
            MinAgeHours = $TempMinAgeHours; Filter = 'iconcache_*.db'; PathMatch = $null
            AllowProtected = $true
            Note = 'Icon cache (Windows recreates it)'
        }
    )
}

# ------------------------------------------------------------------- checks ---
function Test-FileInUse {
    param([Parameter(Mandatory)][string]$Path)
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        $fs.Close()
        return $false
    } catch {
        return $true
    }
}

function Test-FolderBusy {
    param([Parameter(Mandatory)][string]$Path)
    foreach ($f in @(Get-SafeFiles -Path $Path)) {
        if (Test-FileInUse -Path $f.FullName) { return $true }
    }
    return $false
}

function Test-ProtectedFile {
    param([Parameter(Mandatory)][string]$Path)
    $ext = [IO.Path]::GetExtension($Path)
    if ([string]::IsNullOrWhiteSpace($ext)) { return $false }
    return $ProtectedExtensions.Contains($ext)
}

function Test-Excluded {
    param([string]$Path, [string[]]$Exclude)
    if (-not $Exclude) { return $false }
    $longPath = Get-LongPath $Path
    foreach ($e in $Exclude) {
        if ([string]::IsNullOrWhiteSpace($e)) { continue }
        if ($longPath.StartsWith((Get-LongPath $e), [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-FileOwner {
    param([string]$Path)
    try {
        $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
        if (-not [string]::IsNullOrWhiteSpace($vi.CompanyName)) { return $vi.CompanyName }
        if (-not [string]::IsNullOrWhiteSpace($vi.ProductName)) { return $vi.ProductName }
    } catch { }
    return ''
}

# ------------------------------------------------------- etolik indeksi ---
function Get-Token {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    return ($Text.ToLowerInvariant() -replace '[^a-z0-9]', '')
}

function New-OwnerSet {
    # Comma prevents PowerShell from unrolling the returned collection
    return ,([System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase))
}

# Registry paths come in many shapes ("C:\App\a.exe" /x, quotes, bad characters).
# This function never throws.
function Get-SafeLeaf {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    try {
        $t = $Text.Trim().Trim('"')
        $t = $t -replace '[<>|?*"]', ''
        $t = $t.TrimEnd('\')
        if ($t.Length -le 3) { return '' }
        return (Split-Path -Leaf $t -ErrorAction Stop)
    } catch { return '' }
}

function Get-OwnerIndex {
    $index = New-OwnerSet
    $procPaths = New-Object System.Collections.ArrayList

    $add = {
        param([string]$s)
        $t = Get-Token $s
        if ($t.Length -ge 3) { [void]$index.Add($t) }
    }

    # 1) O'rnatilton insturlar (registry Uninstall)
    foreach ($r in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        foreach ($key in @(Get-ChildItem -LiteralPath $r -ErrorAction SilentlyContinue)) {
            $p = $null
            try { $p = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue } catch { }
            if ($null -eq $p) { continue }
            if ($p.DisplayName) { & $add $p.DisplayName }
            if ($p.Publisher)   { & $add $p.Publisher }
            if ($p.InstallLocation) {
                & $add (Get-SafeLeaf $p.InstallLocation)
            }
            if ($p.DisplayIcon) {
                $icon = (($p.DisplayIcon) -split ',')[0]
                $iconName = ''
                try { $iconName = [IO.Path]::GetFileNameWithoutExtension($icon.Trim().Trim('"')) } catch { $iconName = '' }
                if ($iconName) { & $add $iconName }
            }
        }
    }

    # 2) Store (MSIX) iloandlar
    if (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue) {
        foreach ($pkg in @(Get-AppxPackage -ErrorAction SilentlyContinue)) {
            & $add $pkg.Name
            if ($pkg.InstallLocation) { & $add (Get-SafeLeaf $pkg.InstallLocation) }
        }
    }

    # 3) Program Files foldersi
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, (Join-Path $env:LOCALAPPDATA 'Programs'))) {
        if ([string]::IsNullOrWhiteSpace($base)) { continue }
        if (-not (Test-Path -LiteralPath $base)) { continue }
        foreach ($d in @(Get-ChildItem -LiteralPath $base -Directory -Force -ErrorAction SilentlyContinue)) {
            & $add $d.Name
        }
    }

    # 4) Ishlab turton processes (name + yo'l)
    foreach ($pr in @(Get-Process -ErrorAction SilentlyContinue)) {
        & $add $pr.ProcessName
        try {
            if ($pr.Path) {
                [void]$procPaths.Add($pr.Path)
                & $add (Split-Path -Leaf (Split-Path -Parent $pr.Path))
            }
        } catch { }
    }

    # 5) Avtoyuklash (Run keys)
    foreach ($rk in @(
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
    )) {
        $p = $null
        try { $p = Get-ItemProperty -LiteralPath $rk -ErrorAction SilentlyContinue } catch { }
        if ($null -eq $p) { continue }
        foreach ($prop in $p.PSObject.Properties) {
            if ($prop.Name -like 'PS*') { continue }
            & $add $prop.Name
            $exe = (($prop.Value) -split ',')[0].Trim().Trim('"')
            if ($exe) {
                $exeName = ''
                try { $exeName = [IO.Path]::GetFileNameWithoutExtension($exe) } catch { $exeName = '' }
                if ($exeName) { & $add $exeName }
            }
        }
    }

    # 6) Startup folder
    foreach ($su in @([Environment]::GetFolderPath('Startup'), [Environment]::GetFolderPath('CommonStartup'))) {
        if ([string]::IsNullOrWhiteSpace($su) -or -not (Test-Path -LiteralPath $su)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $su -File -Force -ErrorAction SilentlyContinue)) {
            & $add $f.BaseName
        }
    }

    # 7) Ish stoli and Start menyuingi yorliqlar (portativ insturlar for)
    foreach ($lnkRoot in @(
        [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('CommonDesktopDirectory'),
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs')
    )) {
        if ([string]::IsNullOrWhiteSpace($lnkRoot) -or -not (Test-Path -LiteralPath $lnkRoot)) { continue }
        foreach ($lnk in @(Get-SafeFiles -Path $lnkRoot -Filter '*.lnk')) {
            & $add $lnk.BaseName
        }
    }

    return [pscustomobject]@{
        Index        = $index
        ProcessPaths = @($procPaths)
    }
}

function Test-OwnedFolder {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Index
    )
    $t = Get-Token $Name
    # If no token can be extracted we cannot judge, so we err on the safe side (owned)
    if ($t.Length -lt 3) { return $true }
    if ($Index.Contains($t)) { return $true }
    if ($t.Length -ge 5) {
        foreach ($k in $Index) {
            if ($k.Length -ge 5 -and ($k.Contains($t) -or $t.Contains($k))) { return $true }
        }
    }
    return $false
}

# --------------------------------------------------------------- o'lchov ---
function Get-FolderSize {
    param([Parameter(Mandatory)][string]$Path)
    $bytes = [int64]0
    $count = 0
    $last = [datetime]::MinValue
    Get-SafeFiles -Path $Path | ForEach-Object {
        $bytes += $_.Length
        $count++
        if ($_.LastWriteTime -gt $last) { $last = $_.LastWriteTime }
    }
    return [pscustomobject]@{ Bytes = $bytes; Files = $count; LastActivity = $last }
}

function Test-ProcessUsing {
    param([string]$Path, [string[]]$ProcessPaths)
    if (-not $ProcessPaths) { return $false }
    $prefix = (Get-LongPath $Path).TrimEnd('\') + '\'
    foreach ($p in $ProcessPaths) {
        if ((Get-LongPath $p).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

# Decide on one folder. Returns: Orphan, Reason, Bytes, Files
function Test-OrphanFolder {
    param(
        [Parameter(Mandatory)]$Folder,
        [Parameter(Mandatory)]$Index,
        [string[]]$ProcessPaths = @(),
        [string[]]$Keep = @(),
        [string[]]$CachePaths = @(),
        [int]$MinAgeDays = 180,
        [int64]$MinSizeBytes = 10MB
    )

    $name = $Folder.Name
    $path = $Folder.FullName

    if ($SystemFolderTokens.Contains((Get-Token $name))) {
        return [pscustomobject]@{ Orphan = $false; Reason = 'system'; Bytes = 0; Files = 0 }
    }
    if (($Folder.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        return [pscustomobject]@{ Orphan = $false; Reason = 'link'; Bytes = 0; Files = 0 }
    }
    if (Test-Kept -Path $path -Keep $Keep) {
        return [pscustomobject]@{ Orphan = $false; Reason = 'kept'; Bytes = 0; Files = 0 }
    }
    # Cache category already covers this folder - we do not duplicate
    $longPath = Get-LongPath $path
    foreach ($c in $CachePaths) {
        if ([string]::IsNullOrWhiteSpace($c)) { continue }
        $longCache = Get-LongPath $c
        if ($longCache.StartsWith($longPath, [StringComparison]::OrdinalIgnoreCase) -or
            $longPath.StartsWith($longCache, [StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Orphan = $false; Reason = 'cache'; Bytes = 0; Files = 0 }
        }
    }
    if (Test-OwnedFolder -Name $name -Index $Index) {
        return [pscustomobject]@{ Orphan = $false; Reason = 'owned'; Bytes = 0; Files = 0 }
    }
    # Age is based on the newest file inside, not the folder timestamp
    # The folder timestamp can be older than the newest file inside it.
    $size = Get-FolderSize -Path $path
    $last = $size.LastActivity
    if ($last -eq [datetime]::MinValue) { $last = $Folder.LastWriteTime }
    $ageDays = [int]((Get-Date) - $last).TotalDays
    if ($ageDays -lt $MinAgeDays) {
        return [pscustomobject]@{ Orphan = $false; Reason = 'recent'; Bytes = 0; Files = 0 }
    }
    if (Test-ProcessUsing -Path $path -ProcessPaths $ProcessPaths) {
        return [pscustomobject]@{ Orphan = $false; Reason = 'inUse'; Bytes = 0; Files = 0 }
    }
    if ($size.Bytes -lt $MinSizeBytes) {
        return [pscustomobject]@{ Orphan = $false; Reason = 'small'; Bytes = $size.Bytes; Files = $size.Files }
    }

    return [pscustomobject]@{
        Orphan = $true; Reason = 'orphan'; Bytes = $size.Bytes; Files = $size.Files
        AgeDays = $ageDays; LastActivity = $last
    }
}

function Invoke-OrphanScan {
    param(
        [Parameter(Mandatory)]$Index,
        [string[]]$ProcessPaths = @(),
        [string[]]$Keep = @(),
        [string[]]$CachePaths = @(),
        [int]$MinAgeDays = 180,
        [int64]$MinSizeBytes = 10MB,
        $Roots = $null
    )

    if (-not $Roots) {
        $Roots = @(
            [pscustomobject]@{ Path = $env:LOCALAPPDATA;                       Label = 'Local' }
            [pscustomobject]@{ Path = $env:APPDATA;                            Label = 'Roaming' }
            [pscustomobject]@{ Path = (Join-Path $env:LOCALAPPDATA 'Programs'); Label = 'Programs' }
        )
    }

    $found = New-Object System.Collections.ArrayList
    $stats = [ordered]@{ checked = 0; system = 0; link = 0; kept = 0; cache = 0; owned = 0; recent = 0; inUse = 0; small = 0 }

    foreach ($root in $Roots) {
        if ([string]::IsNullOrWhiteSpace($root.Path)) { continue }
        if (-not (Test-Path -LiteralPath $root.Path)) { continue }

        foreach ($d in @(Get-ChildItem -LiteralPath $root.Path -Directory -Force -ErrorAction SilentlyContinue)) {
            $stats.checked++
            $r = Test-OrphanFolder -Folder $d -Index $Index -ProcessPaths $ProcessPaths -Keep $Keep `
                -CachePaths $CachePaths -MinAgeDays $MinAgeDays -MinSizeBytes $MinSizeBytes

            switch ($r.Reason) {
                'system'     { $stats.system++ }
                'link'    { $stats.link++ }
                'kept' { $stats.kept++ }
                'cache'      { $stats.cache++ }
                'owned' { $stats.owned++ }
                'recent'      { $stats.recent++ }
                'inUse'   { $stats.inUse++ }
                'small'    { $stats.small++ }
            }

            if ($r.Orphan) {
                $age = [int]$r.AgeDays
                $conf = 'low'
                if ($age -ge 180) { $conf = 'high' } elseif ($age -ge 90) { $conf = 'medium' }
                [void]$found.Add([pscustomobject]@{
                    Name      = $d.Name
                    Path      = $d.FullName
                    Location       = $root.Label
                    Size      = (Format-Size -Bytes $r.Bytes)
                    SizeBytes = $r.Bytes
                    Files   = $r.Files
                    AgeDays   = $age
                    LastActivity    = $r.LastActivity
                    Confidence   = $conf
                })
            }
        }
    }

    return [pscustomobject]@{
        Orphans = @($found)
        Stats   = [pscustomobject]$stats
        Total   = [int64](($found | Measure-Object -Property SizeBytes -Sum).Sum)
    }
}

# ----------------------------------------------------------------- skaner ---
# PS 5.1 Get-ChildItem -Recurse junction/symlink ichito kirib ketishi can.
# Bu yorinmchi only haqiqiy foldersto kiradi, reparse pointlarni chetlaydi.
function Get-SafeFiles {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Filter = $null
    )
    $stack = New-Object System.Collections.Stack
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            $files = if ($Filter) {
                @(Get-ChildItem -LiteralPath $dir -Filter $Filter -File -Force -ErrorAction SilentlyContinue)
            } else {
                @(Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction SilentlyContinue)
            }
            foreach ($f in $files) {
                if (($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { $f }
            }
            foreach ($d in @(Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction SilentlyContinue)) {
                if (($d.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { $stack.Push($d.FullName) }
            }
        } catch { }
    }
}

# A category with a Guard is skipped completely while its app is running.
# File locks alone are not enough: browsers and IDEs do not hold every cache
# file open, but deleting those files during a session can still break things.
function Get-RunningProcessNames {
    return @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessName })
}

function Test-CategoryGuard {
    param([string[]]$Guard, [string[]]$ProcessNames)
    if (-not $Guard -or $Guard.Count -eq 0) { return $false }
    foreach ($g in $Guard) {
        if ([string]::IsNullOrWhiteSpace($g)) { continue }
        if ($ProcessNames -contains $g) { return $true }
    }
    return $false
}

function Invoke-Scan {
    param(
        [Parameter(Mandatory)]$Categories,
        [string[]]$Exclude = @(),
        [string[]]$Keep = @(),
        [switch]$CheckInUse
    )

    $now     = Get-Date
    $results = New-Object System.Collections.ArrayList
    $all     = New-Object System.Collections.ArrayList
    $running = @(Get-RunningProcessNames)

    foreach ($cat in $Categories) {
        if (Test-CategoryGuard -Guard $cat.Guard -ProcessNames $running) {
            Write-Log ('Category skipped (app running): ' + $cat.Name)
            [void]$results.Add([pscustomobject]@{
                Toifa = $cat.Name; Izoh = $cat.Note + ' (app running)'; Fayllar = 0
                Hajm = '0 B'; Band = 0; Yosh = 0; Himoyalangan = 0; Saqlangan = 0
                Chetlangan = 0; HajmBytes = 0
            })
            continue
        }
        $selected  = New-Object System.Collections.ArrayList
        $young     = 0
        $busy      = 0
        $protected = 0
        $excluded  = 0
        $kept      = 0
        $size      = [int64]0
        $rx        = $null
        if ($cat.PathMatch) { try { $rx = [regex]::new($cat.PathMatch) } catch { $rx = $null } }

        foreach ($p in $cat.Paths) {
            if ([string]::IsNullOrWhiteSpace($p)) { continue }
            $exists = $false
            try { $exists = Test-Path -LiteralPath $p -ErrorAction Stop } catch { $exists = $false }
            if (-not $exists) { continue }

            $items = @(Get-SafeFiles -Path $p -Filter $cat.Filter)

            foreach ($f in $items) {
                if (Test-Excluded -Path $f.FullName -Exclude $Exclude) { $excluded++; continue }
                if ($rx -and -not $rx.IsMatch($f.FullName)) { continue }
                if (Test-Kept -Path $f.FullName -Keep $Keep) { $kept++; continue }

                $ageHours = ($now - $f.LastWriteTime).TotalHours
                if ($ageHours -lt $cat.MinAgeHours) { $young++; continue }

                if (-not $cat.AllowProtected -and (Test-ProtectedFile -Path $f.FullName)) { $protected++; continue }
                if ($CheckInUse -and (Test-FileInUse -Path $f.FullName)) { $busy++; continue }

                [void]$selected.Add($f)
                $size += $f.Length
            }
        }

        [void]$results.Add([pscustomobject]@{
            Toifa        = $cat.Name
            Izoh         = $cat.Note
            Files      = $selected.Count
            Size         = (Format-Size -Bytes $size)
            Band         = $busy
            Yosh         = $young
            Himoyalangan = $protected
            Saqlangan    = $kept
            Chetlangan   = $excluded
            SizeBytes    = $size
        })

        foreach ($f in $selected) {
            [void]$all.Add([pscustomobject]@{ Category = $cat.Name; File = $f; Guard = $cat.Guard })
        }
    }

    $total = 0
    if ($results.Count -gt 0) {
        $sum = ($results | Measure-Object -Property SizeBytes -Sum).Sum
        if ($null -ne $sum) { $total = [int64]$sum }
    }

    return [pscustomobject]@{
        Summary = @($results)
        Files   = @($all)
        Total   = $total
    }
}

# ------------------------------------------------------------- quarantine ---
function New-QuarantinePath {
    param([string]$OriginalPath, [string]$BaseDir)
    if ($OriginalPath -match '^([A-Za-z]):(.*)$') {
        return (Join-Path $BaseDir ($matches[1] + $matches[2]))
    }
    # UNC or g'alati yo'l: safe, noyob name
    return (Join-Path $BaseDir ('_other\' + [guid]::NewGuid().ToString('N')))
}

function Move-PathFast {
    param([string]$Source, [string]$Destination, [switch]$Directory)
    $srcRoot = ''
    $dstRoot = ''
    try { $srcRoot = [IO.Path]::GetPathRoot($Source) } catch { }
    try { $dstRoot = [IO.Path]::GetPathRoot($Destination) } catch { }

    # Same volume: use a direct rename (very fast)
    if ($srcRoot -and $dstRoot -and $srcRoot.Equals($dstRoot, [StringComparison]::OrdinalIgnoreCase)) {
        try {
            if ($Directory) { [IO.Directory]::Move($Source, $Destination) }
            else            { [IO.File]::Move($Source, $Destination) }
            return
        } catch { }
    }
    # Check for a collision before -Force can overwrite anything
    if (Test-Path -LiteralPath $Destination) {
        throw "Location already exists: $Destination"
    }
    Move-Item -LiteralPath $Source -Destination $Destination -Force -ErrorAction Stop
}

function Invoke-Quarantine {
    param(
        [Parameter(Mandatory)]$ScanResult,
        [Parameter(Mandatory)][string]$SessionDir,
        [switch]$DirectDelete
    )

    $deleted   = 0
    $moved     = 0
    $skipped   = 0
    $warnShown = 0
    $bytes     = [int64]0
    $running   = @(Get-RunningProcessNames)

    $manifest = $null
    $sb = $null
    if (-not $DirectDelete) {
        if (-not (Test-Path -LiteralPath $SessionDir)) { New-Item -ItemType Directory -Path $SessionDir -Force | Out-Null }
        $manifest = Join-Path $SessionDir 'manifest.jsonl'
        $sb = New-Object System.Text.StringBuilder
    }
    $flush = {
        if ($null -ne $sb -and $sb.Length -gt 0) {
            [IO.File]::AppendAllText($manifest, $sb.ToString(), $Utf8NoBom)
            [void]$sb.Clear()
        }
    }

    foreach ($item in $ScanResult.Files) {
        $f = $item.File
        try {
            if (-not (Test-Path -LiteralPath $f.FullName)) { continue }
            # The app may have started after the scan; recheck the guard before deleting.
            if (Test-CategoryGuard -Guard $item.Guard -ProcessNames $running) { $skipped++; continue }
            if (Test-FileInUse -Path $f.FullName) { $skipped++; continue }

            if ($DirectDelete) {
                # Cache is regenerable - there is no reason to keep it.
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                $deleted++
            } else {
                $dest = New-QuarantinePath -OriginalPath $f.FullName -BaseDir $SessionDir
                $destDir = Split-Path -Parent $dest
                if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }

                Move-PathFast -Source $f.FullName -Destination $dest

                $rec = [ordered]@{
                    type           = 'file'
                    originalPath   = $f.FullName
                    quarantinePath = $dest
                    size           = $f.Length
                    category       = $item.Category
                    movedAt        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                }
                [void]$sb.Append(($rec | ConvertTo-Json -Compress)).Append("`n")
                $moved++
                if ($moved % 100 -eq 0) { & $flush }
            }
            $bytes += $f.Length
        } catch {
            $skipped++
            if ($warnShown -lt 5) {
                Write-Log ("  skipped: {0} ({1})" -f $f.FullName, $_.Exception.Message) -Level WARN
                $warnShown++
            }
        }
    }
    & $flush

    if ($skipped -gt $warnShown) {
        Write-Log ("  {0} more files skipped (locked or unreadable)." -f ($skipped - $warnShown)) -Level WARN
    }

    return [pscustomobject]@{
        SessionDir = $SessionDir
        Manifest   = $manifest
        Moved      = $moved
        Deleted    = $deleted
        Skipped    = $skipped
        Bytes      = $bytes
    }
}

function Invoke-OrphanQuarantine {
    param(
        [Parameter(Mandatory)][object[]]$Orphans,
        [Parameter(Mandatory)][string]$SessionDir,
        [string[]]$ProcessPaths = @()
    )

    if (-not (Test-Path -LiteralPath $SessionDir)) { New-Item -ItemType Directory -Path $SessionDir -Force | Out-Null }
    $manifest = Join-Path $SessionDir 'manifest.jsonl'

    $sb      = New-Object System.Text.StringBuilder
    $moved   = 0
    $skipped = 0
    $warnShown = 0
    $bytes   = [int64]0

    foreach ($o in $Orphans) {
        try {
            if (-not (Test-Path -LiteralPath $o.Path)) { continue }
            if (Test-ProcessUsing -Path $o.Path -ProcessPaths $ProcessPaths) { $skipped++; continue }
            if (Test-FolderBusy -Path $o.Path) { $skipped++; continue }

            $dest = New-QuarantinePath -OriginalPath $o.Path -BaseDir $SessionDir
            $destDir = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }

            Move-PathFast -Source $o.Path -Destination $dest -Directory

            $rec = [ordered]@{
                type           = 'dir'
                originalPath   = $o.Path
                quarantinePath = $dest
                size           = $o.SizeBytes
                category       = 'Orphan'
                movedAt        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            }
            [void]$sb.Append(($rec | ConvertTo-Json -Compress)).Append("`n")

            $moved++
            $bytes += [int64]$o.SizeBytes
        } catch {
            $skipped++
            if ($warnShown -lt 5) {
                Write-Log ("  not moved: {0} ({1})" -f $o.Path, $_.Exception.Message) -Level WARN
                $warnShown++
            }
        }
    }

    if ($sb.Length -gt 0) { [IO.File]::AppendAllText($manifest, $sb.ToString(), $Utf8NoBom) }

    if ($skipped -gt $warnShown) {
        Write-Log ("  {0} more folders skipped (locked or unreadable)." -f ($skipped - $warnShown)) -Level WARN
    }

    return [pscustomobject]@{
        SessionDir = $SessionDir
        Moved      = $moved
        Skipped    = $skipped
        Bytes      = $bytes
    }
}

function Invoke-OrphanDelete {
    param(
        [Parameter(Mandatory)][object[]]$Orphans,
        [string[]]$ProcessPaths = @()
    )

    $deleted = 0
    $skipped = 0
    $warnShown = 0
    $bytes = [int64]0

    foreach ($o in $Orphans) {
        try {
            if (-not (Test-Path -LiteralPath $o.Path)) { continue }
            if (Test-ProcessUsing -Path $o.Path -ProcessPaths $ProcessPaths) { $skipped++; continue }
            # Check all files first: if any are locked, do not delete half a folder
            if (Test-FolderBusy -Path $o.Path) { $skipped++; continue }

            Remove-Item -LiteralPath $o.Path -Recurse -Force -ErrorAction Stop
            $deleted++
            $bytes += [int64]$o.SizeBytes
        } catch {
            $skipped++
            if ($warnShown -lt 5) {
                Write-Log ("  not deleted: {0} ({1})" -f $o.Path, $_.Exception.Message) -Level WARN
                $warnShown++
            }
        }
    }
    if ($skipped -gt $warnShown) {
        Write-Log ("  {0} more folders skipped." -f ($skipped - $warnShown)) -Level WARN
    }
    return [pscustomobject]@{ Deleted = $deleted; Skipped = $skipped; Bytes = $bytes }
}

function Invoke-Restore {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$NoLearn
    )

    if (Test-Path -LiteralPath $Path -PathType Container) {
        $manifest = Join-Path $Path 'manifest.jsonl'
    } else {
        $manifest = $Path
    }
    if (-not (Test-Path -LiteralPath $manifest)) { throw "manifest.jsonl not found: $manifest" }

    $ok = 0; $fail = 0
    foreach ($line in [IO.File]::ReadAllLines($manifest, [Text.Encoding]::UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $rec = $line | ConvertFrom-Json
            $src = $rec.quarantinePath
            $dst = $rec.originalPath
            if (-not (Test-Path -LiteralPath $src)) { $fail++; continue }
            $dstDir = Split-Path -Parent $dst
            if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
            if (Test-Path -LiteralPath $dst) { $fail++; continue }

            Move-PathFast -Source $src -Destination $dst -Directory:($rec.type -eq 'dir')
            $ok++

            # Learning: a restored item must never be considered ownerless again
            if (-not $NoLearn) {
                # Save only the restored item. Saving the parent would protect the
                # whole category (for example Temp) forever.
                Add-KeepEntry -Path $dst
            }
        } catch {
            $fail++
        }
    }
    return [pscustomobject]@{ Restored = $ok; Failed = $fail; Manifest = $manifest }
}

function Invoke-Purge {
    param([int]$Days = 14)

    if (-not (Test-Path -LiteralPath $QuarantineDir)) { return @() }
    $limit = (Get-Date).AddDays(-$Days)
    $removed = New-Object System.Collections.ArrayList

    foreach ($dir in @(Get-ChildItem -LiteralPath $QuarantineDir -Directory -ErrorAction SilentlyContinue)) {
        if ($dir.LastWriteTime -ge $limit) { continue }
        try {
            $size = Get-FolderSize -Path $dir.FullName
            Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop
            [void]$removed.Add([pscustomobject]@{ Folder = $dir.Name; Size = $size.Bytes })
        } catch {
            Write-Log ("  not cleaned: {0} ({1})" -f $dir.Name, $_.Exception.Message) -Level WARN
        }
    }
    return @($removed)
}

# --------------------------------------------------------------- self-test ---
if ($SelfTest) {
    Write-Host 'Krot self-test' -ForegroundColor Cyan
    $results = [ordered]@{}

    $results['Format-Size KB']       = (Format-Size -Bytes 1536) -eq '1.5 KB'
    $results['Format-Size MB']       = (Format-Size -Bytes 5MB) -eq '5.0 MB'
    $results['Format-Size GB']       = (Format-Size -Bytes 3GB) -eq '3.00 GB'
    $results['Protected .db']     = (Test-ProtectedFile -Path 'C:\x\data.db') -eq $true
    $results['Protected .exe']    = (Test-ProtectedFile -Path 'C:\x\app.exe') -eq $true
    $results['Plain .tmp']           = (Test-ProtectedFile -Path 'C:\x\cache.tmp') -eq $false
    $results['Exclude works']     = (Test-Excluded -Path 'C:\Users\a\Temp\x' -Exclude @('C:\Users\a\Temp')) -eq $true
    $allCats = @(Get-Categories -TempMinAgeHours 1 -OtherMinAgeDays 7)
    $browserCat = @($allCats | Where-Object { $_.Name -eq 'BrowserCache' })[0]
    $results['Service worker cache protected'] = ($browserCat.PathMatch -notmatch 'CacheStorage|ScriptCache')
    $guardOn  = Test-CategoryGuard -Guard @('fake-app') -ProcessNames @('explorer', 'fake-app')
    $guardOff = Test-CategoryGuard -Guard @('fake-app') -ProcessNames @('explorer')
    $results['Guard blocks running app'] = ($guardOn -eq $true -and $guardOff -eq $false)
    $editorCat = @($allCats | Where-Object { $_.Name -eq 'EditorCache' })[0]
    $results['Editor cache registered'] = ($editorCat.Paths.Count -eq 4 -and $editorCat.Guard -contains 'Code')
    $webCat = @($allCats | Where-Object { $_.Name -eq 'WebViewCache' })[0]
    $results['WebView guard and paths safe'] = ($webCat.Guard -contains 'msedgewebview2' -and $webCat.PathMatch -notmatch 'CacheStorage|ScriptCache')
    $results['Bool: text false']     = (Get-BoolValue 'false' $true) -eq $false
    $results['Bool: text true']      = (Get-BoolValue 'true' $false) -eq $true
    $results['Clamp: negative']       = (Get-ClampedInt -5 1 365 30) -eq 1
    $results['Clamp: text']          = (Get-ClampedInt 'x' 1 365 30) -eq 30

    # Move must not overwrite on collision
    $mvA = Join-Path $env:TEMP ('krot-mv-a-' + [guid]::NewGuid().ToString('N') + '.txt')
    $mvB = Join-Path $env:TEMP ('krot-mv-b-' + [guid]::NewGuid().ToString('N') + '.txt')
    Set-Content -LiteralPath $mvA -Value 'a'
    Set-Content -LiteralPath $mvB -Value 'b'
    $mvOk = $false
    try { Move-PathFast -Source $mvA -Destination $mvB } catch { $mvOk = $true }
    $results['Move: no overwrite'] = $mvOk -and (Test-Path -LiteralPath $mvA) -and (Test-Path -LiteralPath $mvB)
    Remove-Item -LiteralPath $mvA, $mvB -Force -ErrorAction SilentlyContinue
    $results['Quarantine path']      = (New-QuarantinePath -OriginalPath 'C:\Users\a\b.txt' -BaseDir 'D:\q') -eq 'D:\q\C\Users\a\b.txt'
    $results['Token: GitHub Desktop']= (Get-Token 'GitHub Desktop') -eq 'githubdesktop'
    $results['Token: empty']         = (Get-Token '   ') -eq ''
    $results['SafeLeaf: plain']       = (Get-SafeLeaf 'C:\Program Files\Git\') -eq 'Git'
    $results['SafeLeaf: empty']      = (Get-SafeLeaf '') -eq ''
    $results['SafeLeaf: no error']  = ((Get-SafeLeaf '"C:\App\a.exe" /x') -ne $null)

    # locked file test
    $tmpFile = Join-Path $env:TEMP ('krot-st-' + [guid]::NewGuid().ToString('N') + '.tmp')
    Set-Content -Path $tmpFile -Value 'x'
    $results['Unlocked file'] = (Test-FileInUse -Path $tmpFile) -eq $false
    Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue

    # Ownership detection tests
    $set = New-OwnerSet
    [void]$set.Add('githubdesktop')
    [void]$set.Add('notion')
    $results['Owner found']        = (Test-OwnedFolder -Name 'GitHubDesktop' -Index $set) -eq $true
    $results['Owner partial match']     = (Test-OwnedFolder -Name 'notion-updater' -Index $set) -eq $true
    $results['Orphan detected']     = (Test-OwnedFolder -Name 'zzz-old-app' -Index $set) -eq $false
    $results['Short name safe']    = (Test-OwnedFolder -Name 'ab' -Index $set) -eq $true

    # Keep list
    $keepTmp = Join-Path $env:TEMP ('krot-st-keep-' + [guid]::NewGuid().ToString('N') + '.txt')
    Add-KeepEntry -Path 'C:\X\Keep' -KeepFile $keepTmp
    Add-KeepEntry -Path 'C:\X\Keep' -KeepFile $keepTmp
    $keepList = Get-KeepList -KeepFile $keepTmp
    $results['Keep written (no duplicates)'] = ($keepList.Count -eq 1)
    $results['Keep check']            = (Test-Kept -Path 'C:\X\Keep\sub\file.tmp' -Keep $keepList) -eq $true
    Remove-Item -LiteralPath $keepTmp -Force -ErrorAction SilentlyContinue

    # Ownerless folder: full cycle (detect -> quarantine -> restore)
    $box = Join-Path $env:TEMP ('krot-st-' + [guid]::NewGuid().ToString('N'))
    $oldDir = Join-Path $box 'zzz-old-app'
    New-Item -ItemType Directory -Path $oldDir -Force | Out-Null
    Set-Content -Path (Join-Path $oldDir 'data.bin') -Value '0123456789'
    (Get-Item -LiteralPath (Join-Path $oldDir 'data.bin')).LastWriteTime = (Get-Date).AddDays(-400)
    (Get-Item -LiteralPath $oldDir).LastWriteTime = (Get-Date).AddDays(-400)

    $roots = @([pscustomobject]@{ Path = $box; Label = 'Test' })
    $empty = New-OwnerSet

    $scan1 = Invoke-OrphanScan -Index $empty -Roots $roots -MinAgeDays 180 -MinSizeBytes 1
    $results['Orphan folder found'] = ($scan1.Orphans.Count -eq 1 -and $scan1.Orphans[0].Name -eq 'zzz-old-app')

    $ownedSet = New-OwnerSet
    [void]$ownedSet.Add('zzzoldapp')
    $scan2 = Invoke-OrphanScan -Index $ownedSet -Roots $roots -MinAgeDays 180 -MinSizeBytes 1
    $results['Owned folder skipped'] = ($scan2.Orphans.Count -eq 0)

    $results['Confidence level'] = ($scan1.Orphans[0].Confidence -eq 'high')

    $cacheChild = Join-Path $oldDir 'Cache'
    New-Item -ItemType Directory -Path $cacheChild -Force | Out-Null
    $cacheScan = Invoke-OrphanScan -Index $empty -Roots $roots -MinAgeDays 180 -MinSizeBytes 1 -CachePaths @($cacheChild)
    if ($cacheScan.Orphans.Count -ne 0) {
        Write-Host ('  DEBUG cache child: ' + $cacheChild) -ForegroundColor DarkGray
        Write-Host ('  DEBUG orphans: ' + ((@($cacheScan.Orphans | ForEach-Object { $_.Path })) -join ' | ')) -ForegroundColor DarkGray
    }
    $results['Cache folder not duplicated'] = ($cacheScan.Orphans.Count -eq 0)

    $sess = Join-Path $box '_quarantine'
    $q = Invoke-OrphanQuarantine -Orphans $scan1.Orphans -SessionDir $sess -ProcessPaths @()
    $movedOk = ($q.Moved -eq 1) -and (-not (Test-Path -LiteralPath $oldDir)) -and
               (Test-Path -LiteralPath (Join-Path $sess 'manifest.jsonl'))
    $results['Folder moved to quarantine'] = $movedOk

    $r = Invoke-Restore -Path $sess -NoLearn
    $restoreOk = ($r.Restored -eq 1) -and (Test-Path -LiteralPath (Join-Path $oldDir 'data.bin'))
    $results['Folder restored'] = $restoreOk

    $odTest = Invoke-OrphanDelete -Orphans $scan1.Orphans -ProcessPaths @()
    $results['Old orphan deleted directly'] = ($odTest.Deleted -eq 1 -and -not (Test-Path -LiteralPath $oldDir))

    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue

    # cache: direct deletion (never quarantined)
    $delBox = Join-Path $env:TEMP ('krot-st-del-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $delBox -Force | Out-Null
    $delFile = Join-Path $delBox 'old-cache.tmp'
    Set-Content -Path $delFile -Value 'x'
    (Get-Item -LiteralPath $delFile).LastWriteTime = (Get-Date).AddDays(-2)
    $delCat = @([pscustomobject]@{ Name = 'TestRoot'; Paths = @($delBox); MinAgeHours = 1; Filter = $null; PathMatch = $null; Note = 'x' })
    $delScan = Invoke-Scan -Categories $delCat -Exclude @() -Keep @() -CheckInUse:$false
    $qd = Invoke-Quarantine -ScanResult $delScan -SessionDir (Join-Path $delBox '_q') -DirectDelete
    $results['Cache deleted directly'] = ($qd.Deleted -eq 1 -and $qd.Moved -eq 0 -and -not (Test-Path -LiteralPath $delFile))
    Remove-Item -LiteralPath $delBox -Recurse -Force -ErrorAction SilentlyContinue

    $pass = 0
    foreach ($k in $results.Keys) {
        if ($results[$k]) { $pass++; Write-Host ("  OK   {0}" -f $k) -ForegroundColor Green }
        else              { Write-Host ("  FAIL {0}" -f $k) -ForegroundColor Red }
    }
    Write-Host ("Result: {0}/{1}" -f $pass, $results.Count) -ForegroundColor Cyan
    if ($pass -eq $results.Count) { exit 0 } else { exit 1 }
}

# ------------------------------------------------------------------ main ---
$runStart = Get-Date

try {
    Write-Log ('=' * 70)
    Write-Log "Krot v$ScriptVersion | mode: $Mode"
    $script:Status.mode = $Mode
    Write-Status

    $cfg = Read-Config
    Rotate-Logs -Days ([int]$cfg.logRetentionDays)

    # Optional quarantine on another drive: the system drive then truly frees up.
    # Test modes (-ScanRoot/-SelfTest) always use the default folder.
    if (-not $ScanRoot -and -not $SelfTest) {
        $customRoot = [string]$cfg.quarantineRoot
        if (-not [string]::IsNullOrWhiteSpace($customRoot)) {
            $customRoot = [Environment]::ExpandEnvironmentVariables($customRoot)
            if (-not [IO.Path]::IsPathRooted($customRoot)) { $customRoot = Join-Path $Root $customRoot }
            $script:QuarantineDir = $customRoot
        }
    }
    if (-not (Test-Path -LiteralPath $QuarantineDir)) {
        try { New-Item -ItemType Directory -Path $QuarantineDir -Force -ErrorAction Stop | Out-Null }
        catch {
            Write-Log ("Could not create quarantine location ({0}), fell back to default." -f $QuarantineDir) -Level WARN
            $script:QuarantineDir = Join-Path $StateDir 'quarantine'
            if (-not (Test-Path -LiteralPath $QuarantineDir)) { New-Item -ItemType Directory -Path $QuarantineDir -Force | Out-Null }
        }
    }

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { Write-Log "Not an administrator - system folders (Windows\Temp, DeliveryOptimization) are skipped." -Level WARN }

    # ---- purge expired quarantine -------------------------------------------
    if ($Purge) {
        Write-Log ("Cleaning expired quarantine ({0} days)" -f $cfg.quarantineDays)
        $purged = Invoke-Purge -Days ([int]$cfg.quarantineDays)
        if ($purged.Count -eq 0) {
            Write-Log 'No expired quarantine to clean.'
        } else {
            foreach ($p in $purged) { Write-Log ("  deleted: {0} ({1})" -f $p.Folder, (Format-Size -Bytes $p.Size)) }
            $sum = ($purged | Measure-Object -Property Size -Sum).Sum
            Write-Log ("Total freed: {0}" -f (Format-Size -Bytes ([double]$sum)))
            $script:Status.totalBytes = [int64]$sum
        }
        $script:Status.note = "quarantine cleaned: $($purged.Count) sessions"
        exit 0
    }

    # ---- restore -------------------------------------------------------------
    if ($Restore) {
        Write-Log "Restoring from quarantine: $Restore"
        $r = Invoke-Restore -Path $Restore
        Write-Log ("Restored: {0} items, failed: {1}" -f $r.Restored, $r.Failed)
        if ($r.Failed -gt 0) { Write-Log 'Error: a file may already exist at the original location.' -Level WARN }
        $script:Status.note = "restored: $($r.Restored) items"
        if ($r.Failed -gt 0) { $script:Status.error = "failed to restore: $($r.Failed) items" }
        exit 0
    }

    $keep = Get-KeepList
    if ($keep.Count -gt 0) { Write-Log ("Learned (protected) paths: {0}" -f $keep.Count) }

    # ---- categories ----------------------------------------------------------
    if ($ScanRoot) {
        if (-not (Test-Path -LiteralPath $ScanRoot)) { throw "ScanRoot not found: $ScanRoot" }
        $categories = @([pscustomobject]@{
            Name = 'TestRoot'; Paths = @($ScanRoot); MinAgeHours = 1
            Filter = $null; PathMatch = $null; Note = 'Test folder'
        })
        Write-Log "TEST MODE: only $ScanRoot"
    } else {
        $categories = Get-Categories -TempMinAgeHours ([int]$cfg.tempMinAgeHours) -OtherMinAgeDays ([int]$cfg.otherMinAgeDays)
    }

    # Paths already covered by cache categories (do not treat them as orphans)
    $cachePaths = @()
    foreach ($c in $categories) {
        foreach ($p in $c.Paths) { if (-not [string]::IsNullOrWhiteSpace($p)) { $cachePaths += $p } }
    }

    # ---- disk pressure --------------------------------------------------------
    $drive = Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction SilentlyContinue
    $freeBytes = 0
    if ($drive -and $null -ne $drive.Free) { $freeBytes = [double]$drive.Free }
    $threshold = [double]$cfg.minFreeSpaceGB
    Write-Log ("Free space: {0} (threshold: {1} GB)" -f (Format-Size -Bytes $freeBytes), $threshold)

    $effectiveMode = $Mode
    if ($Mode -eq 'auto' -and -not $Force -and $freeBytes -ge ($threshold * 1GB)) {
        Write-Log 'Enough free space - report only.'
        $effectiveMode = 'report'
    }

    # ---- cache skaneri -------------------------------------------------------
    Write-Log 'Scanning cache files...'
    $scan = Invoke-Scan -Categories $categories -Exclude $cfg.exclude -Keep $keep -CheckInUse:($effectiveMode -ne 'report')

    $scan.Summary | Format-Table Toifa, Izoh, Files, Size, Band, Yosh, Himoyalangan, Saqlangan -AutoSize
    Write-Log ("CACHE TOTAL: {0} files, {1}" -f $scan.Files.Count, (Format-Size -Bytes $scan.Total))
    $script:Status.cacheFound = [int]$scan.Files.Count
    $script:Status.cacheBytes = [int64]$scan.Total

    if ($scan.Files.Count -gt 0) {
        Write-Log 'Largest files:'
        $scan.Files |
            Sort-Object { $_.File.Length } -Descending |
            Select-Object -First 10 |
            ForEach-Object {
                $owner = ''
                if ($_.File.Length -gt 20MB) { $owner = Get-FileOwner -Path $_.File.FullName }
                $extra = if ($owner) { "  [$owner]" } else { '' }
                Write-Log ("  {0,10}  {1}{2}" -f (Format-Size -Bytes $_.File.Length), $_.File.FullName, $extra)
            }
    }

    # ---- ownerless folders ----------------------------------------------------
    $orphanScan = $null
    $ownerIndex = $null
    if (-not $ScanRoot) {
        Write-Log 'Checking ownerless folders (registry + Store + processes)...'
        $ownerIndex = Get-OwnerIndex
        Write-Log ("  Ownership index: {0} entries" -f $ownerIndex.Index.Count)

        $orphanScan = Invoke-OrphanScan -Index $ownerIndex.Index -ProcessPaths $ownerIndex.ProcessPaths -Keep $keep `
            -CachePaths $cachePaths `
            -MinAgeDays ([int]$cfg.orphanMinAgeDays) -MinSizeBytes ([int64]([double]$cfg.orphanMinSizeMB * 1MB))

        $st = $orphanScan.Stats
        Write-Log ("  Checked: {0} | owned: {1} | system: {2} | cache: {3} | recent: {4} | in use: {5} | small: {6} | ORPHAN: {7}" -f `
            $st.checked, $st.owned, $st.system, $st.cache, $st.recent, $st.inUse, $st.small, $orphanScan.Orphans.Count)

        if ($orphanScan.Orphans.Count -gt 0) {
            $orphanScan.Orphans |
                Sort-Object SizeBytes -Descending |
                Format-Table Name, Location, Size, Files, AgeDays, Confidence -AutoSize
            foreach ($o in $orphanScan.Orphans) {
                Write-Log ("  ORPHAN  {0,10}  {1,4} days  last activity: {4:yyyy-MM-dd}  confidence: {2}  {3}" -f $o.Size, $o.AgeDays, $o.Confidence, $o.Path, $o.LastActivity)
            }
            Write-Log ("ORPHAN TOTAL: {0} folders, {1}" -f $orphanScan.Orphans.Count, (Format-Size -Bytes $orphanScan.Total))
        } else {
            Write-Log 'No ownerless folders found.'
        }
        $script:Status.orphansFound = [int]$orphanScan.Orphans.Count
    }

    $grandTotal = [int64]$scan.Total
    if ($orphanScan) { $grandTotal += [int64]$orphanScan.Total }

    # ---- report -------------------------------------------------------------
    if ($effectiveMode -eq 'report') {
        Write-Log 'Report mode: nothing changed.'
        Write-Host ''
        Write-Host ("Cache:            {0} files, {1}" -f $scan.Files.Count, (Format-Size -Bytes $scan.Total)) -ForegroundColor Cyan
        if ($orphanScan) {
            Write-Host ("Orphan folders:   {0} folders, {1}" -f $orphanScan.Orphans.Count, (Format-Size -Bytes $orphanScan.Total)) -ForegroundColor Cyan
        }
        Write-Host ("TOTAL CAN FREE: {0}" -f (Format-Size -Bytes $grandTotal)) -ForegroundColor Green
        $script:Status.totalBytes = [int64]$grandTotal
        $script:Status.note = 'report only'
        Write-Host ''
        Write-Host "Delete cache:     krot.ps1 -Mode quarantine                 (cache is deleted directly)" -ForegroundColor DarkGray
        Write-Host "With orphans:     krot.ps1 -Mode quarantine -IncludeOrphans  (old deleted, recent quarantined)" -ForegroundColor DarkGray
        exit 0
    }

    # ---- cache directly; ownerless: old deleted, recent quarantined ----------
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $sessionDir = Join-Path $QuarantineDir $stamp
    if (Test-Path -LiteralPath $sessionDir) { $sessionDir = Join-Path $QuarantineDir ($stamp + '-' + $PID) }
    $directCache = (Get-BoolValue -Value $cfg.deleteCacheDirectly -Default $true) -and (-not $ScanRoot)

    $q = Invoke-Quarantine -ScanResult $scan -SessionDir $sessionDir -DirectDelete:$directCache
    $cacheVerb = if ($directCache) { "deleted" } else { "moved" }
    $cacheCount = $q.Deleted + $q.Moved
    $script:Status.cacheDeleted = [int]$q.Deleted
    $script:Status.cacheMoved   = [int]$q.Moved
    $script:Status.cacheSkipped = [int]$q.Skipped
    Write-Log ("Cache: {0} {1} items, skipped {2}, {3}" -f $cacheVerb, $cacheCount, $q.Skipped, (Format-Size -Bytes $q.Bytes))

    # Age split: last activity older than the configured limit means delete.
    $orphanDeleteDays = [int]$cfg.orphanDeleteDays
    $toDelete = @()
    $toHold   = @()
    if ($orphanScan -and $orphanScan.Orphans.Count -gt 0) {
        foreach ($o in $orphanScan.Orphans) {
            if ($o.AgeDays -ge $orphanDeleteDays) { $toDelete += $o } else { $toHold += $o }
        }
    }

    $od = $null
    if ($IncludeOrphans -and $toDelete.Count -gt 0) {
        $od = Invoke-OrphanDelete -Orphans $toDelete -ProcessPaths $ownerIndex.ProcessPaths
        $script:Status.orphansDeleted  = [int]$od.Deleted
        $script:Status.orphansSkipped += [int]$od.Skipped
        $script:Status.orphansBytes   += [int64]$od.Bytes
        Write-Log ("Orphans (old): deleted {0} folders, skipped {1}, {2}" -f $od.Deleted, $od.Skipped, (Format-Size -Bytes $od.Bytes))
    }

    $qo = $null
    if ($IncludeOrphans -and $toHold.Count -gt 0) {
        if ($directCache) { Write-Log "Quarantine: $sessionDir" }
        $qo = Invoke-OrphanQuarantine -Orphans $toHold -SessionDir $sessionDir -ProcessPaths $ownerIndex.ProcessPaths
        $script:Status.orphansMoved    = [int]$qo.Moved
        $script:Status.orphansSkipped += [int]$qo.Skipped
        $script:Status.orphansBytes   += [int64]$qo.Bytes
        Write-Log ("Orphans (recent): quarantined {0} folders, skipped {1}, {2}" -f $qo.Moved, $qo.Skipped, (Format-Size -Bytes $qo.Bytes))
    } elseif ($orphanScan -and $orphanScan.Orphans.Count -gt 0 -and -not $IncludeOrphans) {
        Write-Log ("Orphans untouched (safety): {0}. Enable with -IncludeOrphans" -f $orphanScan.Orphans.Count) -Level WARN
    }

    $totalFreed = [int64]$q.Bytes
    if ($od) { $totalFreed += [int64]$od.Bytes }
    if ($qo) { $totalFreed += [int64]$qo.Bytes }
    $script:Status.totalBytes = [int64]$totalFreed
    Write-Log ("TOTAL FREED: {0}" -f (Format-Size -Bytes $totalFreed))

    $orphanMoved = 0
    $orphanDeleted = 0
    if ($qo) { $orphanMoved = [int]$qo.Moved }
    if ($od) { $orphanDeleted = [int]$od.Deleted }
    if ($cacheCount -eq 0 -and $orphanMoved -eq 0 -and $orphanDeleted -eq 0) {
        Write-Log 'Nothing done (everything locked or too recent).'
        try { Remove-Item -LiteralPath $sessionDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    } elseif ($q.Moved -gt 0 -or $orphanMoved -gt 0) {
        Write-Log ("Restore (quarantined): krot.ps1 -Restore `"{0}`"" -f $sessionDir)
        Write-Log ("After {0} days they are permanently deleted: krot.ps1 -Purge" -f $cfg.quarantineDays)
    } else {
        Write-Log "Cache and old orphan folders deleted - no restore needed."
    }
}
catch {
    Write-Log ("ERROR: {0}" -f $_.Exception.Message) -Level ERROR
    Write-Log ("Stack: {0}" -f $_.ScriptStackTrace) -Level ERROR
    $script:Status.status = 'error'
    $script:Status.error  = $_.Exception.Message
    exit 1
}
finally {
    $script:Status.finished = (Get-Date).ToString('o')
    $script:Status.durationSec = [int](((Get-Date) - $runStart).TotalSeconds)
    if ($script:Status.status -eq 'running') { $script:Status.status = 'ok' }
    Write-Status
    Write-Log ("Finished. Duration: {0:N0} seconds." -f $script:Status.durationSec)
}
