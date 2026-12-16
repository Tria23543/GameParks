# GameParks security notes

GameParks is a Moonlight-derived client for Sunshine/Apollo PCs,
including cloud/WAN PCs. This file records the network trust model,
the mitigations in place, and the protocol-inherited limitations
that cannot be fixed client-side without breaking pairing/streaming
with stock Sunshine/Apollo. It was written for the v2.63 network
audit (findings V1–V20, P1–P10); verification at that time was
static only — no build or live-host test was run for that change.

## Trust model

- **Pairing is the trust root.** During pairing the PC's TLS
  certificate is pinned (exact leaf match). After pairing, launch,
  resume, app list, clipboard and Apollo permission/server-command
  data are only accepted over pinned HTTPS; a missing or mismatched
  pin fails closed and never falls back to HTTP.
- **Discovery is unauthenticated.** mDNS, subnet scan and manual-add
  answers are sightings, not proof. A first-seen host is marked
  unverified: only its name/UUID/address are persisted, while MAC
  and local/external/IPv6 address claims are held back until pairing
  or a pinned-HTTPS answer verifies the record. Unverified hosts are
  labelled as such in the UI, and Wake-on-LAN to one asks first.
- **Certificate changes are explicit.** Re-pairing a PC that already
  has a pinned certificate shows the saved SHA-256 fingerprint and
  requires an explicit "I understand — pair again" before a new PIN
  is issued. The pinned fingerprint is also shown on the PC page.
- **Removing a PC** best-effort sends the protocol `/unpair` first;
  if the PC is off/unreachable, remove the phone in Sunshine's
  paired-devices list too.

## Pair safely (protocol limitations, V3/P1)

The Sunshine/Apollo pairing protocol itself is inherited and cannot
be strengthened by the client alone:

- Pairing stages run over **cleartext HTTP** with a **4-digit PIN**,
  and the pairing payload uses **AES-ECB**. Anyone on the path during
  pairing can observe/attack it. **Pair only on a network you trust**
  — ideally enter the PIN at `https://localhost:47990/pin` on the PC
  itself. Never pair over public Wi-Fi or an untrusted VPN exit.
- The client refuses a SHA-1 pairing downgrade for a host previously
  authenticated as generation 7+, validates the candidate server
  certificate's key strength/validity before pinning, and compares
  pairing secrets in constant time — but a first pairing with an old
  host still uses the protocol's legacy hash.
- `/unpair` is unauthenticated HTTP keyed by a constant, public
  client ID (protocol design). Anyone who can reach the PC's HTTP
  port can unpair clients (denial of service; no data exposure).
  **Do not port-forward Sunshine's HTTP port (47989) to the WAN.**
  For remote/cloud PCs prefer a VPN/Tailscale-style overlay, or
  restrict the port by firewall to your own addresses.

## Cleartext HTTP and ATS (V6)

`NSAllowsArbitraryLoads` is retained deliberately: discovery and
pairing are cleartext HTTP to a user-specified PC at an arbitrary
LAN/WAN/cloud IP or hostname, and ATS cannot wildcard IP/host
exceptions (`NSAllowsLocalNetworking` alone would break cloud PCs).
Every fixed external link in the app is HTTPS, redirects are
rejected, and post-pairing host traffic is pinned-HTTPS. The
residual exposure is the discovery/pairing phase above.

## Client identity (V7/V8)

- The client private key is **never persisted in plaintext**: it is
  derived in memory from the stored PKCS#12; any legacy `client.key`
  file is deleted once the P12 proves itself. The P12 password is
  the protocol's fixed `"limelight"` (inherited; the file itself is
  file-protected, 0600, backup-excluded, in Application Support).
- On tvOS the identity lives in the Keychain
  (after-first-unlock, this-device-only), migrating from
  `NSUserDefaults`; defaults remain only as a fallback if the
  Keychain is unavailable.
- One identity is shared across all paired PCs, and it is an
  exportable RSA key rather than a Secure-Enclave key: the
  Moonlight pairing/TLS protocol requires presenting this
  certificate and using the key for pairing payloads, so per-host
  or enclave identities would break pairing with stock hosts.
  Treat a lost/unlocked device as a paired device: unpair it on
  each PC.
- Pinned server certificates are trusted until re-pairing (no
  expiry enforcement after pinning — Sunshine certs are long-lived
  self-signed). Key strength/validity are checked at pairing; if a
  PC's certificate changes, the re-pair gate above applies.

## Streaming encryption (V20/P2)

- The launch/resume `sessionUrl0` is validated and normalised:
  scheme must be `rtsp`/`rtspenc`, port unprivileged, returned
  host/path discarded in favour of the configured PC. Plain
  `rtsp://` (unencrypted) is **refused for non-local PCs**; a
  missing session URL also fails remote launches rather than
  silently streaming in the clear.
- An `rtspenc://` session must advertise video+audio+control-v2
  encryption in DESCRIBE or the handshake fails — a stripped/
  downgraded DESCRIBE does not silently disable stream encryption.
- Residual: the RTSP leg itself is plain TCP; encryption relies on
  the negotiated stream keys. On an untrusted network, prefer a
  VPN overlay for the whole session.

## Discovery, polling, STUN (V10/V11/P5/P6)

- Automatic subnet scanning can be turned off in Settings
  ("Automatic network scan"); with no known PCs it runs once per
  launch, and the sweep is concurrency-bounded.
- Offline PCs are polled with backoff (up to 30 s, 60 s for
  never-paired sightings); external/WAN addresses are polled at a
  reduced cadence, and an unverified sighting's external address is
  not polled at all.
- Hostnames must resolve only to usable addresses (loopback,
  special, multicast and cloud-metadata results are refused, all
  answers checked). Residual: DNS is re-resolved by the URL loader,
  so a time-of-check/time-of-use rebinding window remains; the
  pinned certificate is what protects paired traffic.
- STUN public-address discovery can be turned off in Settings
  ("Find public address (STUN)"); results are cached for 10 minutes
  and spoofed non-public STUN server addresses are refused.
  Residual: with STUN on, DNS/STUN infrastructure learns the
  phone's public IP and timing — that is inherent to finding the
  external address.

## Clipboard and paste (V5/V13)

- Copy-from-PC writes the phone clipboard as local-only with a
  2-minute expiry (no Universal Clipboard sync).
- Pasting a multiline/long clipboard to the PC confirms first and
  offers "Paste without Enter"; newlines otherwise type Enter.

## Storage (V16)

- iOS: host database and identity live in Application Support
  (migrated from Documents), file-protected and backup-excluded.
- tvOS: the database persists via `NSUserDefaults` + Caches because
  tvOS offers no persistent Application Support; this is accepted
  for the tvOS build. The identity itself is in the Keychain.

## Build artifacts (V18)

- CI actions are pinned by commit SHA. The IPA is **unsigned by
  design** (it runs inside LiveContainer); a `.sha256` checksum is
  published alongside it so a downloaded artifact can be verified.
  Only install IPAs from the project's own CI/Codemagic runs and
  check the checksum when in doubt.
- The streaming engine (`moonlight-common`) and X1Kit are vendored
  in-tree (no git submodules); the weak upstream `SimpleStun.c` was
  removed so only the validated local STUN implementation ships.

## Reporting

This is a personal project. If you find a security issue, contact
the maintainer privately rather than publishing exploit details
against paired PCs.
