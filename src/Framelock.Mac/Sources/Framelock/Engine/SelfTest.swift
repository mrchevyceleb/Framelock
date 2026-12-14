import Foundation
import CoreVideo
import CoreMedia
import CoreImage
import CoreGraphics
import AVFoundation

/// Headless end-to-end verification mirroring Windows Framelock's `--selftest` and `--remixcheck`.
/// Runs strictly without AppKit windows, Dock icon, or TCC permission prompts so it is 100% safe
/// to run over SSH or CI even while someone is actively recording on the Mac.
enum SelfTest {
    static func run(args: [String]) async -> Int32 {
        var lines: [String] = []
        func say(_ msg: String) {
            lines.append(msg)
            print("[selftest] \(msg)")
            Log.info("[selftest] \(msg)")
        }

        var opts: [String: String] = [:]
        for a in args {
            let parts = a.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                opts[parts[0].lowercased()] = String(parts[1])
            }
        }
        func opt(_ k: String, _ def: String) -> String { opts[k] ?? def }

        let seconds = max(2, Int(opt("seconds", "4")) ?? 4)
        let fps = max(15, Int(opt("fps", "60")) ?? 60)
        let width = max(64, (Int(opt("w", "1920")) ?? 1920) & ~1)
        let height = max(64, (Int(opt("h", "1080")) ?? 1080) & ~1)
        let codecStr = opt("codec", "hevc").lowercased()
        let codec: VideoCodecChoice = codecStr == "h264" ? .h264 : .hevc
        let container: ContainerFormat = opt("container", "mp4").lowercased() == "mov" ? .mov : .mp4
        let pauseTest = opt("pause", "1") == "1"
        let crashSafe = opt("crashsafe", "1") == "1"
        let separateTracks = opt("separate", "1") == "1"
        let runRemix = opt("remix", "1") == "1"
        let webcamOverlay = opt("webcam", "1") == "1"
        let liveCapture = opt("live", "0") == "1"

        var failed = false
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("framelock-selftest-\(getpid())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            say("Framelock macOS selftest: \(width)×\(height) @ \(fps)fps codec=\(codec.rawValue) container=\(container.rawValue) pause=\(pauseTest) crashSafe=\(crashSafe) live=\(liveCapture)")

            // 1. Verify exact-pixel ultrawide coordinate math (5120x1440 at 1x & 2x HiDPI)
            if !verifyUltrawideRegionMath(say: say) { failed = true }

            // 2. Verify v1.1.8 stale mic ID fallback ordering
            if !verifyStaleMicFallback(say: say) { failed = true }

            // 3. End-to-end recording through real Metal FrameCompositor + VideoToolbox RecordingWriter + AudioMixer + CrashSafeRemuxer + Chapters
            let finalURL = outDir.appendingPathComponent("selftest-\(width)x\(height).\(container.fileExtension)")
            let writerConfig = RecordingWriterConfig(
                finalURL: finalURL,
                container: container,
                crashSafe: crashSafe,
                width: width,
                height: height,
                fps: fps,
                codec: codec,
                rateControl: .constantQuality,
                quality: 20,
                bitrateMbps: Presets.suggestedBitrateMbps(width: width, height: height, fps: fps),
                keyframeSeconds: 2,
                audioEnabled: true,
                separateAudioTracks: separateTracks,
                audioBitrateKbps: 256,
                saveMarkers: true
            )

            let result: RecordingResult
            if liveCapture {
                guard ScreenCaptureSource.hasScreenRecordingPermission else {
                    throw NSError(domain: "SelfTest", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "live=1 requires Screen Recording permission already granted (will not prompt headlessly)."
                    ])
                }
                result = try await runLiveRecording(writerConfig: writerConfig, seconds: seconds, pauseTest: pauseTest, say: say)
            } else {
                result = try await runSyntheticPipeline(
                    writerConfig: writerConfig,
                    seconds: seconds,
                    fps: fps,
                    pauseTest: pauseTest,
                    webcamOverlay: webcamOverlay,
                    say: say
                )
            }

            say("Saved: \(result.finalURL.lastPathComponent) · dur=\(String(format: "%.3f", result.durationSeconds))s · frames=\(result.frameCount) · \(Formatters.bytes(result.fileSizeBytes))")

