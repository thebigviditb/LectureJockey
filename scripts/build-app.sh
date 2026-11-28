#!/bin/bash
# Builds LectureJockey.app, signs it with this Mac's local certificate (see
# make-signing-cert.sh) and installs it to ~/Applications.
#
#   scripts/build-app.sh             build, sign and install (quits a running copy first)
#   scripts/build-app.sh --no-install build and sign into .build/LectureJockey.app only
#
# Signing with the same certificate every time keeps the app's identity stable, so macOS
# keeps the permissions it was given (controlling Chrome and QuickTime, system audio).
set -euo pipefail
cd "$(dirname "$0")/.."

CERT="LectureJockey Local Signing"
ID="io.github.thebigviditb.lecturejockey"
APP=".build/LectureJockey.app"
DEST="$HOME/Applications/LectureJockey.app"

swift build -c release
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/lecturejockey "$APP/Contents/MacOS/lecturejockey"
cp scripts/Info.plist "$APP/Contents/Info.plist"

if security find-certificate -c "$CERT" >/dev/null 2>&1; then
  codesign --force --sign "$CERT" --identifier "$ID" "$APP"
else
  echo "warning: no '$CERT' certificate (run scripts/make-signing-cert.sh); signing ad hoc," >&2
  echo "         so macOS will ask for permissions again after every rebuild" >&2
  codesign --force --sign - --identifier "$ID" "$APP"
fi
codesign --verify "$APP"

if [ "${1:-}" != "--no-install" ]; then
  pkill -f "$DEST/Contents/MacOS/lecturejockey" 2>/dev/null || true
  mkdir -p "$HOME/Applications"
  # Replace the files in place rather than the folder, so it stays the same app.
  mkdir -p "$DEST"
  rsync -a --delete "$APP/" "$DEST/"
  echo "installed $DEST"
fi
