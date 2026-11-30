#!/usr/bin/env bash
# Type-checks the app without installing anything.
set -euo pipefail
REPO_ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null || (cd "$(dirname "$0")/.." && pwd))"
cd "$REPO_ROOT"
swiftc -typecheck -swift-version 5 -framework AppKit Sources/*.swift
plutil -lint Resources/Info.plist
echo "OK"
