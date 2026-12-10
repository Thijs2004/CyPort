# Contributing to CyPort

Read the [architecture overview](docs/ARCHITECTURE.md) to find the right part of the repo. For bug reports, see [what to include](docs/TROUBLESHOOTING.md#what-to-include-in-a-bug-report).

## Development

- Work from a checkout and follow the [Mac build guide](docs/INSTALL.md). Set `REBUILD_SHIM=1` if you change the shim or launcher.
- Keep changes focused. For build-specific fixes, state which storefront, game build, device and OS you used. Keep release claims separate from experiments.
- If you touched touch-control geometry on macOS, run `bash tools/test_pad_layout.sh`. If you have the reference mod fixtures, `tools/test_mod_audio.sh` describes and checks the audio-conversion path.
- In a pull request, list the checks you ran and what still needs a device. Do not commit proprietary game files, saves, signing certificates, provisioning profiles, or logs containing credentials.
