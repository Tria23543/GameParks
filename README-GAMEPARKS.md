# GameParks

Glenda's own cloud-gaming app for iPhone — a Starparks/XStreaming-style
front-end (poster library, one-tap play, host status, stream settings,
play stats) on top of the open-source Moonlight/GameStream streaming
engine, talking to Sunshine on her PC.

The engine (pairing, discovery, decoding, input) is the upstream
Moonlight iOS code, unchanged. The GameParks face lives in
`Limelight/GameParks/` and is installed as the app's root UI by a
two-line hook in `AppDelegate.m`. The stock Moonlight UI is never shown.

## Highlights

- Home: greeting, live host card, Continue Playing hero, "Jump back in"
  (Steam library) and "Your classics" (her own non-Steam installs) rails.
- Library: the host's full Sunshine app list — Steam games and manually
  added .exe entries (including Desktop) — searchable, with filters.
- Game page, host page, stream presets and settings, local play stats.
- Settled defaults: 1080p · 60 fps · 20 Mb/s · codec on Auto (never forced).
- Cover art for her eight games is bundled as local JPEGs — no network
  art, no WebP.
- Accent: cyan / sky blue (#3FD8F2) on the dark design palette.

## Building the unsigned IPA

GitHub Actions workflow `.github/workflows/build-ipa.yml`
(runs-on macos-15, matching the account's supported runners):

1. Plain checkout — there are no submodules; the engine
   (moonlight-common-c + X1Kit) is vendored in-tree (see `VENDORED.md`),
   and prebuilt libraries are verified against `libs/SHA256SUMS`
   (see `libs/PROVENANCE.md`).
2. `xcodebuild -project Moonlight.xcodeproj -scheme GameParks
   -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO`.
3. Zip the `.app` into `Payload/` → `GameParks-unsigned-v<version>-<commit>.ipa`
   artifact plus a `.ipa.sha256` sidecar (verify before sideloading).

The IPA is unsigned on purpose: it runs inside LiveContainer on the
phone, so no certificate, no App Store and no sideload slot is used.

Bundle ID: `com.gameparks.GameParks` · Version: 2.64 (build 68)

## Licence

The streaming engine is Moonlight iOS (GPLv3) — see `LICENSE.txt`.
GameParks' own front-end code is in `Limelight/GameParks/`.
Cover art belongs to the games' publishers; it is bundled for personal use.
All third-party notices are in `Licenses/`, copied into the app
bundle and readable under Settings → About → Open-source licences
(B-17). FFmpeg's licence is undetermined until its build flags are
known — see `Licenses/FFmpeg-NOTICE.txt`; do not share the IPA
beyond personal use until that and the cover art are resolved.

## Building locally / signing (B-14)

CI builds unsigned (`CODE_SIGNING_ALLOWED=NO`) for LiveContainer.
No development team is baked into the project (the upstream
Moonlight team ID was removed) and signing style is Automatic:
to run on a device from Xcode, select your own team under
Signing & Capabilities for the GameParks target. Nothing else
needs configuring; there are no entitlements/capabilities beyond
GameController (tvOS).

## Privacy / encryption / background notes (B-13, B-15, B-16)

- `Limelight/PrivacyInfo.xcprivacy` declares no tracking and no
  developer-collected data, plus the required-reason APIs the
  code uses (UserDefaults CA92.1, file timestamps C617.1 for the
  box-art cache, systemUptime 35F9.1 for elapsed-time stats).
- `ITSAppUsesNonExemptEncryption = false`: the app's cryptography
  is standard algorithms (OpenSSL) used for pairing/authentication
  with the user's own PC and cert pinning — recorded here as the
  reasoning; revisit before any App Store submission.
- ATS allows cleartext HTTP only on the local network
  (`NSAllowsLocalNetworking`); paired hosts use cert-pinned HTTPS.
  First pairing/unpairing a host at a public address over HTTP is
  blocked by ATS — pair on the LAN (or via VPN/Tailscale) first.
- No `UIBackgroundModes`: streaming stops when the app is
  backgrounded, by design.
- Permission strings cover local network, Bonjour
  (`_nvstream._tcp`) and Bluetooth (Citrix X1 mouse) only; the app
  uses no camera/mic/location/photos.

## tvOS target (B-21 decision)

The Moonlight TV target and its assets/simulator libraries are
kept deliberately (they still build and share the engine); only
pure dead weight around them was removed. Deleting the target is
a separate, explicit decision — not done in the audit fixes.
