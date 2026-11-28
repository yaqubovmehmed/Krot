# Changelog

## v1.0.0

- First public release of Krot.
- English interface: start and result notifications, logs, reports, and internal tests.
- Desktop shortcut is created by `Install.cmd`; no autostart and no scheduled task.
- Cache is deleted directly. Ownerless folders older than 30 days are deleted; younger ones are quarantined only when enabled.
- Added offline verification: SHA256 hashes, forbidden-pattern scan, privacy scan, and 33 internal tests.
- Added GitHub Actions security workflow and `SECURITY.md`.
