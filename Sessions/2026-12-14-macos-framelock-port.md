# Session Log: 2026-12-14 Native Apple Silicon macOS Framelock Port

## Focus
Build the native macOS (Apple Silicon, macOS 14.0+ / 26.x) port of Framelock under `src/Framelock.Mac/` without modifying the Windows app (`src/Framelock/`) or Windows CI/release workflows, verify end to end on `matts-mac-mini`, pass `/no-crap-allowed`, install `/Applications/Framelock.app`, and merge cleanly to `master`.

## What changed
- Added standalone SwiftPM macOS app package under `src/Framelock.Mac/` (`Package.swift`, 24 Swift source files, `.app` and `.dmg` packaging scripts, vector `.icns` generator, and `src/Framelock.Mac/README.md`).
- Updated `.gitignore` to ignore `src/Framelock.Mac/.build/`, `src/Framelock.Mac/dist/`, and `.DS_Store`.
- Left `src/Framelock/`, `.github/`, and `tools/` completely untouched (`git diff origin/master...HEAD -- src/Framelock .github tools` is empty).
- Key commits on `t3/native-macos-screen-recording`:
  - `251e6dc`: Initial native Apple Silicon macOS port (ScreenCaptureKit video + native system audio, AVFoundation + CoreAudio v1.1.8 resilient mic capture, 48 kHz AudioMixer with SoftClip, Metal + CoreText FrameCompositor, VideoToolbox HEVC/H.264 RecordingWriter with Pause/Resume + crash-safe fragmented MP4 + faststart remux + native `tx3g` chapters, Fix Audio lossless-video rebalancer, SwiftUI studio UI, multi-monitor exact-pixel region picker, capture-excluded HUD/border/countdown/toasts, Menu Bar extra, Carbon global hotkeys, Recordings library with Copy Video, and headless `--selftest`).
  - `2c86db2`: Fixed `RegionPickerSession` lifetime ownership, instant Resume over static slides, recoverable crash-safe file retention on writer error, removed unused `DesktopAudioMode`, simplified settings save to single atomic write, and rewrote Fix Audio export and live preview to O(1)-memory streaming `AVAssetReader` blocks.
  - `5cbebcd`: Fixed Fix Audio `RemixPreviewPlayer.play()` rewind check when replaying after audio EOF.
  - `0666b40`: Polished full-bleed dark macOS window chrome (`1320x820`, `430pt` panel), parallelized live capture startup, skipped mic permission prompt when no mic is connected, blocked toolbar clicks from starting region drags, and defaulted region picker to the largest fitting exact 16:9 preset (`1440p 2560x1440` on 5120x1440 ultrawide).
  - `463ca84`: Fixed H.264 fragmented-MP4 Pause/Resume failure (`OSStatus -16341`), set `isReleasedWhenClosed = false` on all programmatically created `NSWindow`s, seeded frame 0 from live preview on start, added host-timestamp audio boundary filtering across the 80 ms mixer margin at Pause/Resume, and reserved `.recording.<ext>` so subsequent takes never overwrite a crash-recoverable take.
- Installed signed `/Applications/Framelock.app` and verified `1.8 MB` DMG at `/Users/mjohnst/Framelock-mac-build/src/Framelock.Mac/dist/Framelock-1.0.0-mac-arm64.dmg` on `matts-mac-mini`.

