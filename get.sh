#!/bin/bash
# FaceLock - one-line install or update:
#   bash <(curl -fsSL https://raw.githubusercontent.com/rt1068/facelock/main/get.sh)
set -e
REPO="rt1068/facelock"

if [ "$(uname)" != "Darwin" ]; then
  echo "FaceLock only works on a Mac."
  exit 1
fi
MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
if [ "$MAJOR" -lt 13 ]; then
  echo "FaceLock needs macOS 13 (Ventura) or newer. This Mac has $(sw_vers -productVersion)."
  exit 1
fi

if ! xcrun --find swiftc > /dev/null 2>&1 || ! xcrun --find coremlcompiler > /dev/null 2>&1; then
  echo "FaceLock needs Apple's free developer tools to build itself."
  echo "A window will pop up - click Install and wait for it to finish (a few minutes)."
  echo "Then paste the same FaceLock command again."
  xcode-select --install 2> /dev/null || true
  exit 0
fi

TMP="$(mktemp -d)"
echo "Downloading the newest FaceLock..."
curl -fsSL "https://github.com/$REPO/archive/refs/heads/main.tar.gz" | tar xz -C "$TMP"
DIR="$TMP/facelock-main"

if [ -d /Applications/FaceLock.app ] && [ -f "$HOME/Library/LaunchAgents/com.roccotroy.facelock.plist" ]; then
  echo "FaceLock is already installed - updating it. Your face and password stay."
  bash "$DIR/update_facelock.sh"
else
  bash "$DIR/install_facelock.sh"
fi
