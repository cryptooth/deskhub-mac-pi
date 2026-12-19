#!/bin/bash
# Build DeskHub.app (menu-bar app) into macos-app/build/.
#   scripts/build-app.sh            build
#   scripts/build-app.sh --install  also copy to /Applications (else ~/Applications) and open it
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
# Assemble and sign outside the checkout: a synced folder (iCloud Documents) adds
# extended attributes that codesign refuses ("resource fork, Finder information...").
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/deskhub-app.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
APP=$STAGE/DeskHub.app

swift build -c release --product DeskHub
swift build -c release --product deskhub-hook
BIN=$(swift build -c release --show-bin-path)/DeskHub
HOOK=$(swift build -c release --show-bin-path)/deskhub-hook

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DeskHub"
cp "$HOOK" "$APP/Contents/MacOS/deskhub-hook"   # Claude Code hook command
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Info.plist is shared with the Xcode project, which fills in the bundle id.
plutil -replace CFBundleIdentifier -string com.kayhanbelek.deskhub "$APP/Contents/Info.plist"
# ...and the version, from the project's MARKETING_VERSION / CURRENT_PROJECT_VERSION.
PBX=DeskHub.xcodeproj/project.pbxproj
plutil -replace CFBundleShortVersionString -string "$(sed -n 's/.*MARKETING_VERSION = \(.*\);/\1/p' $PBX | head -1)" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$(sed -n 's/.*CURRENT_PROJECT_VERSION = \(.*\);/\1/p' $PBX | head -1)" "$APP/Contents/Info.plist"
cp Resources/MenuBarIconTemplate.png Resources/MenuBarIconTemplate@2x.png "$APP/Contents/Resources/"
# The settings page (served by the app) and the board's fonts for its preview.
rm -rf "$APP/Contents/Resources/settings" && cp -R Resources/settings "$APP/Contents/Resources/settings"
mkdir -p "$APP/Contents/Resources/settings/fonts"
cp ../firmware/main/fonts/*.ttf ../firmware/main/fonts/*.txt "$APP/Contents/Resources/settings/fonts/"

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
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/deskhub-hook"
codesign --force --sign - --timestamp=none "$APP"
# A ".noindex" folder keeps Spotlight from offering this copy next to the installed one.
OUT=build.noindex
rm -rf build   # older builds went here
mkdir -p "$OUT"
rm -rf "$OUT/DeskHub.app"
ditto --norsrc --noextattr "$APP" "$OUT/DeskHub.app"
echo "built $ROOT/$OUT/DeskHub.app"

if [[ "${1:-}" == "--install" ]]; then
  DEST=/Applications
  [[ -w "$DEST" ]] || { DEST="$HOME/Applications"; mkdir -p "$DEST"; }
  # Quit politely so the app stops its companion (a bare SIGTERM would orphan it).
  if pgrep -x DeskHub >/dev/null; then
    osascript -e 'tell application id "com.kayhanbelek.deskhub" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do pgrep -x DeskHub >/dev/null || break; sleep 0.1; done
    pkill -x DeskHub 2>/dev/null || true
  fi
  rm -rf "$DEST/DeskHub.app"
  # Only one installed copy: drop the one an older install put in ~/Applications.
  [[ "$DEST" != "$HOME/Applications" ]] && rm -rf "$HOME/Applications/DeskHub.app"
  ditto --norsrc --noextattr "$APP" "$DEST/DeskHub.app"
  open "$DEST/DeskHub.app"
  echo "installed $DEST/DeskHub.app"
fi
