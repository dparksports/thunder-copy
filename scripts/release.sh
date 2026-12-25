#!/bin/bash
# Builds, tests, packages and tags a release with a date version (CalVer: vYYYY.MM.DD).
#
#   scripts/release.sh          local only: CI + release build + dist/ artifacts + annotated tag
#   scripts/release.sh --push   also push the branch and tag, and create a GitHub release with gh
#
# Artifacts land in dist/: a zip of the `thundercopy` CLI (arm64) plus release notes.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="v$(date +%Y.%m.%d)"
PUSH=0
[ "${1:-}" = "--push" ] && PUSH=1

echo ">> version: $VERSION"
./scripts/ci.sh

echo ">> packaging"
rm -rf dist
mkdir -p dist
cp .build/release/thundercopy dist/thundercopy
(cd dist && zip -q "thundercopy-$VERSION-macos-arm64.zip" thundercopy)
shasum -a 256 "dist/thundercopy-$VERSION-macos-arm64.zip" > "dist/thundercopy-$VERSION-macos-arm64.zip.sha256"

cat > dist/notes.md <<EOF
ThunderCopy $VERSION

- Encrypted peer-to-peer transfers: X25519 key exchange, Ed25519 identities, a
  six-digit pairing code on first contact (committed nonce exchange), AES-GCM
  records with strict per-direction counters.
- Thunderbolt Bridge–first path selection (IOKit + ifconfig + SystemConfiguration),
  Bonjour discovery with direct IP fallback.
- Folders, symlinks, permissions, creation/modification dates and Finder tags are
  preserved. Existing files are never overwritten; name collisions get "name 2".
- Content-keyed resume: an interrupted transfer continues from the verified bytes.
- CLI: thundercopy status | list | send | receive | unpair.

Binary: macOS 14+, arm64. Verify with the .sha256 file.
EOF

if git rev-parse -q --verify "refs/tags/$VERSION" >/dev/null 2>&1; then
    echo ">> tag $VERSION already exists; leaving it alone"
else
    git tag -a "$VERSION" -m "ThunderCopy $VERSION"
fi

if [ "$PUSH" = 1 ]; then
    echo ">> pushing and creating the GitHub release"
    git push origin HEAD
    git push origin "refs/tags/$VERSION"
    gh release create "$VERSION" "dist/thundercopy-$VERSION-macos-arm64.zip" \
        --title "ThunderCopy $VERSION" --notes-file dist/notes.md
else
    echo ">> local release ready in dist/"
    echo "   publish later with: scripts/release.sh --push   (needs a git remote and gh)"
fi
