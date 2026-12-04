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
