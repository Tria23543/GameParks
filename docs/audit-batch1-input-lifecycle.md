# Audit Batch 1 — input (IN-03…IN-40) + lifecycle (M1–M17, L1–L9)

Fixes for the v2.63 audit (`pass-input.md`, `pass-lifecycle.md`), on top of
`8741a39` (IN-02, H1, H2). IN-01 (version) is the coordinator's: this branch
already carries 2.63 build 67 and nothing here touches version or bundle ID.
Nothing was removed; every new behaviour defaults to the shipped behaviour
unless the finding itself was the shipped behaviour being wrong (slide-off
release, radial dead zone, uniform pointer scale, FPS counting, guide button).

This file records the findings that are **accepted / protocol-limited /
already fixed**, with the reason. Everything not listed here was implemented
in code (see the commit messages and `Audit IN-xx` / `Audit Mx` comments).

## Already fixed by the v2.63 safe set (verified in code, not redone)

- **IN-08** layout export/import (JSON, validated, confirm-before-apply).
  Reset-all positions was the remaining piece and is now in Settings.
- **IN-09** vibration intensity, pad rumble scaling, opt-in phone rumble,
  0% = off.
- Dead-zone/sensitivity sliders (**IN-04** base), per-game layout/opacity/
  size/positions (**IN-23** base), host profiles (**IN-23** base).
- **IN-40** haptic engine recreation/retry. The remaining pieces (default-
  locality fallback, per-motor sharpness) are now implemented.

## Accepted / documented

- **IN-03** OSC geometry in file-static globals. The editor preview and the
  live controls are never on screen together, and geometry is recomputed on
  every show/refresh before any hit-test reads it. Moving ~30 globals to
  ivars would touch every draw/hit-test path for no reachable gain. The
  stale-stick-radius case (size change while sticks hidden) is fixed.
- **IN-04** full button remapping is not implemented. Swap A/B+X/Y, invert-Y,
  response curve, dead zone and sensitivity cover the common cases; arbitrary
  remapping belongs in the host/game (Steam Input / Sunshine) where it also
  applies to physical pads. A client-side remap table would need its own UI,
  persistence and per-game story — a feature, not a safe minimal fix.
- **IN-16** micro/non-extended gamepads: Settings now says the pad is
  connected but unsupported instead of silence. Full micro-pad play is not
  implemented (no extended profile = no sticks/triggers to map); the
  `AutoGCGamepad` complement path is kept, not removed.
- **IN-21** OSC geometry stays full-view: saved moved positions are fractions
  of the full view, and insetting to the safe area would shift every saved
  layout. Layout now refreshes on safe-area changes as well as size changes.
- **IN-22** editor numeric adjust / undo / per-group reset are not
  implemented (reset-all and per-arrangement reset exist; guide Y now follows
  Start). Numeric entry on a phone-sized editor is a feature-sized UI change.
- **IN-23** host profiles do not bundle moved positions: positions are
  global/per-game by design, not per-PC. Everything else (level, swap, multi,
  keyboard mode) now bundles.
- **IN-25** Select/Special chords and the quit combo stay always-on (hosts
  and games rely on Select/Special existing); they are now documented in
  Settings → Controls. No disable/remap.
- **IN-26** Menu-but-no-Options pads keep the legacy `controllerPausedHandler`
  path: sampling `buttonMenu` directly would double-fire on legacy MFi pads,
  and no API reliably tells legacy from modern.
- **IN-27** absolute touch still forces OSC off: pointer taps and OSC buttons
  would fight over the same touches. Two-finger scroll and middle-click are
  implemented; the double-tap dead zone is smaller.
- **IN-28** pinch-to-zoom is not synthesised (guessing Ctrl+scroll would
  misfire in games). Horizontal scroll implemented; drag hold 650→450 ms.
- **IN-29** the three-finger keyboard gesture still counts mouse touches
  only — counting OSC-claimed fingers reintroduces mixed OSC+mouse phantom
  gestures. Palm radius is now tunable (Settings → Palm rejection).
- **IN-30** mouse buttons beyond X2: the protocol/gate button range ends at
  X2. Sensitivity now applies to relative touch, GCMouse and X1.
- **IN-31** host Caps Lock state cannot be read back; PC-keyboard labels are
  a local assumption that now resets with the keyboard.
- **IN-33** typed text still assumes a US host layout by default (keystrokes
  are what games/password fields accept); "Paste exact text" opts into UTF-8.
- **IN-36** no input test target exists in the project. Adding one blind
  (no Xcode build in this environment) risks breaking the one-IPA build;
  the pure-logic pieces (radial dead zone, trigger encoding, stats clamping)
  are small, commented, and covered by the manual checklist below. A test
  target should be added when a build can verify it.
- **IN-39** media-transport/vendor keys stay dropped+logged: they are
  consumer-page usages with no certain GCKeyCode route. Keyboard-page
  mute/volume are mapped. Globe→Escape keeps its distinct internal identity.
- **M1** frame submission stays on the main thread (display layer + OSC
  geometry are main-confined), bounded to ~8 ms of submissions per display
  tick with an autorelease pool per frame.
- **M2** per-frame malloc+copy stays: ownership transfers to CMBlockBuffer
  (which `free()`s it) and a dozen failure paths `free()` directly; a pool
  needs every path converted plus a custom block source, and a missed path
  is a use-after-free in the decode path. Same-size malloc is thread-cache
  cheap.
- **M3** host objects are still shared instances; background populate/state
  writes and main-thread signature reads are now serialised per host, stats
  and HDR metadata are lock-guarded. Full main-confinement of host mutation
  is a larger refactor.
- **M4** auto-reconnect is bounded (3 attempts, 1.5/3/6 s, 30 s stable
  resets) and foreground-only. Launch failures, graceful/protected/frame-
  conversion endings, power actions and modal-covered screens stay manual.
- **L9** backgrounding still disconnects immediately: iOS suspends the app,
  the host session stays resumable, and holding a stream alive in the
  background burns host/battery. Foreground transient drops are M4's job.

## Manual checklist for the device verdict (IN-36)

1. OSC: slide off LT/RT/LB/RB/Start/Back — each releases; slide back re-engages.
2. Stick feel: small diagonal moves smoothly from centre (no jump); curve and
   invert-Y settings change feel; physical pad unchanged until a slider moves.
3. Stick click Hold mode: hold centre = sprint held; Tap mode unchanged.
4. Analog triggers on: slide up/down on LT changes pressure (driving game).
5. Guide button sends Special. PS5 layout announces as PS pad (host overlay).
6. Paste >256 chars and >4096 chars: chunked, truncation announced.
7. PC keyboard: numpad row, Ins/PrtSc/ScrLk/Pause/NumLk, hold Backspace repeats,
   two fingers on one key, Caps resets on reopen. Toolbar toggle lit when held.
8. Relative touch: diagonal speed even; two-finger horizontal scroll.
   Absolute: two-finger scroll, two-finger tap = middle click.
9. Per-game level/touch/swap/multi apply only to that game; panel level works
   mid-stream; host profile switch restores level/swap/multi/keyboard.
10. Drop the network mid-stream (Wi-Fi off/on): reconnects within 3 attempts
    with the "reconnecting (n/3)" label; End Stream during it still exits.
11. Stats overlay FPS drops when frames drop; stale stats disappear after a
    dead connection instead of freezing.
12. Box art: library covers re-decode after a stream (cache shed at start).
