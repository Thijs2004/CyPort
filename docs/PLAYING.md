# Playing CyPort

[Install CyPort](INSTALL.md) and import game data before selecting **PLAY**.

## Performance

Start with the **Low** in-game preset, **MetalFX**, and a **30 FPS** in-game cap (Graphics → Maximum FPS). On the iPhone 16 Pro Max, start at **1434 × 660**. Use a lower resolution if the phone heats up or if frame times spike. Avoid charging while playing if heat is a problem.

- **Extra performance → Lighter** reduces fog, ambient occlusion and sharpening. **Potato** removes more effects, including reflections, lamp and sign shadows, heat haze and rain on the screen.
- **Fewer parked cars** reduces how much the game has to load and draw. **Lighter textures** reduces memory traffic.
- **Smooth frame pacing** trades a higher peak frame rate for steadier delivery. Leave it on for your first run.
- **Low-latency input** can make controls feel more responsive, but can cost FPS when the GPU is the limit.
- Frame generation can improve displayed smoothness at the cost of some input delay. Compare it in the same scene with the phone at a similar temperature.

[The v1.8 release notes](https://github.com/Thijs2004/CyPort/releases/tag/v1.8) describe the upstream iPhone 16 Pro Max test. Treat that result as a starting point, not a device-wide benchmark.

## Launcher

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
- **Look sensitivity** – how fast dragging (or the right stick) turns the camera (0.25× – 4×); changes apply right away.
- **Touch controls look** – **Cyberpunk** (default: HUD buttons with the game's own icons; the layout changes by itself on foot,
  with a gun, in a car and in car combat) or **Classic** (the round labelled buttons of CyPort 1.7, one layout).
- **Right stick for the camera** (off by default) – a fixed right thumbstick turns the camera instead of dragging on the screen.
- When you change a setting in-game that needs a restart, CyPort offers to quit; just open it again.
- First launch uses the lowest graphics settings. With smooth frame pacing on (the default) it also sets VSync and Maximum FPS
  to Off, so smooth pacing picks the frame rate; after that, whatever you set in the game is kept.

## Controls

- **On-screen gamepad** (Xbox layout): left stick (it stays in place; touch it, or anywhere on the left half), **drag on the
  right half to look** (the camera follows your finger directly, like other mobile shooters), A / B / X / Y, LB / LT / RB / RT,
  L3 / R3, d-pad, View / Menu, plus Esc / Space / Enter keys. 🎮 hides/shows the pad.
- **Layouts that follow the game** (Cyberpunk look): on foot; **with a gun** (big FIRE on RT, holding it also aims down sights,
  dragging it aims); **in a car** (GAS / BRAKE in the corner, handbrake, exit, horn); **car combat** (FIRE / AIM / RELOAD while
  driving). With **Right stick for the camera** on, only the stick looks around (on foot); in a car the right side looks again.
  On an iPhone Duo the layout adapts to each screen: two thumb clusters low on each side (stick with LT · LB · L3 above it;
  X/Y/B/A with R3 · RB · RT above it), the d-pad and keys along the top, clear of the minimap, quick items, prompts, the
  camera and the status pill (`shim/PadLayout.c`, checked by `tools/test_pad_layout.sh`).
- **Layout editor:** tap **✎** (top centre) during play. Drag any button or the move stick; **− / +** resize the one you
  picked, **↺** goes back to the default layout, **✓** saves. Saved per screen size, per layout (foot / gun / car), per look and
  with or without the right stick, so a folded and an unfolded Duo each keep their own.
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

## Saves

**Import saves…** accepts a save-slot folder (such as `ManualSave-3`), a parent folder containing slots, or a ZIP. If an import replaces a phone save, CyPort keeps a backup first.

- **Mac:** `~/Library/Application Support/CD Projekt Red/Cyberpunk 2077/saves`
- **Windows:** `Saved Games/CD Projekt Red/Cyberpunk 2077`

Cloud sync is optional. The launcher offers GOG, Steam and Epic, but validation varies by store; see [compatibility](COMPATIBILITY.md#feature-status). Back up your saves before trying sync. Local imports do not require a cloud account.

## External displays

CyPort can put the game on a TV via AirPlay mirroring or USB-C to HDMI while you use the phone as a controller. See [advanced configuration](CONFIGURATION.md) for display overrides.
