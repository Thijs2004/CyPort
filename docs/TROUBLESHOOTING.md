# Troubleshooting

## Common symptoms

- **Crashes right at launch / before the start screen:** check the entitlements of the installed app
  (`codesign -d --entitlements - build/Payload/Cyberpunk2077.app`) – *Increased Memory Limit* must be there (free Apple ID: see [signing with a free Apple Account](INSTALL.md#free-apple-account)).
- **LiveContainer: `Symbol not found: _AUGraphAddNode … Expected in: CoreHaptics`:** the IPA was built with an older CyPort;
  rebuild it with this version and add it to LiveContainer again.
- **Killed after a while (no crash log):** iOS may have terminated the app under memory pressure. Verify the entitlement and try a lower resolution or Lighter textures.
- **"Corrupt settings" message:** can appear once after updating from an old CyPort build (they rewrote the settings file in a format
  the game rejects). Set your settings again; from then on they are kept.
- **Low FPS after some minutes:** Check for thermal throttling (log line `thermal HOT`). Start with the [30 FPS settings](PLAYING.md#performance) and let the phone cool before comparing again.
- **The game shows FSR 3.1 although you chose MetalFX:** in the Mac build the upscaler's stored names don't match its menu
  labels (stored `FSR2` = MetalFX, stored `MetalFX` = FSR 3.1). Earlier CyPort builds wrote the wrong one; this one corrects it once
  on start. Pick MetalFX in the game's menu and it stays.
- **Cloud saves:** CyPort's log lines start with `cloud:`. Replaced phone saves are in `saves-backup-<date>` next to the saves folder.
- **Phantom Liberty doesn't show up (Steam / App Store copy):** fixed in 1.8 - CyPort adds the GOG description file the
  game program needs and answers the DLC check itself. `archive/Mac/ep1` must be in the game folder (the in-app Steam
  download now includes it).
- **Mouse stops at the screen edges inside LiveContainer:** fixed in 1.8 (no tweak needed any more).
- **Killed after long sessions with mods:** the log shows `memory: close to iOS's limit` with a breakdown; try without
  big texture mods, and Memory headroom + Lighter textures.
- **Game data rejected:** confirm that the files are from the Mac build and match the executable packaged in your IPA. See [supported Mac game builds](COMPATIBILITY.md#mac-game-builds).

## What to include in a bug report

- CyPort tag or commit, device model, and iOS / iPadOS version.
- Game storefront and exact Mac game build, signing method, and whether you used LiveContainer.
- Steps to reproduce, what you expected, and what actually happened.
- Relevant lines from `macshim.log` or `game_output.log` under **Files → On My iPhone / iPad → CyPort**. Review them for private paths and account details before sharing. Do not upload game files, saves, credentials, or provisioning profiles.

Search [upstream issues](https://github.com/Thijs2004/CyPort/issues) for the same symptoms before opening a new report.
