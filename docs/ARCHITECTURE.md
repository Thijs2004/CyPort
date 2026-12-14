# Architecture

The Mac build is an arm64 Mach-O for Apple Silicon. iOS runs the same CPU instructions and provides Metal, but lacks the macOS frameworks the game calls. CyPort retargets the binary and fills in those interfaces.

## Retargeting

In [`tools/ios_retarget.py`](../tools/ios_retarget.py), the executable and its libraries are rewritten from *platform macOS* to *platform iOS*
(build-version load commands), macOS-only frameworks (AppKit, IOKit, Carbon, CoreAudio HAL, …) are redirected to the shim, and a few
imports are rerouted to it (`mmap`, `read`, `open`, `sysctl`, `dlopen`, `sched_yield`, …). A handful of byte patches, each checked
against the expected instructions first:
- *pool end / pool sizes* – the engine reserves 16 + 64 + 32 GB memory pools; iOS gives an app ~64 GB of address space, so pools are
  shrunk to 8 GB and the engine is told the real end.
- *watchdog* – the engine's hang watchdog fired during slow loads.
- *free hook* – optional allocator quarantine used while hunting a memory corruption.

## Compatibility shim

[`MacShim.m`](../shim/MacShim.m) and [`MacShimC.c`](../shim/MacShimC.c) build into `libMacShim.dylib`, a from-scratch implementation of the parts of macOS the game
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
- **Settings:** when the launcher applies game settings, it edits specific values in `UserSettings.json` without reformatting the entire file.

## Launcher

The [SwiftUI start screen](../shim/Launcher.swift) handles settings, save import, and entry into the game. [Store downloads](../shim/StoresCore.swift) and [cloud saves](../shim/GameCloud.swift) are separate from the game's offline services. Imported game data lives outside the signed app bundle. Back it up before removing the app.

[Binary analysis](binary-analysis.md) records the original investigation of the GOG Mac 2.3.1 build.

**How it was made:** CyPort was developed by reverse engineering the GOG Mac build on an iPhone – disassembling with `llvm-objdump`,
attaching LLDB to the running game on the device, and logging from the shim – together with **Claude Code** (Anthropic's AI coding
agent), which did most of the analysis, debugging and implementation in long interactive sessions.
