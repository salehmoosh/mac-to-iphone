# Mac to iPhone

A native macOS audio sender with a browser-based iPhone receiver. Uses Apple Core Audio process taps, Python and FFmpeg. No AudioSync installation is required.

## Requirements

- macOS 15 or newer recommended; Swift 6-capable Xcode Command Line Tools (tested on the original Apple Silicon development Mac).
- Python 3 and FFmpeg available on PATH. Homebrew users can install them with `brew install python ffmpeg`.
- iPhone with Safari on the same trusted local network.

Other Mac hardware and OS combinations have not been validated. Current capture expects 48 kHz floating-point PCM; unsupported device formats may fail.

## Build and run on another Mac

1. Clone this repository using an authenticated GitHub account with access.
2. Install Xcode Command Line Tools (`xcode-select --install`) and Python/FFmpeg.
3. Run `./build.sh` from the repository directory.
4. Open `build/Mac to iPhone.app`, grant System Audio Recording permission when requested, and click Start Streaming.
5. Scan the displayed QR code on your iPhone and start playback. Play audio on the Mac to test it.

The build is locally ad-hoc signed, not notarized. macOS may ask for permission again after a rebuild or on another computer. Use the normal macOS permission flow; do not disable security protections.

## Privacy and limitations

The app intentionally streams audio over the local network, not to a cloud service. The receiver generates a random session access token at runtime. HTTP is unencrypted, and anyone on the network with the link may receive the stream; use trusted private Wi-Fi only. Temporary HLS audio chunks are generated locally during streaming. There is several seconds of buffering delay. This is not a security-audited or production-ready app.

No recordings, pairing files, user preferences, passwords, credentials, binaries, caches, local backups, or device-specific configuration are part of this repository. GitHub stores the source, not live streams. The repository uses a restrictive allowlist in `.gitignore`; do not force-add ignored files.

## Project layout

- `Sources/`: SwiftUI interface and Core Audio capture.
- `Resources/`: local Python receiver and static app metadata.
- `build.sh`: reproducible local build.

No distribution license is granted here. Third-party dependencies retain their own licenses.

## Optional ScreenCaptureKit fallback (v0.4)

Run `./ScreenCaptureKit/build.sh` and open `ScreenCaptureKit/build/Mac to iPhone SC.app`. This version uses ScreenCaptureKit for system audio, discards screen frames, and requires the broader Screen & System Audio Recording permission. Its Mac playback toggle changes system output mute and attempts to restore the previous state when stopped. Use only one sender at a time. The fallback shares the same local Python receiver with the main app; no AudioSync executable or pairing data is required.
