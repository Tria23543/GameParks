# Prebuilt libraries in `libs/` — provenance, versions, checksums

Audit finding **B-06** (v2.63 build audit). `libs/` contains 20
prebuilt static archives (~66 MiB) that are linked into GameParks:
FFmpeg, SDL2 and opus, each for iOS / iOS-Sim / tvOS / tvOS-Sim.
Only the `iOS` (device, arm64) archives enter the shipped iPhone IPA;
simulator archives are fat x86_64+arm64.

These binaries were **not** rebuilt as part of the audit fix (no Mac
available, and replacing them untested would risk the working app).
This document records everything provable from the tree, flags what
is old, and makes any future change detectable.

## Integrity

- [`SHA256SUMS`](SHA256SUMS) — SHA-256 of all 20 `.a` archives,
  generated from the archives as committed.
- `BuildScripts/verify-prebuilt-libs.sh` — verifies the manifest
  (and that no unlisted `.a` exists). It runs in **both** pipelines
  before the build: `.github/workflows/build-ipa.yml` and
  `codemagic.yaml`. A mismatch fails the build: a binary changed
  without a provenance review.
- Headers under `libs/*/include/` are ordinary tracked source; git
  already content-hashes them, so they are not in the manifest.

## Where they came from (all that is recorded)

`libs/Build.txt` (the only pre-existing record) says, in full:
"Static libraries were built from
https://github.com/cgutman/moonlight-mobile-deps using AppVeyor CI".

**Not recorded anywhere, and not recoverable from the tree:** the
moonlight-mobile-deps commit, the build date, the compiler/Xcode
version, and — most importantly — the configure flags. For FFmpeg
the flags decide the licence (LGPL vs GPL, e.g. `--enable-gpl`) and
the attack surface (which decoders/protocols are compiled in), so
FFmpeg's effective licence **cannot be determined** from this repo
today. Recovering the flags requires rebuilding from a known
moonlight-mobile-deps commit on a Mac (see update procedure).

`libs/Build-OpenSSL.txt` is obsolete: it describes a manual OpenSSL
XCFramework flow; OpenSSL now comes from SPM, pinned in
`Package.resolved` (3.6.3000 @ `a3809db22a45e3ff658377a24da252982a306b9b`).
There is no OpenSSL archive in `libs/`.

## Versions (evidence in tree) and age flags

| Library | Archives | Version | Evidence | Age / risk flag |
|---|---|---|---|---|
| FFmpeg | 12 (`libavcodec`, `libavformat`, `libavutil` × 4 platforms) | Git snapshot **`N-112686-g3f890fbfd9`** (upstream commit suffix `3f890fbfd9`); libavcodec 60.32.102, libavformat 60.17.100, libavutil 58.31.100 | `libs/FFmpeg/include/libavutil/ffversion.h`; `version.h`/`version_major.h` in each lib; same `FFmpeg version N-112686-g3f890fbfd9` string embedded in the `.a` files | ⚠️ **Old.** libavcodec 60 is the FFmpeg 6.x generation (2023 era); the headers' own API guards already anticipate 61/62. It is a snapshot, not a release. FFmpeg parses untrusted host/media data — plan a refresh and check upstream security fixes for the 6.x line in the meantime. |
| SDL2 | 4 (`libSDL2`) | **2.28.5** | `libs/SDL2/include/SDL_version.h` (`SDL_MAJOR/MINOR/PATCHLEVEL` = 2/28/5; copyright line ends 2023) | ⚠️ **Old.** 2.28.5 is a 2023 SDL2 release; SDL has since moved to SDL3 (the header itself carries "TODO: Remove this whole block in SDL 3"). Staying on SDL2 may be correct for compatibility, but it should be a conscious, revisited decision, not an accident. |
| opus | 4 (`libopus`) | **1.4** | `libopus 1.4` version string embedded in all four archives (headers carry no version) | Newer than the repo's own script suggests — see warning below. Still check upstream for newer/security releases at refresh time. |

### ⚠️ Do not use `BuildScripts/build-libopus.sh` to refresh opus

That script downloads opus **1.3.1** (over plain HTTP, no checksum),
targets tvOS only, and writes to `BuildScripts/dependencies/`, not
`libs/opus/lib/<platform>/`. It did not produce the shipped 1.4
archives and running it would be a downgrade. (Its full removal/
rewrite is audit finding B-07, tracked separately; this note exists
so nobody mistakes it for the recipe for what's in `libs/`.)

## Refresh procedure (requires a Mac; do not shortcut)

1. Build from a **known commit** of
   https://github.com/cgutman/moonlight-mobile-deps (or a documented
   successor recipe), on Xcode 16 (the project toolchain).
2. Record in this file, in the same commit as the new binaries:
   upstream repo + full commit SHA, build date, Xcode version, and
   the full configure line for each library (FFmpeg especially, for
   licence determination).
3. Replace archives **and** headers together, per platform, so
   headers and binaries cannot drift apart.
4. Regenerate `libs/SHA256SUMS` and run
   `BuildScripts/verify-prebuilt-libs.sh`.
5. Update the version/evidence table above.
6. Build the IPA and test streaming on the phone before calling the
   refresh done — decoder/SDL changes can break playback silently.

Until that refresh happens, the checksums above at least guarantee
the app ships exactly the binaries that were reviewed here, and the
age flags above are the known, accepted risk.
