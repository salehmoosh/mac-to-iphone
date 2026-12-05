#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
for executable in swiftc python3 ffmpeg; do
  command -v "$executable" >/dev/null || { echo "Missing dependency: $executable" >&2; exit 1; }
done
APP="$PWD/build/Mac to iPhone.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/receiver"
swiftc -parse-as-library -O -framework SwiftUI -framework AppKit -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework CoreImage Sources/MacToiPhone.swift Sources/AudioOnlyCapture.swift -o "$APP/Contents/MacOS/MacToiPhone"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/receiver.py "$APP/Contents/Resources/receiver/receiver.py"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"
printf 'Built: %s\n' "$APP"