            // 4. Inspect output file with real AVFoundation MediaInspector
            let info = try await MediaInspector.inspect(url: result.finalURL)
            say("Probe: \(info.width)×\(info.height) @ \(String(format: "%.2f", info.fps))fps codec=\(info.videoCodec) dur=\(String(format: "%.3f", info.durationSeconds))s audioTracks=\(info.audioTrackCount) separate=\(info.hasSeparateTracks) chapters=\(info.chapterCount)")

            if info.width != width || info.height != height {
                say("FAIL: expected \(width)×\(height), got \(info.width)×\(info.height)")
                failed = true
            }
            if abs(info.durationSeconds - Double(seconds)) > 0.35 {
                say("FAIL: duration \(String(format: "%.3f", info.durationSeconds))s != expected \(seconds).0s (pause gap leak or drop)")
                failed = true
            }
            if info.audioTrackCount != 1 {
                say("FAIL: expected 1 combined playback audio track in MP4, got \(info.audioTrackCount)")
                failed = true
            }
            if separateTracks && !info.hasSeparateTracks {
                say("FAIL: expected separate companion .audio.m4a with 2 tracks")
                failed = true
            }

            // Check A/V duration alignment
            let asset = AVURLAsset(url: result.finalURL)
            if let vt = try await asset.loadTracks(withMediaType: .video).first,
               let at = try await asset.loadTracks(withMediaType: .audio).first {
                let vDur = CMTimeGetSeconds(try await vt.load(.timeRange).duration)
                let aDur = CMTimeGetSeconds(try await at.load(.timeRange).duration)
                let avDiffMs = abs(vDur - aDur) * 1000.0
                say(String(format: "A/V sync check: video=%.3fs audio=%.3fs diff=%.1fms", vDur, aDur, avDiffMs))
                if avDiffMs > 120 {
                    say("FAIL: audio/video duration differ by \(String(format: "%.0f", avDiffMs)) ms")
                    failed = true
                }
            }

            // Check YouTube chapters file + native embedded MP4/MOV chapters
            if let chFile = result.chaptersFileURL,
               let chText = try? String(contentsOf: chFile, encoding: .utf8),
               chText.contains("Start") && chText.contains("Marker 1"),
               info.chapterCount >= 2 {
                say("Chapters OK: .chapters.txt (\(chText.split(separator: "\n").count) entries) + \(info.chapterCount) embedded MP4/MOV chapters")
            } else {
                say("FAIL: missing or invalid chapters (embedded=\(info.chapterCount))")
                failed = true
            }

            // 5. Verify Thumbnail generation (pure ImageIO CGImage, zero AppKit)
            if let thumb = await MediaInspector.thumbnailCGImage(for: result.finalURL, cacheKey: "selftest", atSeconds: 0.5, writeCache: false) {
                say("Thumbnail OK: \(thumb.width)×\(thumb.height)")
            } else {
                say("FAIL: thumbnail generation returned nil")
                failed = true
            }

