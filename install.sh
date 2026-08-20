#!/usr/bin/env bash
# Builds godot-screen-recorder in release mode and symlinks it into ~/bin.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

mkdir -p "$HOME/bin"
DEST="$HOME/bin/godot-screen-recorder"
BIN="$(swift build -c release --show-bin-path)/godot-screen-recorder"

ln -sf "$BIN" "$DEST"

echo "Installed: $DEST -> $BIN"
echo "Run 'godot-screen-recorder --list' to see capturable windows."
echo "First run will prompt for Screen Recording permission in System Settings."
