# Contributing

Thanks for helping improve Krot.

## Before you start

- Keep the code ASCII-only. All user-facing text must be in English.
- Never add personal paths, usernames, machine names, or customer data.
- Do not add autostart, scheduled tasks, network calls, or remote code execution.
- Any new deletion target must be regenerable and must pass the existing age, in-use, ownership, reparse-point, and protected-extension checks.

## Local checks

From the repository root:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\verify.ps1
```

This checks PowerShell syntax, SHA256 hashes, forbidden patterns, privacy, and runs the 34 internal tests. It never touches real user files.

To rebuild the release ZIP:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\build.ps1
```

The build normalizes encoding (`UTF-8 with BOM` for `.ps1`, CRLF for `.cmd`), regenerates `SHA256SUMS.txt`, verifies everything, and writes `dist\krot-vX.Y.Z.zip`.

## Pull requests

1. Create a branch from `main`.
2. Make a focused change.
3. Run `tools\verify.ps1`.
4. Update `CHANGELOG.md` if behavior changes.
5. Open a pull request describing the risk and the test result.

CI runs the same verification on every push and pull request. A red security check must be fixed before merge.

## Reporting security issues

See [SECURITY.md](SECURITY.md). Please do not open a public issue for vulnerabilities.
