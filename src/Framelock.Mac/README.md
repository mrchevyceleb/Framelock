# Framelock for macOS

Native Apple Silicon macOS (14.0+) port of Framelock built with Swift, SwiftUI, ScreenCaptureKit, AVFoundation, Metal, and Apple VideoToolbox hardware encoding — zero third-party binaries or virtual audio drivers required.

## Build `Framelock.app` and `.dmg`

```bash
cd src/Framelock.Mac
./scripts/build-app.sh   # outputs dist/Framelock.app
./scripts/build-dmg.sh   # outputs dist/Framelock-1.0.0-mac-arm64.dmg
```

## Headless `--selftest`

Verify Metal compositing, Apple VideoToolbox HEVC/H.264 encoding, true Pause & Resume timeline lock, crash-safe fragmented MP4 + faststart remuxing, embedded chapters, separate `.audio.m4a` companion tracks, and Fix Audio lossless-video remixing without opening any GUI window:

```bash
./dist/Framelock.app/Contents/MacOS/Framelock --selftest seconds=4 fps=60 w=1920 h=1080 pause=1 crashsafe=1
./dist/Framelock.app/Contents/MacOS/Framelock --selftest seconds=3 fps=60 w=3840 h=2160 codec=hevc pause=1
./dist/Framelock.app/Contents/MacOS/Framelock --selftest seconds=3 fps=60 w=1080 h=1920 codec=h264 pause=1
```

Pass `live=1` to record the live display end-to-end once Screen Recording permission is granted.
