#!/usr/bin/env bash
# Builds Profile Picker for Chrome and installs it to ~/Applications.
#
#   ./scripts/build.sh                 build + install (restarts it if running)
#   ./scripts/build.sh --make-default  also ask macOS to make it the default browser
set -euo pipefail
REPO_ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null || (cd "$(dirname "$0")/.." && pwd))"
cd "$REPO_ROOT"

APP="$HOME/Applications/Profile Picker for Chrome.app"
EXE="ProfilePicker"
BUILD="$REPO_ROOT/build"
mkdir -p "$BUILD"

swiftc -O -swift-version 5 -framework AppKit Sources/*.swift -o "$BUILD/$EXE"

pkill -x "$EXE" 2>/dev/null || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BUILD/$EXE" "$APP/Contents/MacOS/$EXE"
cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"
echo "Installed $APP"

if [[ "${1:-}" == "--make-default" ]]; then
  open -a "$APP" --args --make-default
  echo "macOS will ask you to confirm the new default browser."
fi