            // 6. Verify Fix Audio lossless-video passthrough remix & sample-level SoftClip accuracy
            if runRemix && info.hasSeparateTracks {
                let remixOK = try await verifyFixAudioRemix(videoURL: result.finalURL, info: info, say: say)
                if !remixOK { failed = true }
            }
        } catch {
            say("FAILED: \(error.localizedDescription)")
            failed = true
        }

        let verdict = failed ? "SELFTEST FAILED" : "SELFTEST PASSED"
        say(verdict)
        let logURL = Paths.logs.appendingPathComponent("selftest.txt")
        try? (lines.joined(separator: "\n") + "\n").write(to: logURL, atomically: true, encoding: .utf8)
        return failed ? 1 : 0
    }

    static func remixCheck(filePath: String) async -> Int32 {
        var lines: [String] = []
        func say(_ msg: String) {
            lines.append(msg)
            print("[remixcheck] \(msg)")
        }
        let url = URL(fileURLWithPath: filePath)
        do {
            let info = try await MediaInspector.inspect(url: url)
            say("Inspect: \(info.metaSummary) dur=\(String(format: "%.2f", info.durationSeconds))s")
            let ok = try await verifyFixAudioRemix(videoURL: url, info: info, say: say)
            say(ok ? "REMIXCHECK PASSED" : "REMIXCHECK FAILED")
            return ok ? 0 : 1
        } catch {
            say("FAILED: \(error.localizedDescription)")
            say("REMIXCHECK FAILED")
            return 1
        }
    }

    // MARK: - Verification Helpers

    private static func verifyUltrawideRegionMath(say: (String) -> Void) -> Bool {
        let odyssey1x = DisplayDescriptor(
            id: 1, name: "Odyssey G9", isMain: true,
            cgBounds: CGRect(x: 0, y: 0, width: 5120, height: 1440),
            nsFrame: CGRect(x: 0, y: 0, width: 5120, height: 1440),
            pixelWidth: 5120, pixelHeight: 1440, pixelScale: 1.0, refreshRate: 120
        )
        let odyssey2x = DisplayDescriptor(
            id: 2, name: "Odyssey G9 HiDPI", isMain: false,
            cgBounds: CGRect(x: 0, y: 0, width: 2560, height: 720),
            nsFrame: CGRect(x: 0, y: 0, width: 2560, height: 720),
            pixelWidth: 5120, pixelHeight: 1440, pixelScale: 2.0, refreshRate: 120
        )
        let qhdCenter = CGRect(x: 1280, y: 0, width: 2560, height: 1440)
        let r1 = odyssey1x.pointsRect(fromPhysicalPixelRect: qhdCenter)
        let r2 = odyssey2x.pointsRect(fromPhysicalPixelRect: qhdCenter)
        let ok = r1 == CGRect(x: 1280, y: 0, width: 2560, height: 1440)
            && r2 == CGRect(x: 640, y: 0, width: 1280, height: 720)
        say("Ultrawide 5120×1440 exact-pixel math (1x + 2x HiDPI): \(ok ? "OK" : "FAIL")")
        return ok
    }

    private static func verifyStaleMicFallback(say: (String) -> Void) -> Bool {
        let mics = [
            AudioInputDevice(id: "usb-shure-new-port", name: "Shure MV7", isDefault: false),
            AudioInputDevice(id: "builtin-mic", name: "Mac mini Microphone", isDefault: true),
            AudioInputDevice(id: "airpods-mic", name: "AirPods Pro", isDefault: false)
        ]
        // Case A: stale USB ID reconnects on a new port with same device name -> resolves by name first!
        let byName = AudioDeviceCatalog.resolveCandidates(savedID: "usb-shure-old-port", savedName: "Shure MV7", available: mics)
        let okA = byName.first?.id == "usb-shure-new-port" && byName.count == 3
        // Case B: completely unplugged mic -> falls back to system default first!
        let byDefault = AudioDeviceCatalog.resolveCandidates(savedID: "gone-id", savedName: "Gone Mic", available: mics)
        let okB = byDefault.first?.id == "builtin-mic" && byDefault.count == 3
        // Case C: no active mics -> empty list (triggers loud no-mic guard!)
        let empty = AudioDeviceCatalog.resolveCandidates(savedID: "any", savedName: "Any", available: [])
        let okC = empty.isEmpty
        let ok = okA && okB && okC
        say("Stale mic ID fallback & no-mic guard logic: \(ok ? "OK" : "FAIL")")
        return ok
    }

    private static func runSyntheticPipeline(
        writerConfig: RecordingWriterConfig,
        seconds: Int,
        fps: Int,
        pauseTest: Bool,
        webcamOverlay: Bool,
        say: (String) -> Void
    ) async throws -> RecordingResult {
        let compositor = FrameCompositor()
        let writer = try RecordingWriter(config: writerConfig)
        let tStart = CFAbsoluteTimeGetCurrent()

        let overlays: [OverlayItem] = [
            OverlayItem(name: "Watermark", kind: .text, text: "@framelock", width: 0.18, anchor: .bottomRight)
        ] + (webcamOverlay ? [OverlayItem(name: "Webcam", kind: .webcam, width: 0.20, anchor: .bottomLeft)] : [])

        let camBuf = webcamOverlay ? makePatternBuffer(width: 640, height: 360, frameIndex: 0, accentR: 0.2, accentG: 0.8, accentB: 0.6) : nil
        let totalActiveFrames = seconds * fps
        let pauseFrame = pauseTest ? totalActiveFrames / 2 : -1
        let pauseGapSeconds = 1.5
        let baseHostSec = 1000.0
        var hostOffsetSec = 0.0

        // Generate 48kHz audio blocks synchronized with video frames on the host clock
        let blockSize = AudioMixer.blockSize
        var audioSampleCursor: Int64 = 0
        func emitAudioUpTo(activeSeconds: Double) {
            let targetSamples = Int64((activeSeconds * Double(AudioMixer.sampleRate)).rounded())
            while audioSampleCursor + Int64(blockSize) <= targetSamples {
                let blockStartActive = Double(audioSampleCursor) / Double(AudioMixer.sampleRate)
                var d = [Float](repeating: 0, count: blockSize * 2)
                var m = [Float](repeating: 0, count: blockSize * 2)
                var mix = [Float](repeating: 0, count: blockSize * 2)
                for i in 0..<blockSize {
                    let t = Double(audioSampleCursor + Int64(i)) / Double(AudioMixer.sampleRate)
                    let ds = Float(sin(2.0 * .pi * 440.0 * t) * 0.25) // 440Hz desktop
                    let ms = Float(sin(2.0 * .pi * 880.0 * t) * 0.20) // 880Hz mic
                    d[i * 2] = ds; d[i * 2 + 1] = ds
                    m[i * 2] = ms; m[i * 2 + 1] = ms
                    mix[i * 2] = AudioMixer.softClip(ds + ms)
                    mix[i * 2 + 1] = AudioMixer.softClip(ds + ms)
                }
                let block = AudioMixBlock(
                    hostTime: CMTime(seconds: baseHostSec + blockStartActive + hostOffsetSec, preferredTimescale: 48_000),
                    frameCount: blockSize,
                    mix: mix,
                    desktop: d,
                    mic: m
                )
                writer.appendAudioSync(block: block)
                audioSampleCursor += Int64(blockSize)
            }
        }

        var submittedFrames = 0
        let midFrame = totalActiveFrames / 2
        for f in 0..<totalActiveFrames {
            if f == pauseFrame {
                let pauseHost = CMTime(seconds: baseHostSec + Double(f) / Double(fps) + hostOffsetSec, preferredTimescale: 60_000)
                writer.pause(at: pauseHost)
                // Add a marker while paused — must freeze at the pause timestamp!
                let pausedMarker = writer.addMarker(label: "Marker 1")
                say(String(format: "Paused & added Marker 1 at %.3fs; simulating %.1fs pause gap…", pausedMarker.timeSeconds, pauseGapSeconds))

                // Push frames & audio during pause that MUST be dropped
                let dummy = makePatternBuffer(width: writerConfig.width, height: writerConfig.height, frameIndex: 999, accentR: 1, accentG: 0, accentB: 0)!
                for pStep in 0..<10 {
                    let pt = CMTime(seconds: baseHostSec + Double(f) / Double(fps) + Double(pStep) * 0.15, preferredTimescale: 60_000)
                    writer.appendVideoSync(pixelBuffer: dummy, hostTime: pt)
                }
                let pauseAudioBlock = AudioMixBlock(
                    hostTime: CMTime(seconds: baseHostSec + Double(f) / Double(fps) + 0.5, preferredTimescale: 48_000),
                    frameCount: blockSize,
                    mix: [Float](repeating: 0.9, count: blockSize * 2),
                    desktop: [Float](repeating: 0.9, count: blockSize * 2),
                    mic: [Float](repeating: 0.9, count: blockSize * 2)
                )
                writer.appendAudioSync(block: pauseAudioBlock)

                hostOffsetSec += pauseGapSeconds
                let resumeHost = CMTime(seconds: baseHostSec + Double(f) / Double(fps) + hostOffsetSec, preferredTimescale: 60_000)
                writer.resume(at: resumeHost)
                // Push a stale block from the paused interval (simulating 80ms mixer buffer) — MUST be discarded!
                let stalePreResume = AudioMixBlock(
                    hostTime: CMTime(seconds: CMTimeGetSeconds(resumeHost) - 0.06, preferredTimescale: 48_000),
                    frameCount: blockSize,
                    mix: [Float](repeating: 0.9, count: blockSize * 2),
                    desktop: [Float](repeating: 0.9, count: blockSize * 2),
                    mic: [Float](repeating: 0.9, count: blockSize * 2)
                )
                writer.appendAudioSync(block: stalePreResume)
                // Simulate 0.25s of narration over a completely static slide right after Resume (zero new video frames!)
                emitAudioUpTo(activeSeconds: Double(f) / Double(fps) + 0.25)
            } else if !pauseTest && f == midFrame {
                _ = writer.addMarker(label: "Marker 1")
            }

            if f == Int(Double(totalActiveFrames) * 0.8) {
                _ = writer.addMarker(label: "Marker 2")
            }

            let activeSec = Double(f) / Double(fps)
            // Skip video frames during the 0.25s static-slide narration window right after Resume
            if pauseTest && f >= pauseFrame && f < pauseFrame + fps / 4 {
                continue
            }
            let hostTime = CMTime(seconds: baseHostSec + activeSec + hostOffsetSec, preferredTimescale: 60_000)
            guard let src = makePatternBuffer(width: writerConfig.width, height: writerConfig.height, frameIndex: f, accentR: 0.36, accentG: 0.55, accentB: 1.0) else {
                throw NSError(domain: "SelfTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed allocating test pixel buffer"])
            }
            let composed = compositor.compose(
                source: src,
                outputWidth: writerConfig.width,
                outputHeight: writerConfig.height,
                scaleMode: .fit,
                backgroundHex: "#000000",
                mirrorSource: false,
                webcamFrame: camBuf,
                mirrorWebcam: true,
                overlays: overlays,
                pool: writer.pixelBufferPool
            ) ?? src

            writer.appendVideoSync(pixelBuffer: composed, hostTime: hostTime)
            submittedFrames += 1
            emitAudioUpTo(activeSeconds: activeSec + 1.0 / Double(fps))
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - tStart
        say(String(format: "Submitted %d frames in %.2fs (%.1f× realtime) via Apple VideoToolbox", submittedFrames, elapsed, Double(seconds) / max(0.01, elapsed)))
        return try await writer.finish()
    }

    private static func runLiveRecording(
        writerConfig: RecordingWriterConfig,
        seconds: Int,
        pauseTest: Bool,
        say: (String) -> Void
    ) async throws -> RecordingResult {
        let source = ScreenCaptureSource()
        let mixer = AudioMixer()
        let compositor = FrameCompositor()
        let writer = try RecordingWriter(config: writerConfig)
        let disp = DisplayDescriptor.enumerateAll().first

        source.onVideoFrame = { pb, pts in
            let composed = compositor.compose(
                source: pb,
                outputWidth: writerConfig.width,
                outputHeight: writerConfig.height,
                scaleMode: .fit,
                backgroundHex: "#000000",
                mirrorSource: false,
                webcamFrame: nil,
                mirrorWebcam: false,
                overlays: [],
                pool: writer.pixelBufferPool
            ) ?? pb
            writer.appendVideo(pixelBuffer: composed, hostTime: pts)
        }
        source.onSystemAudio = { samples, pts in
            mixer.pushDesktop(samples: samples, hostTime: pts)
        }
        mixer.onMixBlock = { block in
            writer.appendAudio(block: block)
        }

        mixer.start()
        try await source.start(config: ScreenCaptureConfig(
            sourceKind: .display,
            display: disp,
            windowID: 0,
            regionPhysicalRect: nil,
            captureWidth: writerConfig.width,
            captureHeight: writerConfig.height,
            fps: writerConfig.fps,
            showCursor: true,
            captureSystemAudio: true,
            hideFramelockWindows: true
        ))

        if pauseTest {
            try await Task.sleep(nanoseconds: UInt64(seconds) * 500_000_000)
            writer.pause()
            _ = writer.addMarker(label: "Marker 1")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            writer.resume()
            try await Task.sleep(nanoseconds: UInt64(seconds) * 500_000_000)
        } else {
            try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            _ = writer.addMarker(label: "Marker 1")
        }

        await source.stop()
        mixer.stop()
        say("Live ScreenCaptureKit capture complete")
        return try await writer.finish()
    }

    private static func verifyFixAudioRemix(videoURL: URL, info: MediaInfo, say: (String) -> Void) async throws -> Bool {
        let levels = RemixLevels(desktop: 0.5, mic: 2.0)
        let t0 = CFAbsoluteTimeGetCurrent()
        let remixedURL = try await AudioRemixer.export(
            input: videoURL,
            info: info,
            levels: levels,
            replaceOriginal: false
        )
        let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        let remixedInfo = try await MediaInspector.inspect(url: remixedURL)
        say("Fix Audio remix: \(remixedURL.lastPathComponent) in \(ms) ms (\(remixedInfo.width)×\(remixedInfo.height), dur=\(String(format: "%.3f", remixedInfo.durationSeconds))s, codec=\(remixedInfo.videoCodec), chapters=\(remixedInfo.chapterCount))")

        var ok = true
        if remixedInfo.width != info.width || remixedInfo.height != info.height || remixedInfo.videoCodec != info.videoCodec {
            say("FAIL: remix changed video stream properties")
            ok = false
        }
        if info.chapterCount > 0 && remixedInfo.chapterCount != info.chapterCount {
            say("FAIL: remix dropped embedded chapters (\(remixedInfo.chapterCount) vs \(info.chapterCount))")
            ok = false
        }
        if abs(remixedInfo.durationSeconds - info.durationSeconds) > 0.1 {
            say("FAIL: remix duration drifted (\(remixedInfo.durationSeconds)s vs \(info.durationSeconds)s)")
            ok = false
        }

        // Verify remixed PCM energy matches expected SoftClip(0.5*desktop + 2.0*mic) vs original
        if let compURL = remixedInfo.companionAudioURL {
            let compAsset = AVURLAsset(url: compURL)
            let compTracks = try await compAsset.loadTracks(withMediaType: .audio)
            let newAsset = AVURLAsset(url: remixedURL)
            let newTracks = try await newAsset.loadTracks(withMediaType: .audio)
            let oldAsset = AVURLAsset(url: videoURL)
            let oldTracks = try await oldAsset.loadTracks(withMediaType: .audio)

            if compTracks.count >= 2, let newMixTrack = newTracks.first, let oldMixTrack = oldTracks.first {
                let d = try await AudioRemixer.decodeTrackToStereo48k(asset: compAsset, track: compTracks[0])
                let m = try await AudioRemixer.decodeTrackToStereo48k(asset: compAsset, track: compTracks[1])
                let got = try await AudioRemixer.decodeTrackToStereo48k(asset: newAsset, track: newMixTrack)
                let old = try await AudioRemixer.decodeTrackToStereo48k(asset: oldAsset, track: oldMixTrack)

                let n = min(min(d.count, m.count), got.count)
                // Compare RMS (AAC encoder priming shifts phase by ~1024-2112 samples across re-encodes, so compare RMS & energy ratio)
                var expectedSq: Double = 0
                var gotSq: Double = 0
                var oldSq: Double = 0
                let startIdx = min(n, 4800 * 2) // skip first 100ms AAC priming
                let endIdx = max(startIdx, n - 4800 * 2)
                for i in startIdx..<endIdx {
                    let want = Double(AudioMixer.softClip(d[i] * levels.desktop + m[i] * levels.mic))
                    expectedSq += want * want
                    gotSq += Double(got[i]) * Double(got[i])
                    if i < old.count { oldSq += Double(old[i]) * Double(old[i]) }
                }
                let count = Double(max(1, endIdx - startIdx))
                let expRms = sqrt(expectedSq / count)
                let gotRms = sqrt(gotSq / count)
                let oldRms = sqrt(oldSq / count)
                let relErr = expRms > 1e-6 ? abs(gotRms - expRms) / expRms : 0
                say(String(format: "Remix level verification: expectedRMS=%.4f gotRMS=%.4f oldRMS=%.4f relErr=%.1f%%", expRms, gotRms, oldRms, relErr * 100))
                if relErr > 0.15 {
                    say("FAIL: remixed audio level did not match target gains")
                    ok = false
                }
            }
        }
        return ok
    }

    private static func makePatternBuffer(width: Int, height: Int, frameIndex: Int, accentR: CGFloat, accentG: CGFloat, accentB: CGFloat) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pb else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let cs = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            if let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: bitmapInfo) {
                ctx.setFillColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

                // Smooth moving vertical bar so VideoToolbox encodes real motion
                let barW = CGFloat(max(40, width / 12))
                let x = CGFloat((frameIndex * 18) % max(1, width - Int(barW)))
                ctx.setFillColor(red: accentR, green: accentG, blue: accentB, alpha: 1)
                ctx.fill(CGRect(x: x, y: CGFloat(height) * 0.15, width: barW, height: CGFloat(height) * 0.7))
            }
        }
        return pb
    }
}
