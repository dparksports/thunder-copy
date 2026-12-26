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

Native Mac app (with Apple HIG polish pass) + CLI.

ThunderCopy.app
- One window with unified toolbar, live link diagnostics popover, and drag-to-Applications .dmg installer.
- Menu bar extra for ambient Thunderbolt readiness, active transfer progress, quick Finder paste (⌘V / ⇧⌘V), and background receiving.
- Finder integration via Dock icon drops and Finder Services ("Send with ThunderCopy").
- Tactile drag-target highlighting on the drop zone, selection list, and nearby Macs, plus hardware-accurate Mac SF Symbols.
- Dock tile progress bar, native completion notifications with "Show in Finder", optional system sounds, and VoiceOver announcements.
- First contact shows the same six-digit code on both screens. After that the two Macs are paired and transfers go through without prompts.
- Incoming files ask first: who sent them, what and how big, where they'll be saved (with available disk space), with Decline always one click away.
- Tabbed Settings (⌘,): General, Trusted Macs (with confirmation before forgetting), and Network diagnostics (with optional bare-metal wired mode to skip AES-GCM over Thunderbolt/Ethernet while keeping pairing and SHA-256 verification).

Command line
- thundercopy status | list | send [--no-encrypt] | receive [--allow-unencrypted] | unpair.

Both
- Encrypted peer-to-peer transfers: X25519 key exchange, Ed25519 identities, a six-digit pairing code on first contact (committed nonce exchange), AES-GCM records with strict per-direction counters.
- Thunderbolt Bridge–first path selection (IOKit + ifconfig + SystemConfiguration), Bonjour discovery with direct-IP fallback.
- Folders, symlinks, permissions, creation/modification dates and Finder tags are preserved. Existing files are never overwritten; name collisions get "name 2".
- Content-keyed resume: an interrupted transfer continues from the verified bytes.
- 58 tests, including two full app instances transferring over loopback (encrypted and bare-metal wired).

Binaries: macOS 14+, Apple silicon. The app is signed ad hoc — if macOS warns when you open a downloaded copy, Control-click it once and choose Open. The first launch asks for Local Network access; allow it so the other Mac appears. Verify with the .sha256 files.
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
