# godot-screen-recorder

A macOS command-line tool for recording gameplay footage from a single window. It was built to capture Godot game windows, but it works with any app window.

It records video and system audio together, and draws a synthetic cursor over your actual mouse position, so clicks and drags show up clearly even when the game hides the real cursor.

## Requirements

- macOS 13 or later
- Xcode command-line tools (for the Swift compiler)

## Install

Clone the repo and run the install script:

```bash
git clone git@github.com:arcoraven/godot-screen-recorder.git
cd godot-screen-recorder
./install.sh
```

This builds a release binary and symlinks it to `~/bin/godot-screen-recorder`. Make sure `~/bin` is on your `PATH`.

The first time you run it, macOS will ask for Screen Recording permission in System Settings. Grant it and run the command again.

## Usage

```bash
# List capturable windows
godot-screen-recorder --list

# Record the default "(DEBUG)" window at 60fps
godot-screen-recorder --out ~/Desktop/take01.mov

# Record a window matching "Godot" at 30fps
godot-screen-recorder --match "Godot" --out take01.mov --fps 30
```

Press `Ctrl-C` to stop recording and save the file.
