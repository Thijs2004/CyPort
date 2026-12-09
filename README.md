<p align="center"><img src="app/icons/AppIcon1024.png" width="160" alt="CyPort icon"></p>

<h1 align="center">CyPort</h1>
<p align="center"><b>Run your own copy of Cyberpunk 2077 for Mac natively on iPhone and iPad.</b><br>
No emulation, no streaming: the Apple Silicon Mac build runs directly on iOS / iPadOS.</p>

> **CyPort contains no game files.** You need your own legally bought copy of *Cyberpunk 2077* for Mac (GOG 2.3.1, 2.5 or 2.51).
> The app is built on your Mac from that copy. CyPort is an independent fan project and is **not affiliated with or endorsed by
> CD PROJEKT RED**. *Cyberpunk 2077* is a trademark of CD PROJEKT S.A.

<p align="center"><a href="https://ko-fi.com/thijs2004"><img src="https://ko-fi.com/img/githubbutton_sm.svg" alt="Support me on Ko-fi"></a><br>
<sub>CyPort is free. If you enjoy it and want to say thanks, you can leave a tip on Ko-fi – completely optional.</sub></p>

---

## Status

| | |
|---|---|
| Cyberpunk **2.3.1, 2.5 and 2.51** (GOG Mac; Steam Mac data works too) – one app, it picks the version that fits your game files | ✅ 2.51 new in 1.7 |
| Update your game to a newer version from the start screen (only the changed files are downloaded) | ✅ new |
| Boots, main menu, user agreement, settings | ✅ works |
| Gameplay (loading saves, driving, combat) | ✅ works |
| On-screen controls (virtual gamepad + touch-as-mouse in menus) | ✅ works, now with a layout editor (✎) |
| Import your own saves from a Mac or PC | ✅ new |
| Free Apple ID (SideStore + GetMoreRam) | ✅ v1.4.1: no more crash at launch without extended virtual addressing (tested with a simulated free-account address space); reports welcome |
| Bluetooth / MFi controllers (Xbox, DualSense, DualShock 4) | ✅ works, on-screen pad hides automatically |
| Resolution picker up to native (2868 × 1320 on iPhone 16 Pro Max) | ✅ works |
| AirPlay screen mirroring / USB-C → HDMI to a TV (game on the TV, phone as controller) | ✅ new |
| iPhone Duo: both screens at their real size (no zoomed 16:9 window), fold / unfold while playing, upright or sideways | ✅ new |
| Performance | ⚠️ ~30 FPS in the open world at 1434 × 660 with low settings + MetalFX on an iPhone 16 Pro Max (more indoors); v1.2 keeps the phone cooler for longer, but it still throttles in long sessions – see [Performance tips](#performance-tips) |
| Cloud saves (GOG, Steam, Epic) – carry on where you left off on your PC/Mac and back | 🧪 new: GOG download tested, sending and Steam/Epic untested |
| Download the game data in the app (Steam, GOG, Epic account) | 🧪 new: untested with signed-in accounts |
| Online features (GOG Galaxy achievements, crash upload) | ❌ offline only (stubbed) |

Tested on: **iPhone 16 Pro Max (A18 Pro, 8 GB), iOS 27.0.1**, built with Xcode 27; **iPhone Duo (12 GB), iOS 27.1**, built with Xcode 27.1.
The build stamps the game with the iOS SDK of the Xcode it's built with, and at least **27.1**: an iPhone Duo only shows an app full screen when it says it was built with the iOS 27.1 SDK (27.0 leaves a black bar at the side), so builds made with Xcode 27.0 are stamped 27.1 too.

---

## Requirements

### Device
| | Minimum | Notes |
|---|---|---|
| **OS** | **iOS / iPadOS 18.0** or later | |
| **Chip** | **Apple A17 Pro / A18 / A18 Pro** or newer, or **M1** or newer (iPad) | Needs the newer Apple GPU families the Mac build targets |
| **RAM** | **8 GB** | The game uses ~5–5.5 GB in gameplay. 6 GB devices will be killed by iOS (out of memory). |
| **Free storage** | **~66 GB** | The game data (~61–65 GB) is copied into the app |
| **Port (optional)** | USB-C | Only to import the game from an external SSD (fast with USB 3: iPhone 15 Pro and newer, iPad Pro/Air) |

**Should work** (8 GB RAM, recent GPU): iPhone 15 Pro / Pro Max, iPhone 16 / 16 Plus / 16e / 16 Pro / 16 Pro Max, iPhone 17 series,
iPad Pro (M1 or newer), iPad Air (M1 or newer), iPad mini (A17 Pro).
**Tested:** iPhone 16 Pro Max only. iPad is supported by the app (landscape, iPad icon sizes, touch + controller) but **untested** –
M-series iPads have more RAM and better cooling and should run it as well or better.

**Won't work:** devices with 6 GB RAM or less (e.g. iPhone 15 / 15 Plus, iPhone 14 and older), iOS 17 or older.

### To build it
- A **Mac** with **Xcode 16 or newer** (Xcode 27 tested) and Python 3.
- **Cyberpunk 2077 for Mac from GOG, version 2.3.1, 2.5 or 2.51**, downloaded on that Mac (the `Cyberpunk 2077` folder with `Cyberpunk2077.app`, `archive`, `engine`, `r6`).
  - **Steam version 2.5.0** (Mac): launches and plays (tested on an iPhone Duo, game data copied over USB). The mouse gate
    address is picked per build, and the build check now fails if the game needs an AppKit symbol the shim doesn't provide.
  - Epic / Mac App Store copies: **untested**. The game data is probably the same for the same version, but CyPort's patches
    target the GOG 2.3.1 and Steam 2.5.0 executables, the Epic build uses its own account system, and the App Store binary is encrypted.
    A newer game version will need updated patches.
- An **Apple account to sign it with**:
  - **Paid Apple Developer account** ($99/year) – recommended: gives both *Increased Memory Limit* and *Extended Virtual Address Space*.
  - **Free Apple ID** with SideStore (LiveContainer *maybe* – untested) – works with **GetMoreRam** for the memory limit (see [Free Apple ID](#free-apple-id-sidestore--livecontainer)).
    Extended virtual addressing is paid-only; without it CyPort packs the engine's memory pools into the normal address space
    (**experimental**). The increased memory limit is **required** either way – the game uses ~5 GB.

---

## Install

1. **Developer portal** (developer.apple.com → Certificates, Identifiers & Profiles):
   create an App ID (e.g. `com.yourname.cyport`) with the capabilities **Extended Virtual Address Space** and
   **Increased Memory Limit**, register your device, and download a *development* provisioning profile for it.
2. **Build** on the Mac:
   ```bash
   git clone https://github.com/Thijs2004/CyPort && cd CyPort
   REBUILD_SHIM=1 \
   GAME_APP="/path/to/Cyberpunk 2077/Cyberpunk2077.app" \
   BUNDLE_ID=com.yourname.cyport \
   PROFILE=~/Downloads/CyPort.mobileprovision \
   SIGN_ID="Apple Development: Your Name (TEAMID)" \
   DEVICE=<udid from: xcrun devicectl list devices> \
   ./build.sh
   ```
   This writes `build/CyPort.ipa` and installs it on the connected device (`DEVICE=`).
   Without `SIGN_ID` you get `build/CyPort-unsigned.ipa` for SideStore / AltStore / Sideloadly / LiveContainer (see *Free Apple ID* below).
   Or double-click **`Build CyPort.command`** and drag your `Cyberpunk2077.app` into the window (then sign the IPA yourself).
3. **Import the game data** on the device: open CyPort → **Import game…** → pick your `Cyberpunk 2077` folder
   (e.g. on a USB-C SSD, or in iCloud/Files). It is copied into the app (~65 GB, a few minutes over USB 3; the import can be resumed).
   Alternatively copy the folder with the Files app to *On My iPhone → CyPort → Cyberpunk 2077*, or tap
   **Download from Steam, GOG or Epic…**, sign in with the account that owns the game and let CyPort download the game data
   (only the data folders; the program itself always comes from your build).
4. Open CyPort, pick a resolution, press **PLAY**.

### Free Apple ID (SideStore / LiveContainer)
A free account can't turn on *Increased Memory Limit* by itself, and SideStore never adds it for free accounts.
[GetMoreRam](https://github.com/hugeBlack/GetMoreRam) switches it on for an App ID; SideStore then signs the app with it, because
`CyPort-unsigned.ipa` asks for it (`app/entitlements-sideload.plist`). Build the IPA without `SIGN_ID` (step 2), then:

**SideStore**
1. Install `CyPort-unsigned.ipa` with SideStore (this creates its App ID on your account).
2. Install GetMoreRam, sign in with the **same** Apple ID → refresh App IDs → pick CyPort's App ID → **Add Increased Memory Limit**.
3. Back in SideStore: **reinstall** CyPort (or refresh it), so it fetches a new profile that has the capability.

**LiveContainer** *(maybe – not tested yet; reports welcome)*
The game runs *inside* LiveContainer's process, so LiveContainer itself needs the capability (it already asks for it):
1. In GetMoreRam pick **LiveContainer's** App ID (with SideStore's built-in LiveContainer: that one) → **Add Increased Memory Limit**.
2. Refresh/reinstall LiveContainer in SideStore.
3. Add `CyPort-unsigned.ipa` in LiveContainer and launch it.

Check that it took: CyPort's log (`Documents/macshim.log`) has an `address space:` line at the start, and the game must not be killed
while loading. If it is killed with no crash log, the memory limit is still the default one – repeat steps 2–3.

---

## Using it

### Start screen
- **Resolution** – the size the game renders and outputs at: 717 × 330 … 2868 × 1320 (native) on an iPhone 16 Pro Max.
  1434 × 660 is a good start; the higher ones are marked because they make the phone hot quickly. All other graphics options,
  including the frame rate (VSync / Maximum FPS), are set in the game's own **Settings** menu and are kept between launches.
- **Performance overlay** – Off / FPS / Detailed (FPS, frame time, CPU, RAM; *Detailed* also turns on Apple's Metal HUD).
  The system Metal HUD (Settings → Developer → Graphics HUD) is independent of this.
- **Smooth frame pacing** (on by default) – when the phone can't keep up with the game's frame cap, frames alternate between
  17 and 25 ms and the game feels choppy even at a good FPS. CyPort then holds the highest *even* rate it really keeps up with –
  120, 60, 40 or 30 FPS, never above the game's own setting – and now and then tries the next step up. The FPS overlay shows
  `actual/target`.
- **Low-latency input** (off by default) – the game reads your input only when at most one frame is still on the GPU, so controls
  react about a frame sooner. Costs a few FPS when the GPU is the limit.
- **Look sensitivity** – how fast swiping turns the camera (0.25× – 4×).
- **Cloud saves** – pick the store you play on (**GOG**, **Steam** or **Epic**) and sign in. Every time CyPort opens it brings the
  phone and that store's cloud in step, per save slot: the side that changed since the last sync wins (both changed: the newer one).
  Saves you make on the phone go up while you play, so the game on your PC/Mac continues from them. A replaced phone save is moved
  to `saves-backup-<date>` first, and before the first upload to a store the whole cloud is copied to the phone. Optional – without
  signing in everything stays on the phone. With GOG, the game's own CD PROJEKT RED cloud sign-in is set up as well.
- **Import saves…** (under Cloud saves) – pick save folders in Files: one slot (`ManualSave-3`) or the folder that holds them
  (Mac: `~/Library/Application Support/CD Projekt Red/Cyberpunk 2077/saves`, PC: `Saved Games/CD Projekt Red/Cyberpunk 2077`).
  A phone save with the same name is moved to `saves-backup-<date>` first.
- When you change a setting in-game that needs a restart, CyPort offers to quit; just open it again.
- First launch uses the lowest graphics settings. With smooth frame pacing on (the default) it also sets VSync and Maximum FPS
  to Off, so smooth pacing picks the frame rate; after that, whatever you set in the game is kept.

### Controls
- **On-screen gamepad** (Xbox layout): left stick (fixed, or touch anywhere on the left half), **swipe on the right half to look**,
  A / B / X / Y, LB / LT / RB / RT, L3 / R3, d-pad, View / Menu, plus Esc / Space / Enter keys. 🎮 hides/shows the pad.
  On an iPhone Duo the layout adapts to each screen: two thumb clusters low on each side (stick with LT · LB · L3 above it;
  X/Y/B/A with R3 · RB · RT above it), the d-pad and keys along the top, clear of the minimap, quick items, prompts, the
  camera and the status pill (`shim/PadLayout.c`, checked by `tools/test_pad_layout.sh`).
- **Layout editor:** tap **✎** (top centre) during play. Drag any button or the move stick; **− / +** resize the one you
  picked, **↺** goes back to the default layout, **✓** saves. Saved per screen size, so a folded and an unfolded Duo each
  keep their own.
- **iPhone Duo:** the game fills whichever screen you play on. Folding or unfolding mid-game keeps the game's resolution
  and scales the picture to the new screen (thin black bars where the shapes differ). Held upright (folded or
  unfolded), the picture goes to the top and the controller to the space below it; the start screen turns upright too
  (options under the title, PLAY at the bottom). The resolution list on the start screen follows the
  screen CyPort was opened on.
- **Menus:** tap = mouse click, drag = scroll, hold then drag = mouse drag (sliders), two-finger tap = right click.
- **Controllers:** connect an Xbox / DualSense / DualShock 4 / MFi controller – the on-screen pad steps aside. Other pads
  (EasySMX, 8BitDo, generic "HID" / MFi) are shown to the game as an Xbox controller, since it only knows those three kinds.
  A controller that is already connected when the game starts works right away, and a Bluetooth pad that drops out for a
  second doesn't bring the on-screen pad back.
- **Keyboard / mouse / trackpad** (USB-C or Bluetooth): work as on a Mac – camera, menu cursor, left / middle / right click,
  wheel (one weapon step per notch). *Mouse speed* on the start screen sets the mouse alone; the game's own mouse sensitivity
  applies on top. A mouse hides the touch controls once it's moved. ISO (European) and Japanese keyboard keys work; Cmd+Q
  doesn't quit the game. Keys and buttons held when you leave the app (notification, Control Centre) are let go.
  - **iPhone:** iOS only passes a mouse to apps while **AssistiveTouch** is on (Settings › Accessibility › Touch ›
    AssistiveTouch) – CyPort shows a hint if it's off. To keep AssistiveTouch's own pointer out of the way, set its
    *Pointer Style › Auto-Hide*. Motion arrives in bursts through AssistiveTouch; CyPort smooths it just enough.
  - **iPad:** play full screen (not in Stage Manager / Split View) so the game can capture the pointer.
- Game Mode turns on automatically (lower controller latency, priority CPU/GPU).
- Going to the Home Screen freezes the game (no sound, no CPU use); opening the app again continues, if iOS kept it in memory.

### Performance tips
- **Resolution 1434 × 660** on the start screen. Every step up costs GPU time, and GPU heat adds to the CPU's: at 1912 × 880 an
  iPhone 16 Pro Max throttles within about 1.5 minutes of driving.
- **Frame rate:** the game's *VSync* setting is its frame cap: 30 / 40 / 60 / 120 / Off. On a 120 Hz iPhone CyPort switches the
  screen to 120 Hz whenever the cap needs it (40, 120, Off – iOS would otherwise stay at 60 Hz and 40 would show as 30). Higher
  caps make the phone hot faster: **40** is a good choice for the open world, 60–120 for menus and short sessions.
- **Frame generation** gives the highest frame rate once the phone is hot (45–58 FPS measured in the city on an iPhone 16 Pro Max,
  20–30 without), at the cost of a little input delay.
- **Menus** run at up to 60 FPS (not 120): a menu doesn't need more, and at 120 the phone used to be throttling before a save had
  even loaded. Gameplay keeps the game's own frame rate.
- Start with a **cool phone** and don't play while charging: a phone that is warm at the start throttles within a minute or two.
- A clip-on phone cooler helps more than any setting: heat, not raw speed, is what limits the phone.

### Options – `Documents/Cyberpunk 2077/macshim.plist`
| Key | Effect |
|---|---|
| `LookSpeed` (number, default 1) | camera speed for swipe-look |
| `LookMode` = `mouse` | swipe-look as mouse motion instead of right stick |
| `TouchControls` = NO / `VirtualController` = NO | no on-screen controls / keyboard-only pad |
| `ShowStatus` = NO | no loading / FPS overlay at all |
| `MouseSpeed` (number, default 1) | multiplies the start screen's *Mouse speed* |
| `MouseSmoothMs` (number) | fixed mouse smoothing in ms (0 = off); by default it follows how often the mouse reports |
| `ScrollNotch` (default 1) / `ScrollNotchPoints` (default 25) | scrolling per game step for a mouse wheel / an iPad trackpad |
| `CmdQ` = YES | Cmd+Q quits the game, as on a Mac |
| `YieldBackoff` = NO, `BackgroundFreeze` = NO, `RestartPopup` = NO | turn individual fixes off |
| `TVOut` = NO / `TVShape` = NO | keep the game on the phone with a TV connected / keep the phone's shape on the TV |
| `RealtimeThreads` = YES | keep the Mac's real-time scheduling for engine threads (CyPort runs them as normal threads at the same priority) |
| `MetalFXForce` = NO | don't answer "supported" when the game asks whether this GPU can do MetalFX |
| `CoolMode` = NO | keep all of the engine's job workers on the performance cores (by default 3 of the 5 run on the efficiency cores) |
| `CoolFastWorkers` (number, default 2) | how many job workers stay on the performance cores in cool mode |
| `StreamingTweaks` = NO | the engine's own open-world streaming limits (12 ms / 300 nodes per frame) instead of CyPort's `user.ini` |
| `GraphicsTrim` = 0 / 1 / 2 | "Extra performance" on the start screen: 1 (Lighter) turns off volumetric fog, ambient occlusion and the sharpening pass; 2 (Potato) also clouds, distant GI, reflections, bloom, blur, film effects, distant and contact shadows (written to `user.ini`) |
| `ParkedCars` (0–1) | "Fewer parked cars" on the start screen: share of parking spots with a car (switch = 0.3, game 0.8) |
| `MipBias` (number) | "Lighter textures" on the start screen: texture mip bias (switch = 0, sharpness that fits the screen) |
| `ShaderCache` = NO / `ShaderCacheMax` (default 4000) | CyPort's own shader cache (kept across reinstalls) off / most pipelines added per run |
| `SaveDiagnostics` = YES | log every save file call (`save fs:` / `save dir:` lines) |
| `StreamingMsPerFrame` (default 6), `StreamingNodesPerFrame` (default 200) | CyPort's streaming limits |
| `FrameRate` = 30 / 40 / 60 | CyPort holds this frame rate itself (with even frame pacing) instead of the game's setting |
| `SmoothPacing` = YES / NO, `LowLatency` = YES / NO | override the start screen's switches |
| `HighRefresh` = NO / `Uncapped` = NO / `CapMargin` = NO | no 120 Hz request / plain present when uncapped / exact game cap (no 2 ms margin) |
| `RealPadCategory` = NO | show third-party controllers to the game as what they are (not as Xbox) |
| `Drawables` = 2, `LowLatencyLockstep` = YES, `PadTiming` = YES | older low-latency methods (cost FPS) / controller delay measurement |
| `FramePacing` = NO | no frame pacing hooks at all |
| `MenuFPS` (number, default 60, 0 = off) | highest frame rate in menus, the map and loading screens (while the game has the pointer free) |
| `AudioBufferMs` (number, default 20, 0 = iOS default) | audio hardware buffer CyPort asks iOS for (fewer audio thread wake-ups) |
| `HeadroomAuto` = NO | don't switch Memory headroom on by itself on 10 GB+ phones that iOS gives only ~6 GB per app |
| `PassMerge` = YES | join back-to-back render passes on the same images into one GPU pass (off: Cyberpunk's frames never allow it) |
| `GPUBreakdown` = NO | no render pass / memory traffic numbers in the `gpu: busy` log line |
| `Diagnostics` = YES | memory pool / GPU memory statistics in the log every 10 s |
| `AudioPools` = NO | don't wrap the per-tick AVAudio setters (`setPosition:`, `setVolume:`...) in an autorelease pool. Wwise's audio thread never drains one, so without it autoreleased memory piles up for the whole session |
| `WorkerSampler` = YES | worker-thread profile in the log every ~60 s (pauses the workers briefly – causes a hitch) |
| `GPUSampler` = NO, `ConsoleLog` = YES | no GPU busy-time lines / also send the log to the system console |
| `MemSizeGB` (number) | the RAM size the game is told (it sizes its memory budgets from it). Default: iOS's per-app limit + 1 GB, at most 7 GB (`MemoryFitMaxGB`), so the game stays under the limit; `MemoryFit` = NO = the real size |
| `PadPoll` = NO, `PadCoalesce` = NO | controller sticks / triggers: don't read them once per frame / hand every report to the game unmerged |
| `PadRumbleLimit` = NO | controller rumble (2.5): send every update the game makes (no merging, no "start now") – the old late / too-long rumble |
| `PhoneRumble` = NO | no phone rumble with touch controls (start screen: Phone vibration) |
| `SilentModeSound` = NO, `MixAudio` = YES | the silent switch mutes the game / other apps' music keeps playing (start screen switches) |
| `MacOS26` = YES/NO | the game is told macOS 26, which unlocks Apple's MetalFX frame generation (start screen: Apple frame generation) |
| `GPUBudgetGB` (number), `GPUBudgetFit` = YES | tell the game less GPU memory than Metal recommends (off by default: smaller GPU heaps can make the game crash itself) |
| `CompactPools` = YES / NO | force / never use the small-address-space memory layout (used automatically without extended virtual addressing, e.g. a free Apple ID) |
| `ResMode` (0–7), `AutoPlay`, `AutoKeys` | testing aids |

Logs: *Files → On My iPhone → CyPort → `macshim.log`* (and `game_output.log`, the engine's own output).

---

### Mods

Mod support was built by **Lucas Prado ([@LucasPrado97](https://github.com/LucasPrado97))**. Thanks!

**For players, in short:** download a mod from Nexus on the phone, tap **Mods → Import mod…**, pick the file, tap **Play**.
No Mac and no signing are needed for mods.

**What works (GOG 2.3.1, GOG 2.5 / 2.51 and Steam 2.5.0 game files):**
- `.archive` mods: outfits, textures, cars, weapon skins, replacers
- `.reds` script mods without framework requirements, compiled on the phone in about a second (a script that doesn't
  compile is undone, and the game keeps its scripts)
- import `.zip` / `.7z` / `.rar` / `.archive`, mods on/off, delete, profiles, load order, conflict and dependency checks,
  automatic save backups

Rule of thumb: if a mod's **Requirements** tab on Nexus is empty, it works.

**Not yet:** mods that need RED4ext, Cyber Engine Tweaks, TweakXL, ArchiveXL, Codeware, Mod Settings, Input Loader,
RedFileSystem, RedData, RedHttpClient or Audioware. iOS doesn't let an app change game code while it runs, so these
frameworks need their hook points built into the game program, and the addresses for that are only known for one game
build so far. Framework mods are planned for a later update. (For developers: the iOS ports and an experimental
`MODS=` build for Steam Mac 2.5.0 are described in `docs/MOD-SUPPORT-HANDOFF.md`; untested inside the app.)

Credits: mod support by Lucas Prado. The framework ports build on the work of wopss (RED4ext), psiberx (TweakXL,
ArchiveXL, Codeware), yamashi and the Cyber Engine Tweaks team, jackhumbert (Mod Settings, Input Loader), rayshader
(RedFileSystem, RedData, RedHttpClient), jac3km4 (redscript, red4ext-rs), cyb3rpsych0s1s (Audioware) and codeman101
(the Mac ports). The on-phone script compiler is redscript by jac3km4. See `NOTICE`.

#### How the Mods screen works

The start screen has a **Mods** button (code: `shim/ModManager.swift`, `shim/ModManagerUI.swift`, `shim/ModManagerCore.c`).

- **Import mod…** picks a `.zip`, `.7z`, `.rar` or bare `.archive` in Files. The archive is unpacked into a scratch folder
  (libarchive, `shim/third_party/libarchive`), sorted, and shown before anything is installed:
  `.archive` / `.archive.xl` go to `archive/Mac/mod/`, `r6/tweaks` files to `r6/tweaks/`, `r6/input/*.xml` to `r6/input/`,
  `r6/scripts/**.reds` to `r6/scripts/<Mod>/`, CET Lua mods to `bin/x64/plugins/cyber_engine_tweaks/mods/<Mod>/`.
  Windows `.dll`/`.exe`/`.asi`, RED4ext plugin packages and CET itself are refused; nothing from an archive is run.
- **REDmod packages** (`mods/<name>/info.json`; REDmod is off in the Mac game) are converted on import:
  `archives/*.archive` to `archive/Mac/mod/zz_redmod_<name>_*` (the prefix keeps REDmod's place after the classic archives),
  `scripts/**.reds` to `r6/scripts/<name>/`, `tweaks/**.tweak|.yaml` to `r6/tweaks/<name>/` (TweakXL reads RED `.tweak` files).
  `scripts/**.script` (whole copies of game scripts that only `redMod.exe` can merge) and `customSounds` are left out, and
  the preview says why.
- **PC audio mods** are converted on import (`shim/ModManagerAudio.swift`). A PC audio replacer keeps its loose Wwise
  media at `base\sound\soundbanks\<id>.wem`; the Mac game reads `base\sound\soundbanks\media\<id>.wem`, another path
  and so another hash, and the mod is never asked for its sound. The copy that gets installed has the Mac hash of every
  such sound in its file table (entries sorted again, index checksum recomputed; no sound is re-encoded, the file keeps its
  size). A `.bnk` of a Wwise bank version other than 150 is left out of the table, because the game refuses it. The preview
  says "Audio: N sounds converted for the Mac game". An archive that was copied into `archive/Mac/mod` by hand gets an
  orange "PC audio" badge and a "Convert audio for the Mac game" button in its details. The media ids of the Mac build are
  in `shim/CyPortMacMedia.txt`. `tools/test_mod_audio.sh` checks on the Mac that the result is byte-identical to the Mac
  converter's (`convert.py`).
- **Dependencies**: the frameworks a mod uses (ArchiveXL, TweakXL, Codeware, CET, Mod Settings, Input Loader, RedFileSystem,
  RedData, RedHttpClient, Audioware) are read from its files (`.xl`, tweaks, input xml, `import` lines in `.reds`, CET Lua)
  and from readme / json requirement lists in the archive. The preview, the details panel and a red badge on the row say
  which ones are turned off or not on the phone; a plugin that is only turned off can be turned on from there.
- **Conflicts**: two mods that are on and ship the same archive resource (compared by the RDAR index), replace the same
  script method (`@replaceMethod`), or a mod that is off whose file name is taken, get an orange badge and an explanation
  in the details. **Load order…** lists the mods with archives; Apply renames the archives to `001__name`, `002__name`, …
  (the game reads `archive/Mac/mod` in name order, first one wins) and "Remove numbers" renames them back. An optional
  setting also writes `modlist.txt` (the Mac binary has the code that reads it; never confirmed running, so off by default).
- **Profiles** (`CyPort/profiles/<name>.json`): a saved set of which mods and plugins are on. Loading one switches them
  and recompiles the scripts when needed; if they don't compile, every switch is undone.
- **Save backups** (`CyPort/save-backups/<date>/`): before scripts are recompiled or a plugin is switched, the saves
  folder (`Library/Application Support/CD Projekt Red/Cyberpunk 2077/saves`) is copied, unless nothing in it changed since
  the newest backup. On by default; the setting, the number of backups kept, "Back up now" and restore are on the screen.
- Search box, sort (name / size / newest / on first), filter (all / on / off / problems), totals, and "Changed since the
  last Play" (a snapshot is written to `CyPort/last-play.json` when Play is pressed).
  With `MAC_HASHES` in the build, each `.archive` is checked against the Mac game's resources (what it replaces or adds).
- Every mod has a switch (off = its files move to `CyPort/disabled/<id>/`), a details panel and Delete. Files that were
  already in the game folder show up under "Found in the game folder" and work the same way.
- **Plugins**: one switch per folder in `red4ext/plugins/` (off = moved to `CyPort/disabled-plugins/`).
- **Scripts** are compiled on the phone (`SCC_DYLIB`, redscript 0.5.32) whenever a script mod or a plugin with scripts
  changes: `r6/scripts` plus `red4ext/plugins/<Name>/Scripts` of every plugin that is on, always against the game's
  original blob, kept as `CyPort/final.redscripts.original`. The new blob replaces `r6/cache/final.redscripts` only when the
  compile succeeds; otherwise the change is undone and the compiler's message is shown.
- `CyPort/` is the folder next to the game folder (`Documents/CyPort` on the phone's own storage); manifests are in
  `CyPort/mods/<id>.json`.
- Controller: D-pad moves, A switches, X opens details, Y imports, B goes back. In the panels every button shows its
  controller button; up / down step through the sections of the details and the import preview; in Load order, A picks a
  mod up, up / down carry it, X applies.
- Code: `shim/ModManager.swift` (install, on/off, compile), `shim/ModManagerMore.swift` (dependencies, conflicts, load
  order, profiles, save backups), `shim/ModManagerAudio.swift` (PC audio conversion), `shim/ModManagerUI.swift` (the screen).

## How it works

The Mac build is a normal arm64 Mach-O for Apple Silicon. iOS runs the same CPU instructions and has Metal, so the game code can
run unmodified – what's missing is macOS itself. CyPort fills that gap:

**1. Retargeting (`tools/ios_retarget.py`).** The executable and its libraries are rewritten from *platform macOS* to *platform iOS*
(build-version load commands), macOS-only frameworks (AppKit, IOKit, Carbon, CoreAudio HAL, …) are redirected to the shim, and a few
imports are rerouted to it (`mmap`, `read`, `open`, `sysctl`, `dlopen`, `sched_yield`, …). A handful of byte patches, each checked
against the expected instructions first:
- *pool end / pool sizes* – the engine reserves 16 + 64 + 32 GB memory pools; iOS gives an app ~64 GB of address space, so pools are
  shrunk to 8 GB and the engine is told the real end.
- *watchdog* – the engine's hang watchdog fired during slow loads.
- *free hook* – optional allocator quarantine used while hunting a memory corruption.

**2. The shim (`shim/MacShim.m`, `shim/MacShimC.c`, `libMacShim.dylib`).** A from-scratch implementation of the parts of macOS the game
uses: `NSApplication` / `NSWindow` / `NSView` / `NSEvent` / `NSScreen` / `NSCursor` on top of UIKit, CoreGraphics display modes,
IOKit / CoreAudio stubs, macOS-only Metal selectors added at runtime, an offline libcurl. Some highlights:
- **UIKit first:** iOS kills apps that don't finish launching in 20 s, but the game loads everything before its run loop starts.
  The shim boots UIKit (start screen) first, then enters the game's `main()` from a run-loop timer on a 64 MB stack.
- **`finishLaunching`:** the game calls `[NSApp finishLaunching]` and expects AppKit to call its delegate – that is where it
  registers for controllers and mice. (Missing this was why no controller worked at first.)
- **Input:** touches become `NSEvent` mouse events (the game ignores the mouse until it has "seen" one, so the shim opens that gate);
  a virtual `GCController` drives the game's gamepad callbacks; all pending input is delivered every frame.
- **Display:** the engine outputs at the size of the screen it is told about, so `NSScreen`/display modes report exactly the
  resolution picked on the start screen.
- **Heat and frame times:** the engine's 5 job workers ask for the highest thread priority, which keeps them on the A18 Pro's
  2 performance cores – the phone throttled within a minute. CyPort moves 3 of them to the 4 efficiency cores (2 stay fast, so the
  game thread doesn't wait on slow cores), runs the engine's real-time threads as normal threads so input isn't starved, backs off
  spin-waits, and writes `engine/config/platform/mac/user.ini` to spread open-world streaming over more frames (the engine's
  desktop default is up to 12 ms of streaming in one frame).
- **Online services:** the GOG Galaxy sign-in reports success offline; the curl stub completes every request with "couldn't connect"
  (an early stub left requests hanging, which corrupted memory and crashed the game after the main menu).
- **Files:** case-insensitive path lookup (the Mac build assumes a case-insensitive disk), robust reads, resumable import.
- **Performance:** Game Mode, thread priorities, spin-wait back-off for the engine's job workers, background freeze.
- **Settings:** only the resolution is written to the game's `UserSettings.json` (as a text edit, so the file stays in the game's own format).

**3. The app.** A SwiftUI start screen (`shim/Launcher.swift`), an original icon, and an `Info.plist` with Game Mode, controller and
file-sharing keys. The game data stays outside the app bundle (Documents), so updating CyPort doesn't touch it.

`docs/binary-analysis.md` has the original analysis of the binary.

**How it was made:** CyPort was developed by reverse engineering the GOG Mac build on an iPhone – disassembling with `llvm-objdump`,
attaching LLDB to the running game on the device, and logging from the shim – together with **Claude Code** (Anthropic's AI coding
agent), which did most of the analysis, debugging and implementation in long interactive sessions.

---

## Troubleshooting
- **Crashes right at launch / before the start screen:** check the entitlements of the installed app
  (`codesign -d --entitlements - CyPort.app`) – *Increased Memory Limit* must be there (free Apple ID: see *Free Apple ID*).
- **LiveContainer: `Symbol not found: _AUGraphAddNode … Expected in: CoreHaptics`:** the IPA was built with an older CyPort;
  rebuild it with this version and add it to LiveContainer again.
- **Killed after a while (no crash log):** out of memory – close other apps, lower the resolution/textures, 8 GB devices only.
- **"Corrupt settings" message:** can appear once after updating from an old CyPort build (they rewrote the settings file in a format
  the game rejects). Set your settings again; from then on they are kept.
- **Low FPS after some minutes:** the phone is throttling (log line `thermal HOT`). Cap FPS at 40 in-game (even frame pacing on 120 Hz)
  and remove the case / use a cooler.
- **The game shows FSR 3.1 although you chose MetalFX:** in the Mac build the upscaler's stored names don't match its menu
  labels (stored `FSR2` = MetalFX, stored `MetalFX` = FSR 3.1). Earlier CyPort builds wrote the wrong one; this one corrects it once
  on start. Pick MetalFX in the game's menu and it stays.
- **Cloud saves:** CyPort's log lines start with `cloud:`. Replaced phone saves are in `saves-backup-<date>` next to the saves folder.
- Look in `macshim.log` first – every fix logs what it does.

## License
The CyPort code is **MIT** licensed (see `LICENSE`). It does not include and does not grant any rights to *Cyberpunk 2077* or any
CD PROJEKT RED content (see `NOTICE`).
Included decoders for the store downloads: LZMA decoder from the 7-Zip LZMA SDK (public domain, `shim/third_party/lzma`) and the
zstd decompressor (BSD, `shim/third_party/zstd/LICENSE`).
