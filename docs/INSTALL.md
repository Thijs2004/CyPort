# Install CyPort

Use your own copy of Cyberpunk 2077 for Mac. Check the [device, game build and storage requirements](COMPATIBILITY.md) before copying game data.

## 1. Build on your Mac

Install Xcode 16 or newer and Python 3. In the Mac game folder, look for `Cyberpunk2077.app` and the adjacent `archive`, `engine` and `r6` folders.

For the interactive build, open [`Build CyPort.command`](../Build%20CyPort.command) in your local checkout and drag `Cyberpunk2077.app` into its Terminal window when asked. It writes an unsigned IPA to `build/CyPort-unsigned.ipa`.

To build from Terminal instead:

```bash
git clone https://github.com/Thijs2004/CyPort.git
cd CyPort
GAME_APP="/path/to/Cyberpunk 2077/Cyberpunk2077.app" ./build.sh
```

The default build uses the bundled shim when present. Set `REBUILD_SHIM=1` to compile the shim from your checkout. For supported multi-version builds, set `GAME_APPS` to paths separated by `|` instead of `GAME_APP`.

## 2. Sign and install

**Increased Memory Limit is required.** The paid developer route also gives CyPort access to **Extended Virtual Address Space**.

### Apple Developer account

Create an App ID with both capabilities, register your device, and download a development provisioning profile. Use the same bundle ID and signing identity as the profile.

```bash
REBUILD_SHIM=1 \
GAME_APP="/path/to/Cyberpunk 2077/Cyberpunk2077.app" \
BUNDLE_ID=com.yourname.cyport \
PROFILE="$HOME/Downloads/CyPort.mobileprovision" \
SIGN_ID="Apple Development: Your Name (TEAMID)" \
./build.sh
```

The signed output is `build/CyPort.ipa`. To install during the build, also pass `DEVICE` with the identifier from `xcrun devicectl list devices`.

### Free Apple Account

This is experimental. CyPort can use a compact address-space layout without Extended Virtual Address Space, but the signed app still needs **Increased Memory Limit**.

1. Install the unsigned IPA with SideStore to create an App ID.
2. Use [GetMoreRam](https://github.com/hugeBlack/GetMoreRam) with the same Apple Account to enable Increased Memory Limit for that App ID.
3. Refresh or reinstall CyPort in SideStore to use the updated profile.

If you run CyPort inside LiveContainer, the host's process needs the entitlement. Enable it for **LiveContainer's** App ID, refresh or reinstall LiveContainer, then re-add the unsigned IPA if needed. This setup is less tested than standalone developer signing.

## 3. Import the game

1. Open CyPort on the iPhone or iPad and choose **Import game…**
2. Select the `Cyberpunk 2077` Mac game folder in Files. A USB-C SSD is useful for a large local copy. You can also place the folder under **On My iPhone / iPad → CyPort → Cyberpunk 2077**.
3. Choose **PLAY** after the import finishes. See [first-run settings](PLAYING.md#performance).

If the launcher offers a storefront download, it downloads **data only**. You still need a matching executable in the IPA. See [storefront compatibility](COMPATIBILITY.md#mac-game-builds) before using this route.
