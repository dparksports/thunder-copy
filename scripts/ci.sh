#!/bin/bash
# Local CI: debug build, full test suite, release build.
set -euo pipefail
cd "$(dirname "$0")/.."

echo ">> swift build (debug)"
swift build

echo ">> swift test"
swift test

echo ">> swift build (release)"
swift build -c release

echo ">> ci passed"
