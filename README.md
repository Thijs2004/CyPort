<p align="center">
  <img src="app/icons/AppIcon1024.png" width="120" alt="CyPort icon">
</p>

<h1 align="center">CyPort</h1>

<p align="center"><strong>Play your Mac copy of Cyberpunk 2077 on iPhone and iPad.</strong><br>
The Apple Silicon game runs on-device, without streaming or CPU emulation.</p>

<p align="center">
  <a href="docs/INSTALL.md">Install guide</a> ·
  <a href="docs/COMPATIBILITY.md">Compatibility</a> ·
  <a href="docs/README.md">Documentation</a> ·
  <a href="https://github.com/Thijs2004/CyPort/releases">Release notes</a>
</p>

> [!IMPORTANT]
> CyPort does not include Cyberpunk 2077 or its game data. You need a supported **Mac** copy that you own. Windows game files do not work.

## Requirements

| You need | Check |
| --- | --- |
| iPhone or iPad | iOS / iPadOS 18+, a recent Apple GPU, and at least 8 GB RAM. See [tested devices](docs/COMPATIBILITY.md#devices). |
| Storage | About 66 GB free on the device; game data takes about 61–65 GB. |
| Mac game build | GOG Mac 2.3.1, 2.5 or 2.51. Steam Mac 2.5.0 was tested separately; do not assume newer Steam builds work. |
| Mac setup | Xcode, Python 3, and an Apple signing setup with **Increased Memory Limit**. |

## Install

1. On a Mac, open [`Build CyPort.command`](Build%20CyPort.command) from a local checkout and select your `Cyberpunk2077.app`.
2. Sign and install the resulting IPA. The [install guide](docs/INSTALL.md) covers the command-line build, developer signing, and the experimental free-account route.
3. Open CyPort on the device, choose **Import game…**, and select your `Cyberpunk 2077` data folder. Start at **Low**, **MetalFX**, and a **30 FPS** cap. See the [play guide](docs/PLAYING.md#performance).

### Free Apple ID

The [free-account route](docs/INSTALL.md#free-apple-account) is experimental and still requires Increased Memory Limit.

## What you can do

- Play with [editable touch controls](docs/PLAYING.md#controls), a controller, or keyboard and mouse.
- [Import local saves](docs/PLAYING.md#saves) and try optional cloud sync. Store support varies.
- Install [supported archive and script mods](docs/MODS.md) from Files.
- Tune resolution, frame pacing, and visual effects from the launcher.

## Help and development

[Common fixes and bug reports](docs/TROUBLESHOOTING.md) · [Architecture](docs/ARCHITECTURE.md) · [Contributing](CONTRIBUTING.md)

CyPort is an independent fan project. The code is [MIT licensed](LICENSE). It does not grant rights to Cyberpunk 2077 or other CD PROJEKT RED content. See [NOTICE](NOTICE) for third-party credits and [Ko-fi](https://ko-fi.com/thijs2004) to support the maintainer.