## Bugs found and root causes
1. **AVAssetWriter chapter interleaving crash (`readyForMoreMediaData is NO`)**: Appending chapter samples synchronously at `t=0` failed while video/audio tracks were not yet pumping. Fixed by streaming `tx3g` chapter buffers via `requestMediaDataWhenReady` in the same concurrent `TaskGroup` as video and audio.
2. **Embedded MP4 chapters unread (`chapters=0`)**: Boxed `mebx` metadata was ignored by `AVURLAsset.loadChapterMetadataGroups` on `.mp4`. Fixed by encoding standard 3GPP Timed Text (`tx3g`) chapter tracks via `CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData` associated via `.chapterList`.
3. **Backward audio PTS on Pause/Resume when audio led video**: Resetting `writtenAudioFrames` to `videoEnd` rewound audio PTS behind already-written samples and failed `AVAssetWriter`. Fixed by anchoring `pauseCutoffFileTime = max(videoEnd, audioEnd)` and `writtenAudioFrames = max(writtenAudioFrames, targetAudioFrames)`.
4. **Headless `--selftest` flashing Dock icon inside `.app`**: `NSFont`/`NSGraphicsContext` in `FrameCompositor` and `NSImage` in `MediaInspector` implicitly initialized AppKit/WindowServer. Fixed by switching headless text/image paths to pure CoreText + CoreGraphics + ImageIO.
5. **H.264 + fragmented MP4 (`crashsafe=1`) + Pause/Resume failed with `OSStatus -16341`**: H.264 B-frame reordering (`AVVideoAllowFrameReorderingKey = true`) across 2s fragmented MP4 boundaries rejected variable gaps after Pause. Fixed by setting `AVVideoAllowFrameReorderingKey: isHEVC` (low-latency I/P frames for H.264).
6. **Programmatic `NSWindow.close()` double-release risk**: Default `isReleasedWhenClosed = true` conflicts with Swift ARC ownership. Set `isReleasedWhenClosed = false` on all 7 programmatically managed windows.
7. **Startup mic permission blocking screen preview on Mac mini**: Calling `AVCaptureDevice.requestAccess(for: .audio)` before enumerating mics prompted even with zero microphones attached and blocked sequential startup. Fixed by checking available mics first and starting screen, mic, and webcam tasks concurrently.
8. **RegionPickerSession lifetime crash & Fix Audio RAM/EOF bugs**: Retained active session statically until dismissal; replaced whole-file PCM arrays (~6.9 GB for 1h) with streaming `StreamingPCMTrack` (~64 KB export, ~576 KB preview ring buffer) and fixed replay rewind at audio EOF.

## Gotchas for future agents
- On `matts-mac-mini`, SwiftPM release output lands under `.build/out/Products/Release/Framelock` (Xcode build engine path), so always resolve the binary via `swift build -c release --arch arm64 --show-bin-path`.
- Run headless `--selftest` via the standalone SwiftPM binary (never `open Framelock.app` and never `live=1` over SSH without interactive screen permission) so it never touches WindowServer or pops TCC dialogs.
- `Framelock`'s main window sets `NSWindow.sharingType = .none` (`kCGWindowSharingState == 0`) by default, so `screencapture` cannot capture it while `hideAppFromCapture` is enabled.
- Pushing to `master` triggers `.github/workflows/release.yml` (Windows Velopack release) unless `[skip release]` is present in the head commit message.

## Open items
- Matt to run one interactive GUI walkthrough on `matts-mac-mini` (grant Screen Recording / Mic / Camera permissions and test live display/region/webcam capture).
- Optional future work: Apple Developer ID signing + notarization and a GitHub Actions macOS release job when ready to distribute publicly beyond Matt's Macs.

## How to verify
On `matts-mac-mini`:
```bash
cd ~/Framelock-mac-build/src/Framelock.Mac
./scripts/build-dmg.sh
codesign --verify --deep --strict dist/Framelock.app
hdiutil verify dist/Framelock-1.0.0-mac-arm64.dmg
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Framelock"
"$BIN" --selftest seconds=4 fps=60 w=1920 h=1080 codec=hevc pause=1 crashsafe=1 separate=1 remix=1
"$BIN" --selftest seconds=3 fps=60 w=2560 h=1440 codec=h264 pause=1 crashsafe=1 separate=1 remix=1
"$BIN" --selftest seconds=3 fps=60 w=3840 h=2160 codec=hevc pause=1 crashsafe=1 separate=1 remix=1
"$BIN" --selftest seconds=3 fps=60 w=1080 h=1920 codec=hevc container=mov pause=1 crashsafe=1 separate=1 remix=1
```

## Anything else
- `/no-crap-allowed`: 2 of 2 checks, PASS (GPT-6.2 Sol Surgeon PASS, Sonnet 5.5 Blind Customer PASS).
- No backend, Supabase, DigitalOcean, Vercel, or MongoDB staging infrastructure exists for this desktop app; the verified `.app` is installed directly in `/Applications/Framelock.app` on `matts-mac-mini`.
