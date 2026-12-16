#!/bin/sh
# B-06: verify the prebuilt static libraries in libs/ against the
# reviewed SHA-256 manifest (libs/SHA256SUMS) before building.
# A mismatch means a binary changed without a provenance review —
# see libs/PROVENANCE.md for the deliberate-refresh procedure.
# Runs on macOS (shasum) and Linux (sha256sum); no other deps.
set -eu

# Repo root = parent of this script's directory, so the check works
# from any working directory. $1 may override the root (used by tests).
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=${1:-$(dirname -- "$SCRIPT_DIR")}
cd "$ROOT"

MANIFEST="libs/SHA256SUMS"
if [ ! -f "$MANIFEST" ]; then
    echo "error: $MANIFEST not found (looked in $ROOT)" >&2
    exit 1
fi

# Also fail if an archive exists that the manifest does not list, so a
# new prebuilt binary cannot slip in unreviewed.
LISTED=$(grep -v '^#' "$MANIFEST" | grep -v '^$' | awk '{print $2}' | sort)
ON_DISK=$(find libs -name '*.a' -type f | sort)
if [ "$LISTED" != "$ON_DISK" ]; then
    echo "error: libs/*.a on disk do not match $MANIFEST entries:" >&2
    echo "--- in manifest, not on disk / on disk, not in manifest ---" >&2
    # comm needs sorted input; both lists are sorted above.
    printf '%s\n' "$LISTED" > /tmp/gp-listed.$$
    printf '%s\n' "$ON_DISK" > /tmp/gp-ondisk.$$
    comm -3 /tmp/gp-listed.$$ /tmp/gp-ondisk.$$ >&2 || true
    rm -f /tmp/gp-listed.$$ /tmp/gp-ondisk.$$
    exit 1
fi

# Feed only checksum lines (strip manifest comments) so both GNU
# sha256sum and macOS shasum parse the same input.
if command -v sha256sum >/dev/null 2>&1; then
    grep -v '^#' "$MANIFEST" | grep -v '^$' | sha256sum --quiet -c -
elif command -v shasum >/dev/null 2>&1; then
    grep -v '^#' "$MANIFEST" | grep -v '^$' | shasum -a 256 -c - >/dev/null
else
    echo "error: neither sha256sum nor shasum found" >&2
    exit 1
fi

echo "Prebuilt libraries OK: $(printf '%s\n' "$ON_DISK" | wc -l | tr -d ' ') archives match $MANIFEST"
