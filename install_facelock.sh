#!/bin/bash
# FaceLock installer.
# Easiest way to run it:
#   bash <(curl -fsSL https://raw.githubusercontent.com/rt1068/facelock/main/get.sh)
set -e

SRC="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/FaceLock.app"
BIN="$APP/Contents/MacOS/facelock"
LABEL="com.roccotroy.facelock"
LA="$HOME/Library/LaunchAgents/$LABEL.plist"
BUILD="$(mktemp -d)"

bold() { printf "\n\033[1m%s\033[0m\n" "$1"; }

build_app() {
  echo "Building FaceLock (takes about a minute)..."
  if ! swiftc -O "$SRC/facelock.swift" -o "$BUILD/facelock" 2> "$BUILD/errors.txt"; then
    tail -20 "$BUILD/errors.txt"
    if grep -q "SDK is not supported by the compiler" "$BUILD/errors.txt" && [ -d /Applications/Xcode.app ]; then
      echo
      echo "Fix: paste this, type your Mac password, then run the installer again:"
      echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    fi
    echo
    echo "Build failed - send the lines above to whoever gave you FaceLock."
    exit 1
  fi
}

make_icon() {
  local set="$BUILD/FaceLock.iconset"
  mkdir -p "$set"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$SRC/FaceLock-icon.png" --out "$set/icon_${s}x${s}.png" > /dev/null
    sips -z $((s*2)) $((s*2)) "$SRC/FaceLock-icon.png" --out "$set/icon_${s}x${s}@2x.png" > /dev/null
  done
  iconutil -c icns "$set" -o "$APP/Contents/Resources/FaceLock.icns"
}

clear
cat <<'BANNER'

   ███████╗ █████╗  ██████╗███████╗██╗      ██████╗  ██████╗██╗  ██╗
   ██╔════╝██╔══██╗██╔════╝██╔════╝██║     ██╔═══██╗██╔════╝██║ ██╔╝
   █████╗  ███████║██║     █████╗  ██║     ██║   ██║██║     █████╔╝
   ██╔══╝  ██╔══██║██║     ██╔══╝  ██║     ██║   ██║██║     ██╔═██╗
   ██║     ██║  ██║╚██████╗███████╗███████╗╚██████╔╝╚██████╗██║  ██╗
   ╚═╝     ╚═╝  ╚═╝ ╚═════╝╚══════╝╚══════╝ ╚═════╝  ╚═════╝╚═╝  ╚═╝
          Your face unlocks your Mac. Anyone else sees ACCESS DENIED.

BANNER

bold "== Step 1 of 6: Build the app =="
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -x facelock 2>/dev/null || true
build_app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/facelock" "$BIN"
echo "Installing the face-recognition model..."
xcrun coremlcompiler compile "$SRC/FaceEmbed.mlpackage" "$APP/Contents/Resources/" > /dev/null
make_icon
P="$APP/Contents/Info.plist"
plutil -create xml1 "$P"
plutil -insert CFBundleExecutable -string facelock "$P"
plutil -insert CFBundleIdentifier -string "$LABEL" "$P"
plutil -insert CFBundleName -string FaceLock "$P"
plutil -insert CFBundleDisplayName -string FaceLock "$P"
plutil -insert CFBundleIconFile -string FaceLock "$P"
plutil -insert CFBundlePackageType -string APPL "$P"
plutil -insert CFBundleShortVersionString -string 2.0 "$P"
plutil -insert LSUIElement -bool YES "$P"
plutil -insert NSCameraUsageDescription -string "FaceLock checks that it's you when you unlock your Mac." "$P"
xattr -cr "$APP"
codesign --force --deep -s - "$APP"
"$BIN" --check-model || { echo "The face model failed to load."; exit 1; }
echo "Built."

bold "== Step 2 of 6: Your name =="
DEFAULT_NAME="$(id -F 2>/dev/null | awk '{print $1}')"
read -r -p "What's your first name? [${DEFAULT_NAME}] " NAME
NAME="${NAME:-$DEFAULT_NAME}"
NAME="$(printf '%s' "$NAME" | tr -cd '[:alnum:] _-' | sed 's/^ *//;s/ *$//')"
[ -n "$NAME" ] || NAME="Me"
"$BIN" --set-name "$NAME"

bold "== Step 3 of 6: Teach it your face =="
echo "About a minute: front, left, right, up, down, closer, farther and expressions."
echo "Sit like you normally do at your Mac, in decent light, and follow the prompts."
read -r -p "Press Enter to start..."
"$BIN" --reset-face --profile "$NAME" > /dev/null
"$BIN" --enroll --profile "$NAME"

bold "== Step 4 of 6: Pick your unlock password =="
echo "You'll type this on the lock screen if FaceLock ever doesn't recognize you."
"$BIN" --set-password

bold "== Step 5 of 6: Camera permission + test =="
echo "Click Allow if a camera popup appears."
open -W "$APP" --args --grant-camera
if ! "$BIN" --check-setup; then
  echo "Setup check FAILED. Send this to whoever gave you FaceLock:"
  tail -5 "$HOME/Library/Logs/FaceLock.log"
  exit 1
fi
echo
echo "Now a test: the ACCESS DENIED screen will appear. Type your password and press Enter."
echo "(Test mode: Esc also closes it if anything goes wrong.)"
read -r -p "Press Enter to start the test..."
open -W "$APP" --args --test-lock
read -r -p "Did your password unlock it? (y/n) " ok
if [ "$ok" != "y" ]; then
  echo "Stopping here so you can't get locked out. Run the installer again to retry."
  exit 1
fi

bold "== Step 6 of 6: Turn it on =="
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$LA" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$LA"

bold "FaceLock is on, $NAME."
echo "- It checks your face when you log in, unlock, and every few minutes."
echo "- The lock icon in your menu bar (top right) turns it on/off and opens Settings."
echo "- If it ever misses you, just type your password."
echo "It's doing a first check right now, so look at the camera."
