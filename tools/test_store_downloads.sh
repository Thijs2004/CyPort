#!/bin/bash
# Run the update planner and Pause regression tests on macOS without store access.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# Codec and app logger symbols normally supplied by the shim. The fixtures do not use the codecs.
cat > "$T/stubs.c" <<'C'
#include <stddef.h>
#include <stdint.h>
int ms_lzma_decode(const uint8_t *props, const uint8_t *src, size_t len, uint8_t *dst, size_t cap) { return -1; }
int ms_zstd_decode(const uint8_t *src, size_t len, uint8_t *dst, size_t cap) { return -1; }
void MacShimLogC(const char *what, const char *detail) {}
C
xcrun --sdk macosx clang -c "$T/stubs.c" -o "$T/stubs.o"
xcrun --sdk macosx swiftc -swift-version 5 "$HERE/shim/StoresCore.swift" "$HERE/tools/tests/StoreDownloadTests.swift" \
    "$T/stubs.o" -lz -o "$T/test_store_downloads"
"$T/test_store_downloads"
