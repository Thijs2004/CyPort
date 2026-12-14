# Advanced configuration

CyPort reads overrides from `Documents/Cyberpunk 2077/macshim.plist`. Use the launcher settings first; change one override at a time when diagnosing a problem.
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
| `ShaderCache` = NO / `ShaderCacheMax` (default 4000) | CyPort's own shader cache off / most pipelines added per run |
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
| `MemSizeGB` (number) | the RAM size the game is told (it sizes its memory budgets from it). Default: iOS's per-app limit + 1 GB (+0.5 GB on a ~6 GB limit), at most 7 GB (`MemoryFitMaxGB`), so the game stays under the limit; `MemoryFit` = NO = the real size |
| `PadPoll` = NO, `PadCoalesce` = NO | controller sticks / triggers: don't read them once per frame / hand every report to the game unmerged |
| `PadRumbleLimit` = NO | controller rumble (2.5): send every update the game makes (no merging, no "start now") – the old late / too-long rumble |
| `PhoneRumble` = NO | no phone rumble with touch controls (start screen: Phone vibration) |
| `SilentModeSound` = NO, `MixAudio` = YES | the silent switch mutes the game / other apps' music keeps playing (start screen switches) |
| `MacOS26` = YES/NO | the game is told macOS 26, which unlocks Apple's MetalFX frame generation (start screen: Apple frame generation) |
| `GPUBudgetGB` (number), `GPUBudgetFit` = YES | tell the game less GPU memory than Metal recommends (off by default: smaller GPU heaps can make the game crash itself) |
| `CompactPools` = YES / NO | force / never use the small-address-space memory layout (used automatically without extended virtual addressing, e.g. a free Apple ID) |
| `TouchStyle` = cyberpunk / classic, `RightStick` = YES / NO | override the start screen's Touch controls look / Right stick for the camera |
| `LookMode` = drag / stick / swipe | camera on the right half (default drag; the others are test aids) |
| `LookStickCurve` (default 0.7), `LookResampleMs` (default 8), `LookMouseScale` (default 2) | camera stick response curve / drag smoothing delay / drag speed at the default sensitivity |
| `GalaxyDLC` = NO | leave the Phantom Liberty ownership check to GOG Galaxy (it fails without a Galaxy client) |
| `LCPointerLock` = NO | inside LiveContainer, don't answer pointer lock / home indicator for LiveContainer's window |
| `MemoryFitOverGB` (default 0.5) | on a ~6 GB per-app limit, how much more RAM than the limit the game is told |
| `ResMode` (0–7), `AutoPlay`, `AutoKeys` | testing aids |

Logs: *Files → On My iPhone → CyPort → `macshim.log`* (and `game_output.log`, the engine's own output).
