# Vendored (flattened) dependencies — provenance

Audit finding **B-03** (v2.63 build audit). This repo has **no git
submodules**: there are zero gitlink (mode 160000) entries in the index.
The trees below are ordinary tracked files copied ("flattened") into
this repo, so a plain clone builds with no submodule step. The old
`.gitmodules` files and the CI `submodules: recursive` /
`git submodule update` steps were no-ops and have been removed; this
file is now the single record of where the vendored code came from.

**Honest limit:** no upstream commit was recorded when these trees were
flattened, and none can be recovered from the tree itself. "Commit:
not recorded" below is a fact, not an omission in this document.
Restoring real gitlinks would require guessing a commit, so it was
deliberately not done. From the next deliberate update onward, the
exact upstream commit MUST be recorded here (procedure at the bottom).

All four trees entered this repo in its first commit (`49475cb`,
2026-11-24, "GameParks v1…"), inherited from the upstream Moonlight
iOS codebase. Local edits since then are part of this repo's history,
not upstream's — which is another reason a guessed pin would be wrong.

## Inventory

| Path in this repo | Upstream repo (per former `.gitmodules`) | Version evidence in tree | Upstream commit |
|---|---|---|---|
| `moonlight-common/moonlight-common-c/` | https://github.com/moonlight-stream/moonlight-common-c.git | No version file. Core GameStream client C library (`src/`, 34 files); README identifies it as the shared Moonlight core. | **Not recorded** |
| `moonlight-common/moonlight-common-c/enet/` | https://github.com/cgutman/enet.git (Moonlight fork — NOT stock ENet; see warning below) | **1.3.17** (`enet/include/enet/enet.h`: `ENET_VERSION_MAJOR/MINOR/PATCH` = 1/3/17) | **Not recorded** |
| `moonlight-common/moonlight-common-c/nanors/` | https://github.com/sleepybishop/nanors.git | No version found anywhere in the tree (Reed–Solomon FEC; `rs.c`, `rs16.c`, `rs16_afft.c`) | **Not recorded** |
| `X1Kit/` | https://github.com/cgutman/X1Kit.git (fork; original project is fizzyade/X1Kit per the badge in `X1Kit/README.md`) | No version. Swift 5, `Package.swift` swift-tools 5.1; compiled as a source file into both app targets, not consumed as an SPM package. Citrix X1 BLE mouse support. | **Not recorded** |

Also vendored in the same spirit, though never declared a submodule:
the rest of `moonlight-common/` (the `moonlight-common.xcodeproj`
wrapper) and the upstream Moonlight iOS app code in `Limelight/`
outside `Limelight/GameParks/` — GPLv3, see `LICENSE.txt`.

Not vendored: **OpenSSL** is an SPM dependency
(`github.com/krzyzanowskim/OpenSSL-Package.git`), pinned by
`Moonlight.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`
to version 3.6.3000, revision `a3809db22a45e3ff658377a24da252982a306b9b`.
Prebuilt binary libraries are documented separately in
[`libs/PROVENANCE.md`](libs/PROVENANCE.md).

## Warnings

- **ENet must stay the cgutman fork.** `moonlight-common-c/README.md`
  states it requires its specific bundled ENet (IPv6 + retransmission
  changes, breaking API/ABI vs stock ENet) and that linking another
  libenet crashes against recent hosts. Never "update" `enet/` from
  the stock ENet project.
- **Do not re-add `.gitmodules` or CI submodule steps** unless real
  gitlinks with pinned SHAs are restored at the same time. One model
  only: flattened + this file (current), or true submodules.
- Nested `.git` pointer files that may exist in a local checkout
  (`X1Kit/.git`, `moonlight-common/moonlight-common-c/.git`, …) are
  local leftovers, are not tracked, and point at module dirs that do
  not exist in a fresh clone. They can be deleted locally.

## Licence files present in tree

- `moonlight-common/moonlight-common-c/LICENSE.txt` — GPLv3.
- `moonlight-common/moonlight-common-c/enet/LICENSE` — MIT-style
  (Copyright 2002–2020 Lee Salzman).
- `moonlight-common/moonlight-common-c/nanors/LICENSE` — MIT
  (Copyright 2021 Joseph Calderon).
- `X1Kit/LICENSE.md` — MIT (Copyright 2019 Adrian Carpenter).

(Copies/notices for distribution live in `Licenses/`, which is
bundled into both app targets and readable in-app under
Settings → About → Open-source licences — B-17.)

## Updating a vendored tree (required procedure)

1. Clone the upstream repo separately; check out the exact commit or
   tag being adopted. Note its full SHA.
2. Diff upstream against the vendored copy first. Any local GameParks
   edits in the vendored tree must be identified and either kept
   (re-applied on top) or consciously dropped — never silently lost
   by overwriting.
3. Replace the tree, then update this file in the same commit: new
   version, **full upstream commit SHA**, date, and what local edits
   were re-applied.
4. Build and test on device before calling the update done; the
   streaming engine is the app.
