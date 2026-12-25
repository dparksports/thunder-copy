#!/bin/bash
# Builds, tests, packages and tags a release with a date version (CalVer: vYYYY.MM.DD,
# suffixed .2, .3… when the day's tag is already taken).
#
#   scripts/release.sh              local only: CI + release build + dist/ artifacts + annotated tag
#   scripts/release.sh --push       also push the branch and the tag
#   scripts/release.sh v2026.12.26  an explicit version instead of today's date
#
# Artifacts land in dist/: a zip of the ThunderCopy.app bundle and of the `thundercopy`
# CLI (arm64), each with a SHA-256, plus release notes.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=""
PUSH=0
for arg in "$@"; do
    case "$arg" in
        --push) PUSH=1 ;;
        *) VERSION="$arg" ;;
    esac
done
[ -n "$VERSION" ] || VERSION="v$(date +%Y.%m.%d)"

# A same-day re-release gets a serial: v2026.12.25.2, v2026.12.25.3, …
base="$VERSION"
serial=2
while git rev-parse -q --verify "refs/tags/$VERSION" >/dev/null 2>&1; do
    VERSION="$base.$serial"
    serial=$((serial + 1))
done

echo ">> version: $VERSION"
./scripts/ci.sh

echo ">> packaging"
rm -rf dist
mkdir -p dist
cp .build/release/thundercopy dist/thundercopy
(cd dist && zip -q "thundercopy-$VERSION-macos-arm64.zip" thundercopy)
shasum -a 256 "dist/thundercopy-$VERSION-macos-arm64.zip" > "dist/thundercopy-$VERSION-macos-arm64.zip.sha256"

scripts/build-app.sh "$VERSION"

cat > dist/notes.md <<EOF
ThunderCopy $VERSION

First release with the native Mac app.

ThunderCopy.app (new)
- One window: drop files or folders on it, or press ⌘O, then click Send next to
  the other Mac.
- First contact shows the same six-digit code on both screens. After that the
  two Macs are paired and transfers go through without prompts.
- Incoming files ask first: who sent them, what and how big, where they'll be
  saved, with Decline always one click away. Accept is switched off when the
  disk can't hold the transfer.
- The status line says what's going on in plain words and what to do next,
  including a button that opens the right System Settings pane when Local
  Network access is missing.
- Progress in human terms: "812 MB of 1.2 GB · About 10 seconds remaining".
  Failures say what to do about it, and Try Again continues from where a
  transfer stopped. Nothing is ever overwritten; a cancelled transfer keeps
  nothing.
- Settings (⌘,): the name other Macs see, where received files go, trusted Macs.
- The app keeps running with its window closed and brings the window forward
  when files arrive, and keeps the Mac awake while a transfer is running.

Command line
- thundercopy status | list | send | receive | unpair, as before.

Both
- Encrypted peer-to-peer transfers: X25519 key exchange, Ed25519 identities, a
  six-digit pairing code on first contact (committed nonce exchange), AES-GCM
  records with strict per-direction counters.
- Thunderbolt Bridge–first path selection (IOKit + ifconfig + SystemConfiguration),
  Bonjour discovery with direct-IP fallback.
- Folders, symlinks, permissions, creation/modification dates and Finder tags are
  preserved. Existing files are never overwritten; name collisions get "name 2".
- Content-keyed resume: an interrupted transfer continues from the verified bytes.
- 54 tests, including two full app instances transferring over loopback.

Binaries: macOS 14+, Apple silicon. The app is signed ad hoc — if macOS warns
when you open a downloaded copy, Control-click it once and choose Open. The
first launch asks for Local Network access; allow it so the other Mac appears.
Verify with the .sha256 files.
EOF

git tag -a "$VERSION" -m "ThunderCopy $VERSION"

if [ "$PUSH" = 1 ]; then
    echo ">> pushing"
    git push origin HEAD
    git push origin "refs/tags/$VERSION"
else
    echo ">> local release ready in dist/"
    echo "   push later with: git push origin HEAD && git push origin refs/tags/$VERSION"
fi
