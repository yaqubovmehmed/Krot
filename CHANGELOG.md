# Changelog

## v1.0.3

- Fixed a race in the process guard: the guard is now rechecked immediately before deletion, not only at scan start. An app started during the scan can no longer lose its cache.
- No change to the cache list or test count.

## v1.0.2

- Expanded cache categories: VS Code (`Cache`, `CachedData`, `Code Cache`, `GPUCache`), Firefox/Thunderbird `cache2`, Edge WebView2, Discord/Slack/Teams, NVIDIA/AMD shader caches, Go/Cargo/Gradle caches, and `iconcache_*.db`.
- Added a process guard: a category is skipped completely while its app is running. This prevents a repeat of the browser service-worker issue, where files were removed during an active session.
- Added three regression tests for the guard and the new categories. Internal test count is now 37.

## v1.0.1

- Fixed browser cache cleanup: Chrome/Edge `Service Worker\CacheStorage` and `ScriptCache` are no longer deleted. Deleting them could temporarily break websites, PWAs and browser extensions.
- Added a regression test that rejects those paths in the browser-cache filter.
- Updated internal test count to 34.

## v1.0.0

- First public release of Krot.
- English interface: start and result notifications, logs, reports, and internal tests.
- Desktop shortcut is created by `Install.cmd`; no autostart and no scheduled task.
- Cache is deleted directly. Ownerless folders older than 30 days are deleted; younger ones are quarantined only when enabled.
- Added offline verification: SHA256 hashes, forbidden-pattern scan, privacy scan, and 33 internal tests.
- Added GitHub Actions security workflow and `SECURITY.md`.
