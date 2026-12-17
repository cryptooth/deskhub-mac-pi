#!/bin/bash
# Build DeskHub.app (menu-bar app) into macos-app/build/.
#   scripts/build-app.sh            build
#   scripts/build-app.sh --install  also copy to ~/Applications and open it
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
# Assemble and sign outside the checkout: a synced folder (iCloud Documents) adds
# extended attributes that codesign refuses ("resource fork, Finder information...").
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/deskhub-app.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
APP=$STAGE/DeskHub.app

swift build -c release --product DeskHub
BIN=$(swift build -c release --show-bin-path)/DeskHub

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DeskHub"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/MenuBarIconTemplate.png Resources/MenuBarIconTemplate@2x.png "$APP/Contents/Resources/"

# AppIcon.icns from the 1024 px master.
ICONSET=$STAGE/AppIcon.iconset
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"
xattr -cr "$APP"

# Ad-hoc signature: enough to run on this Mac and for launch-at-login.
codesign --force --sign - --timestamp=none "$APP"
mkdir -p build
rm -rf build/DeskHub.app
ditto --norsrc --noextattr "$APP" build/DeskHub.app
echo "built $ROOT/build/DeskHub.app"

if [[ "${1:-}" == "--install" ]]; then
  DEST="$HOME/Applications"
  mkdir -p "$DEST"
  pkill -x DeskHub 2>/dev/null || true
  rm -rf "$DEST/DeskHub.app"
  ditto --norsrc --noextattr "$APP" "$DEST/DeskHub.app"
  open "$DEST/DeskHub.app"
  echo "installed $DEST/DeskHub.app"
fi
