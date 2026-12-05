# Save-loading regression (experimental fork)

Reported symptom: importing save slots completes, but the in-game Load Game menu is empty under LiveContainer with Cyberpunk 2.5. Local saves must be usable independently of cloud synchronization. The root cause has not been established.

## Acceptance checks

- Back up all existing saves before testing; use a separate LiveContainer instance or a disposable copy of the save directory.
- With cloud synchronization signed out, create a save in a new game, return to the menu, load the save, quit cleanly and repeat after restart.
- Import one known-good complete save slot from a matching game version and DLC installation; verify that it appears and loads.
- Check both direct sideload and LiveContainer, and check that the existing external game-data folder option still uses the local writable save directory.
- Inspect diagnostic logs for directory enumeration and file access errors without logging save contents or credentials.
- Verify existing save backups and cloud synchronization behavior are unchanged before enabling cloud sync again.

An on-device pass is required before describing the regression as fixed. Do not distribute game files or overwrite a user's original installation.

## Experimental source build

- Rebuild the shim from source on macOS with Xcode and your own licensed Mac game. The default of this fork is now `REBUILD_SHIM=1`; opting out uses the original upstream binary and excludes these changes.
- Local imports stage and check the copied save before replacing the active slot, and preserve older backups. Metadata and payload header observations are diagnostic warnings, not a guarantee that the game will load the slot.
- `macshim.log` now includes `save audit:` before PLAY and `save fs:` entries for the actual hooked filesystem calls (success/failure and errno). Mutable save paths no longer reuse stale case-resolution cache entries. No save payload or metadata is rewritten and no authentication behavior is changed.
- Run the host-side checks with `swiftc shim/SaveSlotAudit.swift tools/tests/SaveSlotAuditTests.swift -o /tmp/cyport-save-audit && /tmp/cyport-save-audit`.
- The iOS build and in-game load behavior still need verification on device. An empty Load Game menu with passing audits requires further investigation of the engine's save enumeration and validation.
