#!/bin/bash
# Turns FaceLock off and removes it:  bash ~/Downloads/uninstall_facelock.sh
LABEL="com.roccotroy.facelock"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
pkill -x facelock 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf /Applications/FaceLock.app
read -r -p "Also delete your saved face and password? (y/n) " a
if [ "$a" = "y" ]; then rm -rf "$HOME/Library/Application Support/FaceLock"; fi
echo "FaceLock removed."
