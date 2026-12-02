#!/bin/sh
# Builds Halo.app with swiftc (no Xcode project, no dependencies).
#   ./build.sh          → build/Halo.app
#   ./build.sh install  → also replaces /Applications/Halo.app and opens it
set -e
cd "$(dirname "$0")"
APP=build/Halo.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target arm64-apple-macos13.0 \
  -o "$APP/Contents/MacOS/Halo" Sources/*.swift \
  -framework AppKit -framework IOKit -framework ServiceManagement
cp Info.plist "$APP/Contents/Info.plist"
for f in Resources/AppIcon.icns Resources/MenuBarIcon.pdf Resources/MenuBarIconOff.pdf; do
  if [ -f "$f" ]; then cp "$f" "$APP/Contents/Resources/"; fi
done
codesign --force --sign - "$APP"
echo "Built $APP"

if [ "$1" = "install" ]; then
  DEST=/Applications/Halo.app
  rm -rf "$DEST.new"
  cp -R "$APP" "$DEST.new"
  # Quit a running Halo first: it switches the logo off and gives lid sleep back on SIGTERM.
  # Only your own Halo processes: the root keeper is not yours to signal, and it gives sleep back by
  # itself the moment the app exits.
  ME=$(id -u)
  if pgrep -U "$ME" -x Halo >/dev/null 2>&1; then
    pkill -TERM -U "$ME" -x Halo || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -U "$ME" -x Halo >/dev/null 2>&1 || break; sleep 0.5; done
  fi
  # Swap in one move each: a half-copied app is never visible.
  rm -rf "$DEST.old"
  if [ -d "$DEST" ]; then mv "$DEST" "$DEST.old"; fi
  mv "$DEST.new" "$DEST"
  rm -rf "$DEST.old"
  open "$DEST"
  echo "Installed $DEST"
fi
