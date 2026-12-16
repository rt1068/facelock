#!/bin/bash
# Updates FaceLock to the newest version. Keeps your face scans, password and settings.
# Easiest way to run it (works for installing too):
#   bash <(curl -fsSL https://raw.githubusercontent.com/rt1068/facelock/main/get.sh)
set -e

SRC="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/FaceLock.app"
BIN="$APP/Contents/MacOS/facelock"
LABEL="com.roccotroy.facelock"
LA="$HOME/Library/LaunchAgents/$LABEL.plist"
BUILD="$(mktemp -d)"

if [ ! -d "$APP" ] || [ ! -f "$LA" ]; then
  echo "FaceLock isn't installed yet - running the installer instead."
  exec bash "$SRC/install_facelock.sh"
fi

echo "== Building the new version =="
if ! swiftc -O "$SRC/facelock.swift" -o "$BUILD/facelock" 2> "$BUILD/errors.txt"; then
  tail -20 "$BUILD/errors.txt"
  if grep -q "SDK is not supported by the compiler" "$BUILD/errors.txt" && [ -d /Applications/Xcode.app ]; then
    echo
    echo "Fix: paste this, type your Mac password, then run the update again:"
    echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  fi
  echo
  echo "Build failed - your current FaceLock is still running."
  exit 1
fi
echo "Built. (If this had failed, your old FaceLock would still be running.)"

echo
echo "== Swapping it in =="
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -x facelock 2>/dev/null || true
cp "$BUILD/facelock" "$BIN"
mkdir -p "$APP/Contents/Resources"
rm -rf "$APP/Contents/Resources/FaceEmbed.mlmodelc"
echo "Installing the face-recognition model..."
xcrun coremlcompiler compile "$SRC/FaceEmbed.mlpackage" "$APP/Contents/Resources/" > /dev/null

echo "Installing the logo..."
SET="$BUILD/FaceLock.iconset"
mkdir -p "$SET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$SRC/FaceLock-icon.png" --out "$SET/icon_${s}x${s}.png" > /dev/null
  sips -z $((s*2)) $((s*2)) "$SRC/FaceLock-icon.png" --out "$SET/icon_${s}x${s}@2x.png" > /dev/null
done
iconutil -c icns "$SET" -o "$APP/Contents/Resources/FaceLock.icns"
P="$APP/Contents/Info.plist"
plutil -replace CFBundleIconFile -string FaceLock "$P"
plutil -replace CFBundleDisplayName -string FaceLock "$P"
plutil -replace CFBundleShortVersionString -string 2.0 "$P"

xattr -cr "$APP"
codesign --force --deep -s - "$APP"
touch "$APP"
"$BIN" --check-model || { echo "The face model failed to load."; exit 1; }

if "$BIN" --needs-scan; then
  echo
  echo "== One quick face scan needed =="
  read -r -p "Sit like you normally do and press Enter to start..."
  "$BIN" --enroll
fi

if ! "$BIN" --check-setup; then
  echo "Setup check FAILED. Send this to whoever gave you FaceLock:"
  tail -5 "$HOME/Library/Logs/FaceLock.log"
  exit 1
fi

echo
echo "Click Allow if a camera popup appears."
open -W "$APP" --args --grant-camera

launchctl bootstrap "gui/$(id -u)" "$LA"
killall Dock 2>/dev/null || true
echo
echo "FaceLock updated. Click the lock in your menu bar, then Settings…"
echo "It's doing a quick face check right now, so look at the camera."
