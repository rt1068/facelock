<p align="center"><img src="FaceLock-icon.png" width="160" alt="FaceLock logo"></p>

<h1 align="center">FaceLock</h1>
<p align="center"><b>Your face unlocks your Mac. Anyone else sees ACCESS DENIED.</b></p>

FaceLock uses your Mac's camera and a real face-recognition model to check that it's you, when you log in, when you unlock, and every few minutes while your Mac is open. If it sees someone else, it covers the screen with a lock, snaps their photo, and only your password gets back in.

## Install (one line)

▶️ **[Watch the 47-second install video](docs/FaceLock-Install.mp4)**

Open **Terminal** (press Command + Space, type `Terminal`, press Enter), paste this, and press Enter:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/rt1068/facelock/main/get.sh)
```

The installer walks you through everything: your name, a one-minute face scan, a password, and a test of the lock screen. It only switches FaceLock on once the test works, so you can't get locked out by accident.

**Needs:** a Mac with a camera, macOS 13 (Ventura) or newer, and Apple's free developer tools. If the tools are missing, the installer opens Apple's install window. Click Install, wait a few minutes, then paste the command again.

## Update

Paste the same command. It sees FaceLock is already there and updates it. Your face scans, password and settings stay.

## What it does

- **Face check on login, unlock, and every few minutes** (you choose how often)
- **Away mode.** If nobody's at the Mac, it doesn't lock. It checks every minute instead, and straight away if anyone types.
- **Intruder photos.** Shows the photo on the lock screen and saves it. Wrong passwords snap one too.
- **Face profiles.** Let family or friends in with their own face.
- **Settings** (password protected): live face view, strictness, check timing, profiles, photos, password
- **Menu bar switch** to turn it on or off (turning off needs your password)

Everything stays on your Mac. FaceLock never sends your face or photos anywhere.

## Uninstall

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/rt1068/facelock/main/uninstall_facelock.sh)
```

## Good to know

- FaceLock adds a lock on top of your Mac's normal password. It doesn't replace it.
- A very good photo of you might fool a normal webcam, so keep your Mac password strong.
- It handles normal head turns. A fully sideways face can't be seen well enough by any webcam.

## Credits

Face recognition uses the `w600k_mbf` model from [InsightFace](https://github.com/deepinsight/insightface), converted to Core ML. The InsightFace models are licensed for **non-commercial use only**, so FaceLock is free to share but not to sell.

Made by Rocco.
