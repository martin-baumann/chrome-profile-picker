#!/usr/bin/env bash
# Regenerates the README screenshots (docs/picker-dark.png, docs/picker-light.png)
# from the real picker with made-up demo profiles. Briefly shows the picker in
# the middle of the screen; don't move windows over it while it runs.
set -euo pipefail
REPO_ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null || (cd "$(dirname "$0")/.." && pwd))"
cd "$REPO_ROOT"

mkdir -p build docs
swiftc -O -swift-version 5 -framework AppKit Sources/*.swift -o build/ProfilePicker
for theme in dark light; do
  build/ProfilePicker --demo "$theme" "docs/picker-$theme.png"
  echo "Wrote docs/picker-$theme.png"
done
