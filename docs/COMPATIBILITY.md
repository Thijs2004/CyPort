# Compatibility

Check the game *executable* as well as the files you import. A storefront option in the launcher is not evidence that the Mac executable from that store can be built or played.

## Devices

| Minimum | Notes |
| --- | --- |
| iOS / iPadOS 18.0 | Minimum listed by the project; the device runs below used newer versions. |
| A17 Pro, A18-class or newer; M1-class or newer on iPad | The Mac game uses recent Apple GPU features. |
| 8 GB physical RAM | Gameplay uses roughly 5–5.5 GB in upstream reports. The app also needs Increased Memory Limit. |
| About 66 GB free on the device | Game data alone is about 61–65 GB. Keep additional headroom if you are staging another copy on the device. |

Upstream records tests on **iPhone 16 Pro Max** (iOS 27.0.1, Xcode 27) and **iPhone Duo** (iOS 27.1, Xcode 27.1). The experimental [mod-support branch](MOD-SUPPORT-HANDOFF.md#verified-on-device-iphone-17-pro-ios-272-steam-mac-250) also records an iPhone 17 Pro test with Steam Mac 2.5.0. That is a test of that branch and configuration.

The iPhone 15 Pro / Pro Max, newer compatible iPhones, M-series iPads and iPad mini (A17 Pro) meet the published hardware criteria; that is not a list of independently tested models. Devices with 6 GB RAM or less and devices on iOS / iPadOS 17 or earlier are outside the requirements.

## Mac game builds

| Build | What the project documents |
| --- | --- |
| GOG Mac 2.3.1, 2.5, 2.51 | Supported build targets. The [v1.7 release](https://github.com/Thijs2004/CyPort/releases/tag/v1.7) reports testing GOG Mac 2.51 from the menu into gameplay. |
| Steam Mac 2.5.0 | Launched and played on iPhone Duo in upstream testing. Do not assume that the same result applies to Steam Mac 2.51 or later. |
| Epic and Mac App Store executables | No confirmed playable builds in the project documentation. |
| Windows game data | Incompatible; it lacks the Mac shaders. |

Prefer building and importing from the same Mac game copy. Check the build you have before moving tens of gigabytes. When you package multiple supported versions, CyPort can select a packaged executable for the data it finds.

## Feature status

| Feature | What to expect |
| --- | --- |
| Local game import and local saves | Available. Keep a separate copy of saves you care about. |
| In-app game-data download / update | The launcher offers Steam, GOG and Epic. This fetches data only; the executable comes from the IPA. Account-based download and update behavior is not verified across all storefronts. |
| Cloud saves | GOG download is documented as tested; upload and Steam / Epic sync are less verified. Use local backups before testing. |
| Free Apple Account | Experimental, with Increased Memory Limit required. LiveContainer behavior varies; see [signing](INSTALL.md#free-apple-account). |
| Galaxy achievements and crash uploads | Not supported by the offline game shim. This is separate from optional save sync in the launcher. |
