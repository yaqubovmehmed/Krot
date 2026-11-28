# Security policy

## Scope

Krot runs with normal user rights. It does not request elevation, does not contact the network, does not install a service, a Run key, or a scheduled task, and never executes downloaded code.

## Protections built into the code

- Only fixed, known cache locations are scanned. A user-supplied `-ScanRoot` is limited to tests.
- Deletion candidates pass age, in-use, protected-extension, keep-list, reparse-point, and ownership checks.
- Data and program files are never deleted, with the single exception of `thumbcache_*.db`.
- Folder scans do not follow junctions or symlinks.
- Destination collisions abort quarantine moves; nothing is ever overwritten.
- Every run writes `status.json` so the tray and launcher can report the real result.
- Each PowerShell file uses `UTF-8 with BOM`; each `.cmd` uses CRLF.

## Supply-chain protections

- Releases are built from reviewed source in this repository by a GitHub Actions workflow that runs `tools/verify.ps1` on every push and pull request.
- Every release ZIP contains `SHA256SUMS.txt`. Run `tools/Verify.cmd` before installing to confirm that no file was modified after the build.
- `tools/verify.ps1` rejects parse errors, hash mismatches, personal paths, and forbidden patterns such as remote downloads, `Invoke-Expression`, encoded commands, autostart registry writes, or scheduled-task creation.
- The verification tool itself is excluded from the pattern scan because it must contain those pattern strings in order to detect them.

These checks do not change cleanup behavior; they only validate the package.

## Reporting a vulnerability

Open a private security advisory in this repository, or contact the maintainer through GitHub. Include the affected version, a reproduction, and the impact. Please do not publish exploit details before a fix is available.

## Supported versions

Only the latest release receives fixes.
