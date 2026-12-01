# Krot

[![security](https://github.com/yaqubovmehmed/Krot/actions/workflows/security.yml/badge.svg)](https://github.com/yaqubovmehmed/Krot/actions/workflows/security.yml)
[![Release](https://img.shields.io/github/v/release/yaqubovmehmed/Krot)](https://github.com/yaqubovmehmed/Krot/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

A safe, manual Windows cache cleaner with a mole tray icon. No autostart, no scheduled task, no administrator rights, no network access.

## Install

1. Download `krot-v1.0.3.zip` from Releases.
2. Extract it anywhere.
3. Double-click **Install.cmd**.

A **Krot** icon appears on the desktop. Double-click it to start a hidden cleanup. A notification reports the start and the result.

Installation copies files to `%LOCALAPPDATA%\krot` (your user profile on the system drive) and creates desktop and Start menu shortcuts. It does not add a Run key or a scheduled task.

## What it cleans

| Category | Location | Minimum age |
|---|---|---|
| User temp | `%TEMP%` | 1 hour |
| System temp | `C:\Windows\Temp` | 1 hour, admin only |
| Crash dumps | `%LOCALAPPDATA%\CrashDumps` | 1 hour |
| Windows error reports | `%LOCALAPPDATA%\Microsoft\Windows\WER` | 7 days |
| Delivery optimization cache | `SoftwareDistribution\DeliveryOptimization` | 1 hour, admin only |
| Windows Update downloads | `SoftwareDistribution\Download` | 7 days, admin only |
| Thumbnail cache | `thumbcache_*.db` | 1 hour |
| DirectX shader cache | `%LOCALAPPDATA%\D3DSCache` | 1 hour |
| Browser caches | Chrome, Edge, Brave, Vivaldi, Opera cache folders only | 1 hour |
| Developer caches | pip, npm, Yarn, pnpm caches | 7 days |
| Store app temp | `Packages\...\LocalCache\Temp`, `INetCache`, `CrashDumps`, `TempState` | 7 days |

Cache is **deleted directly** and never copied to quarantine. Optionally, ownerless AppData folders older than 30 days and larger than 10 MB can be processed with `-IncludeOrphans`.

It never touches data files (`.db`, `.json`, `.pst`, `.docx`, `.pdf`, and others), program files (`.exe`, `.dll`, `.msi`, `.lnk`), locked files, junctions or symlinks, protected paths from `keep.txt`, or folders whose names match a known installed application. Exception: `thumbcache_*.db` is deleted because Windows recreates it.

## Manual commands

Run from `%LOCALAPPDATA%\krot`:

```powershell
powershell -File krot.ps1 -Mode report                    # only measure
powershell -File krot.ps1 -Mode quarantine -IncludeOrphans # clean
powershell -File krot.ps1 -Restore                        # restore quarantined items
powershell -File krot.ps1 -Purge                          # delete expired quarantine
powershell -File krot.ps1 -SelfTest                       # 37 internal tests
```

The Start menu has a **Krot Tray** shortcut: a background icon; double-click starts the cleanup.

## Configuration

`%LOCALAPPDATA%\krot\config.json`:

| Key | Default | Meaning |
|---|---|---|
| `minFreeSpaceGB` | 15 | Below this, `-Mode auto` cleans; otherwise only reports |
| `tempMinAgeHours` | 1 | Minimum age for temp files |
| `otherMinAgeDays` | 7 | Minimum age for other caches |
| `orphanMinAgeDays` | 30 | Minimum age for orphan candidates |
| `orphanMinSizeMB` | 10 | Minimum size for orphan candidates |
| `orphanDeleteDays` | 30 | Orphans older than this are deleted directly |
| `quarantineDays` | 14 | Quarantine retention |
| `logRetentionDays` | 30 | Log retention |
| `quarantineRoot` | `""` | Empty means `%LOCALAPPDATA%\krot\quarantine` |
| `deleteCacheDirectly` | true | Cache is deleted, not quarantined |
| `exclude` | `[]` | Extra paths to skip |

The default quarantine location is on the system drive. Set `quarantineRoot` to another drive if you want quarantined orphans to free space on the system drive.

## Security

See [SECURITY.md](SECURITY.md). Run `tools\Verify.cmd` after download to check hashes, scan for unsafe patterns, and run the internal tests.

## Uninstall

Double-click **Uninstall.cmd**. Shortcuts and program files are removed; logs and quarantine are kept.

## License

MIT
