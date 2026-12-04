# Save Test v2 (experimental)

Based on the previously tested iOS shim at `7a1a7820f8b0395200ceebac7830cf8e981c0e75`. This branch must not be merged until on-device validation.

Goals: trace directory entries and related file calls; trial shorter engine-visible save paths without moving data; avoid duplicate-slot overwrites; support ZIP imports with safe extraction; identify the build in logs and launcher. Preserve existing saves and require a backup before tests.

Acceptance: compile arm64 iOS shim on hosted macOS; verify imported slots, compare engine-facing paths, open Load Game, create and reload a local save, restart and repeat. A compile alone does not establish a save-loading fix.
