import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox

struct RecordingWriterConfig {
    let finalURL: URL
    let container: ContainerFormat
    let crashSafe: Bool
    let width: Int
    let height: Int
    let fps: Int
    let codec: VideoCodecChoice
    let rateControl: RateControlMode
    let quality: Int
    let bitrateMbps: Int
    let keyframeSeconds: Int
    let audioEnabled: Bool
    let separateAudioTracks: Bool
    let audioBitrateKbps: Int
    let saveMarkers: Bool
}

struct RecordingResult {
    let finalURL: URL
    let companionAudioURL: URL?
    let chaptersFileURL: URL?
    let durationSeconds: Double
    let fileSizeBytes: Int64
    let frameCount: Int
    let markers: [ChapterMarker]
}

/// Hardware VideoToolbox MP4/MOV writer with:
/// - True frame-exact Pause & Resume (contiguous A/V timeline, zero frozen gaps, 5ms click-free fade)
/// - Crash-safe fragmented MP4 recording (2s fragments) + zero-reencode faststart remux
/// - Optional separate Desktop + Mic editing companion (`video.mp4.audio.m4a`)
/// - Embedded QuickTime/MP4 chapter track + YouTube `.chapters.txt`
final class RecordingWriter {
    enum State {
        case recording
        case paused
        case finished
    }

    private let config: RecordingWriterConfig
    private let queue = DispatchQueue(label: "com.framelock.writer", qos: .userInitiated)

    private let activeVideoURL: URL
    private let companionURL: URL?

    private let videoWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let mixAudioInput: AVAssetWriterInput?

    private var companionWriter: AVAssetWriter?
    private var companionDesktopInput: AVAssetWriterInput?
    private var companionMicInput: AVAssetWriterInput?

    // Single monotonic timeline state (owned exclusively by `queue`)
    private var state: State = .recording
    private var startHostTime: CMTime = .invalid
    private var pausedAccumulated: CMTime = .zero
    private var pauseHostTime: CMTime = .invalid
    private var resumeHostTime: CMTime = .invalid
    private var pauseCutoffFileTime: CMTime = .zero
    private var lastVideoFilePTS: CMTime = .invalid
    private var lastVideoBuffer: CVPixelBuffer?
    private var frameCount: Int = 0
    private var writtenAudioFrames: Int64 = 0
    private var fadeInRemainingFrames: Int = 0
    private var markers: [ChapterMarker] = []
    private var sessionStarted = false
    private var writerError: String?

    private let frameDuration: CMTime

    var pixelBufferPool: CVPixelBufferPool? { pixelBufferAdaptor.pixelBufferPool }

    init(config: RecordingWriterConfig) throws {
        self.config = config
        self.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, config.fps)))

        if config.crashSafe {
            var candidate = AudioCompanion.recordingPath(for: config.finalURL)
            var idx = 2
            while FileManager.default.fileExists(atPath: candidate.path) {
                let base = config.finalURL.deletingPathExtension().lastPathComponent
                candidate = config.finalURL.deletingLastPathComponent()
                    .appendingPathComponent("\(base).recording-\(idx).\(config.container.fileExtension)")
                idx += 1
            }
            self.activeVideoURL = candidate
        } else {
            self.activeVideoURL = config.finalURL
            try? FileManager.default.removeItem(at: activeVideoURL)
        }

        let fileType: AVFileType = config.container == .mov ? .mov : .mp4
        let vw = try AVAssetWriter(outputURL: activeVideoURL, fileType: fileType)
        if config.crashSafe {
            // Flush self-contained playable MP4 fragments every 2s so crashes lose at most 2 seconds.
            vw.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        } else {
            vw.shouldOptimizeForNetworkUse = true
        }

        let videoSettings = Self.buildVideoSettings(config: config)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vIn.expectsMediaDataInRealTime = true

        let poolAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: config.width,
            kCVPixelBufferHeightKey as String: config.height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vIn,
            sourcePixelBufferAttributes: poolAttrs
        )
        guard vw.canAdd(vIn) else {
            throw NSError(domain: "Framelock", code: 30, userInfo: [NSLocalizedDescriptionKey: "Cannot configure VideoToolbox encoder for \(config.width)×\(config.height)."])
        }
        vw.add(vIn)

        var mixIn: AVAssetWriterInput?
        if config.audioEnabled {
            let aSettings = Self.buildAudioSettings(bitrateKbps: config.audioBitrateKbps)
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            aIn.expectsMediaDataInRealTime = true
            if vw.canAdd(aIn) {
                vw.add(aIn)
                mixIn = aIn
            }
        }

        self.videoWriter = vw
        self.videoInput = vIn
        self.pixelBufferAdaptor = adaptor
        self.mixAudioInput = mixIn

        // Optional separate editing companion (`video.mp4.audio.m4a`) with Track 0 = Desktop, Track 1 = Mic
        if config.audioEnabled && config.separateAudioTracks {
            let cURL = AudioCompanion.path(for: config.finalURL)
            try? FileManager.default.removeItem(at: cURL)
            let cw = try AVAssetWriter(outputURL: cURL, fileType: .m4a)
            if config.crashSafe {
                cw.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
            }
            let aSettings = Self.buildAudioSettings(bitrateKbps: config.audioBitrateKbps)
            let dIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            dIn.expectsMediaDataInRealTime = true
            let mIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            mIn.expectsMediaDataInRealTime = true
            if cw.canAdd(dIn) && cw.canAdd(mIn) {
                cw.add(dIn)
                cw.add(mIn)
                self.companionWriter = cw
                self.companionDesktopInput = dIn
                self.companionMicInput = mIn
                self.companionURL = cURL
            } else {
                self.companionURL = nil
            }
        } else {
            self.companionURL = nil
        }

        guard videoWriter.startWriting() else {
            throw NSError(domain: "Framelock", code: 31, userInfo: [
                NSLocalizedDescriptionKey: videoWriter.error?.localizedDescription ?? "Failed to start MP4 writer."
            ])
        }
        if let cw = companionWriter, !cw.startWriting() {
            Log.warn("Editing audio companion failed to start: \(cw.error?.localizedDescription ?? "")")
            companionWriter = nil
            companionDesktopInput = nil
            companionMicInput = nil
        }
    }

    // MARK: - Live Controls (thread-safe)

    func pause(at hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        queue.sync {
            guard state == .recording else { return }
            state = .paused
            pauseHostTime = hostTime
            let videoEnd = lastVideoFilePTS.isValid ? CMTimeAdd(lastVideoFilePTS, frameDuration) : .zero
            let audioEnd = CMTime(value: CMTimeValue(writtenAudioFrames), timescale: CMTimeScale(AudioMixer.sampleRate))
            pauseCutoffFileTime = CMTimeMaximum(videoEnd, audioEnd)
            Log.info("Recording paused at \(String(format: "%.3f", CMTimeGetSeconds(pauseCutoffFileTime)))s")
        }
    }

    /// Resumes immediately on the monotonic timeline so narration over a static slide is never dropped
    /// waiting for ScreenCaptureKit to emit a new video frame.
    func resume(at hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        queue.sync {
            guard state == .paused else { return }
            resumeHostTime = hostTime
            pauseHostTime = .invalid
            fadeInRemainingFrames = 240 // 5ms smooth click-free fade-in

            if sessionStarted {
                let elapsedHost = CMTimeSubtract(hostTime, startHostTime)
                pausedAccumulated = CMTimeSubtract(elapsedHost, pauseCutoffFileTime)
                let targetAudioFrames = Int64((CMTimeGetSeconds(pauseCutoffFileTime) * Double(AudioMixer.sampleRate)).rounded())
                writtenAudioFrames = max(writtenAudioFrames, targetAudioFrames)
                state = .recording

                // Emit the held frame right at the resume boundary so video stays continuous over a static screen.
                if let held = lastVideoBuffer,
                   videoWriter.status == .writing,
                   videoInput.isReadyForMoreMediaData {
                    var resumePTS = pauseCutoffFileTime
                    if lastVideoFilePTS.isValid && resumePTS <= lastVideoFilePTS {
                        resumePTS = CMTimeAdd(lastVideoFilePTS, CMTime(value: 1, timescale: 60_000))
                    }
                    if pixelBufferAdaptor.append(held, withPresentationTime: resumePTS) {
                        lastVideoFilePTS = resumePTS
                        frameCount += 1
                    }
                }
            } else {
                state = .recording
            }
            Log.info("Recording resumed at \(String(format: "%.3f", CMTimeGetSeconds(pauseCutoffFileTime)))s")
        }
    }

    func addMarker(label: String) -> ChapterMarker {
        queue.sync {
            let t = currentRecordedSecondsLocked()
            let marker = ChapterMarker(timeSeconds: t, label: label)
            markers.append(marker)
            return marker
        }
    }

    func currentRecordedSeconds() -> Double {
        queue.sync { currentRecordedSecondsLocked() }
    }

    func currentFileSizeBytes() -> Int64 {
        let v = (try? FileManager.default.attributesOfItem(atPath: activeVideoURL.path)[.size] as? Int64) ?? 0
        let c = companionURL.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64) } ?? 0
        return v + c
    }

    private func currentRecordedSecondsLocked() -> Double {
        if state == .paused {
            return max(0, CMTimeGetSeconds(pauseCutoffFileTime))
        }
        let videoSec = lastVideoFilePTS.isValid ? CMTimeGetSeconds(CMTimeAdd(lastVideoFilePTS, frameDuration)) : 0
        let audioSec = Double(writtenAudioFrames) / Double(AudioMixer.sampleRate)
        return max(0, max(videoSec, audioSec))
    }

    // MARK: - Media Append

    func appendVideo(pixelBuffer: CVPixelBuffer, hostTime: CMTime) {
        queue.async { [weak self] in
            self?.appendVideoLocked(pixelBuffer: pixelBuffer, hostTime: hostTime)
        }
    }

    /// Synchronous append used by deterministic headless self-tests (waits for encoder readiness).
    func appendVideoSync(pixelBuffer: CVPixelBuffer, hostTime: CMTime) {
        let deadline = CFAbsoluteTimeGetCurrent() + 5.0
        while CFAbsoluteTimeGetCurrent() < deadline {
            let ready = queue.sync { state != .recording ? true : videoInput.isReadyForMoreMediaData }
            if ready { break }
            usleep(1000)
        }
        queue.sync {
            appendVideoLocked(pixelBuffer: pixelBuffer, hostTime: hostTime)
        }
    }

    private func appendVideoLocked(pixelBuffer: CVPixelBuffer, hostTime: CMTime) {
        guard state == .recording else { return }
        guard videoWriter.status == .writing else {
            writerError = videoWriter.error?.localizedDescription ?? "Video writer stopped"
            return
        }
        guard videoInput.isReadyForMoreMediaData else { return }

        if !sessionStarted {
            startHostTime = hostTime
            pausedAccumulated = .zero
            videoWriter.startSession(atSourceTime: .zero)
            companionWriter?.startSession(atSourceTime: .zero)
            sessionStarted = true
        }

        var filePTS = CMTimeSubtract(CMTimeSubtract(hostTime, startHostTime), pausedAccumulated)
        if filePTS < .zero { filePTS = .zero }

        // Strict monotonic PTS check (prevents AVAssetWriter rejection on identical timestamps)
        if lastVideoFilePTS.isValid && filePTS <= lastVideoFilePTS {
            filePTS = CMTimeAdd(lastVideoFilePTS, CMTime(value: 1, timescale: 60_000))
        }

        if pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: filePTS) {
            lastVideoFilePTS = filePTS
            lastVideoBuffer = pixelBuffer
            frameCount += 1
        } else if let err = videoWriter.error {
            writerError = err.localizedDescription
        }
    }

    func appendAudio(block: AudioMixBlock) {
        queue.async { [weak self] in
            self?.appendAudioLocked(block: block)
        }
    }

    func appendAudioSync(block: AudioMixBlock) {
        queue.sync {
            appendAudioLocked(block: block)
        }
    }

    private func appendAudioLocked(block: AudioMixBlock) {
        guard sessionStarted, state != .finished else { return }
        guard let mixIn = mixAudioInput, mixIn.isReadyForMoreMediaData else { return }

        let sr = Double(AudioMixer.sampleRate)
        let blockStartSec = CMTimeGetSeconds(block.hostTime)
        let blockEndSec = blockStartSec + Double(block.frameCount) / sr
        var sliceStart = 0
        var sliceEnd = block.frameCount

        if state == .paused {
            // Drain any remaining audio spoken BEFORE Pause arrived through the mixer's 80ms buffer.
            guard pauseHostTime.isValid else { return }
            let cutoffSec = CMTimeGetSeconds(pauseHostTime)
            if blockStartSec >= cutoffSec { return }
            if blockEndSec > cutoffSec {
                sliceEnd = max(0, min(block.frameCount, Int(((cutoffSec - blockStartSec) * sr).rounded())))
            }
        } else {
            // While recording, discard audio spoken BEFORE start or during a paused interval.
            let floorTime = resumeHostTime.isValid ? resumeHostTime : startHostTime
            if floorTime.isValid {
                let floorSec = CMTimeGetSeconds(floorTime)
                if blockEndSec <= floorSec { return }
                if blockStartSec < floorSec {
                    sliceStart = max(0, min(block.frameCount, Int(((floorSec - blockStartSec) * sr).rounded())))
                }
            }
        }

        let framesToWrite = sliceEnd - sliceStart
        guard framesToWrite > 0 else { return }

        let lo = sliceStart * 2
        let hi = sliceEnd * 2
        var mixSamples = (sliceStart == 0 && sliceEnd == block.frameCount) ? block.mix : Array(block.mix[lo..<hi])
        var desktopSamples = (sliceStart == 0 && sliceEnd == block.frameCount) ? block.desktop : Array(block.desktop[lo..<hi])
        var micSamples = (sliceStart == 0 && sliceEnd == block.frameCount) ? block.mic : Array(block.mic[lo..<hi])

        // Apply smooth 5ms click-free fade-in right after Resume
        if state == .recording && fadeInRemainingFrames > 0 {
            let fadeFrames = min(fadeInRemainingFrames, framesToWrite)
            let totalFade: Float = 240.0
            for i in 0..<fadeFrames {
                let done = totalFade - Float(fadeInRemainingFrames - i)
                let g = max(0, min(1, done / totalFade))
                mixSamples[i * 2] *= g; mixSamples[i * 2 + 1] *= g
                desktopSamples[i * 2] *= g; desktopSamples[i * 2 + 1] *= g
                micSamples[i * 2] *= g; micSamples[i * 2 + 1] *= g
            }
            fadeInRemainingFrames -= fadeFrames
        }

        let pts = CMTime(value: CMTimeValue(writtenAudioFrames), timescale: CMTimeScale(AudioMixer.sampleRate))
        if let sb = AudioMixer.makeSampleBuffer(from: mixSamples, pts: pts) {
            _ = mixIn.append(sb)
        }
        if let dIn = companionDesktopInput, dIn.isReadyForMoreMediaData,
           let sb = AudioMixer.makeSampleBuffer(from: desktopSamples, pts: pts) {
            _ = dIn.append(sb)
        }
        if let mIn = companionMicInput, mIn.isReadyForMoreMediaData,
           let sb = AudioMixer.makeSampleBuffer(from: micSamples, pts: pts) {
            _ = mIn.append(sb)
        }
        writtenAudioFrames += Int64(framesToWrite)
        if state == .paused {
            let audioEnd = CMTime(value: CMTimeValue(writtenAudioFrames), timescale: CMTimeScale(AudioMixer.sampleRate))
            pauseCutoffFileTime = CMTimeMaximum(pauseCutoffFileTime, audioEnd)
        }
    }

    // MARK: - Finalization, Crash-Safe Faststart Remux, & Chapters

    func finish() async throws -> RecordingResult {
        let snapshot: (frames: Int, duration: Double, markers: [ChapterMarker], err: String?, started: Bool) = queue.sync {
            state = .finished
            let videoDur = lastVideoFilePTS.isValid ? CMTimeGetSeconds(CMTimeAdd(lastVideoFilePTS, frameDuration)) : 0
            let audioDur = Double(writtenAudioFrames) / Double(AudioMixer.sampleRate)
            // Extend trailing static frame to audio end if narration continued over an unchanging screen.
            if sessionStarted, audioDur > videoDur + 0.05,
               let held = lastVideoBuffer,
               videoWriter.status == .writing,
               videoInput.isReadyForMoreMediaData {
                let endPTS = CMTime(seconds: audioDur, preferredTimescale: 60_000)
                if !lastVideoFilePTS.isValid || endPTS > lastVideoFilePTS {
                    if pixelBufferAdaptor.append(held, withPresentationTime: endPTS) {
                        lastVideoFilePTS = endPTS
                        frameCount += 1
                    }
                }
            }
            let dur = max(videoDur, audioDur)
            videoInput.markAsFinished()
            mixAudioInput?.markAsFinished()
            companionDesktopInput?.markAsFinished()
            companionMicInput?.markAsFinished()
            return (frameCount, max(0, dur), markers, writerError, sessionStarted)
        }

        await videoWriter.finishWriting()
        if let cw = companionWriter {
            await cw.finishWriting()
        }

        guard snapshot.started, snapshot.frames > 0, videoWriter.status == .completed else {
            let keepPartial = snapshot.started && snapshot.frames > 0 && FileManager.default.fileExists(atPath: activeVideoURL.path)
            if !keepPartial {
                try? FileManager.default.removeItem(at: activeVideoURL)
                if let cURL = companionURL { try? FileManager.default.removeItem(at: cURL) }
            }
            let underlying = (videoWriter.error as NSError?)?.userInfo[NSUnderlyingErrorKey].map { " (\($0))" } ?? ""
            var msg = snapshot.err ?? ((videoWriter.error?.localizedDescription ?? "No video frames were recorded.") + underlying)
            if keepPartial {
                msg += " Partial crash-safe recording kept at \(activeVideoURL.path)."
            }
            throw NSError(domain: "Framelock", code: 32, userInfo: [NSLocalizedDescriptionKey: msg])
        }

        let hasChapters = config.saveMarkers && !snapshot.markers.isEmpty
        var outputURL = activeVideoURL

        // Remux crash-safe fragmented recording (or embed MP4 chapter track) via zero-reencode passthrough!
        if config.crashSafe || hasChapters {
            let targetURL: URL
            let needsRenameInPlace = !config.crashSafe
            if needsRenameInPlace {
                targetURL = config.finalURL.deletingLastPathComponent()
                    .appendingPathComponent(".\(UUID().uuidString).chapters.\(config.container.fileExtension)")
            } else {
                targetURL = config.finalURL
            }

            do {
                try await CrashSafeRemuxer.remux(
                    from: activeVideoURL,
                    to: targetURL,
                    container: config.container,
                    chapters: hasChapters ? snapshot.markers : [],
                    totalDurationSeconds: snapshot.duration
                )
                if needsRenameInPlace {
                    _ = try FileManager.default.replaceItemAt(config.finalURL, withItemAt: targetURL)
                } else {
                    try? FileManager.default.removeItem(at: activeVideoURL)
                }
                outputURL = config.finalURL
            } catch {
                try? FileManager.default.removeItem(at: targetURL)
                Log.error("Remux/chapter finalize failed; keeping crash-safe recording intact", error)
                // Crash-safe file is STILL valid playable MP4 — never lose a take!
                if config.crashSafe {
                    outputURL = activeVideoURL
                }
            }
        }

        // Write ready-to-paste YouTube chapter list alongside the video
        var chaptersFile: URL? = nil
        if hasChapters {
            let txtURL = AudioCompanion.chaptersPath(for: outputURL)
            let text = Formatters.youtubeChaptersText(markers: snapshot.markers)
            try? text.write(to: txtURL, atomically: true, encoding: .utf8)
            chaptersFile = txtURL
        }

        let finalBytes = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? 0
        Log.info("Recording saved: \(outputURL.lastPathComponent) (\(String(format: "%.2f", snapshot.duration))s, \(snapshot.frames) frames, \(Formatters.bytes(finalBytes)))")

        return RecordingResult(
            finalURL: outputURL,
            companionAudioURL: companionURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil },
            chaptersFileURL: chaptersFile,
            durationSeconds: snapshot.duration,
            fileSizeBytes: finalBytes,
            frameCount: snapshot.frames,
            markers: snapshot.markers
        )
    }

    // MARK: - VideoToolbox & AAC Settings

    private static func buildVideoSettings(config: RecordingWriterConfig) -> [String: Any] {
        let isHEVC = (config.codec == .auto || config.codec == .hevc)
        let codecType: AVVideoCodecType = isHEVC ? .hevc : .h264

        var compression: [String: Any] = [
            kVTCompressionPropertyKey_RealTime as String: true,
            AVVideoMaxKeyFrameIntervalKey: max(1, config.fps * config.keyframeSeconds),
            AVVideoExpectedSourceFrameRateKey: config.fps,
            // H.264 B-frame reordering fails fragmented MP4 writing (-16341) across static-frame pauses;
            // keep reordering on HEVC only and use low-latency I/P frames for H.264.
            AVVideoAllowFrameReorderingKey: isHEVC
        ]

        if isHEVC {
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel
        } else {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        switch config.rateControl {
        case .constantQuality:
            if isHEVC {
                compression[AVVideoQualityKey] = Presets.videoToolboxQuality(from: config.quality)
            } else {
                // H.264 VideoToolbox ignores AVVideoQualityKey on some macOS builds; derive clean high bitrate from quality.
                let suggested = Presets.suggestedBitrateMbps(width: config.width, height: config.height, fps: config.fps)
                let scale = pow(2.0, Double(20 - config.quality) / 6.0)
                let targetMbps = max(4, min(250, Int((Double(suggested) * scale).rounded())))
                compression[AVVideoAverageBitRateKey] = targetMbps * 1_000_000
            }
        case .vbr:
            compression[AVVideoAverageBitRateKey] = max(2, config.bitrateMbps) * 1_000_000
        }

        return [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: config.width,
            AVVideoHeightKey: config.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: compression
        ]
    }

    private static func buildAudioSettings(bitrateKbps: Int) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioMixer.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: bitrateKbps * 1000
        ]
    }
}

/// Zero-reencode passthrough remuxer: converts a crash-safe fragmented recording into
/// a clean faststart MP4/MOV (`moov` atom at front) and embeds native QuickTime/MP4 chapter markers.
enum CrashSafeRemuxer {
    static func remux(
        from sourceURL: URL,
        to destinationURL: URL,
        container: ContainerFormat,
        chapters: [ChapterMarker],
        totalDurationSeconds: Double
    ) async throws {
        try? FileManager.default.removeItem(at: destinationURL)

        let asset = AVURLAsset(url: sourceURL)
        let reader = try AVAssetReader(asset: asset)
        let fileType: AVFileType = container == .mov ? .mov : .mp4
        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = true

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        var pairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        var primaryVideoInput: AVAssetWriterInput?

        for vt in videoTracks {
            let out = AVAssetReaderTrackOutput(track: vt, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            let descs = try await vt.load(.formatDescriptions)
            let inp = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: descs.first)
            inp.expectsMediaDataInRealTime = false
            inp.transform = try await vt.load(.preferredTransform)
            reader.add(out)
            writer.add(inp)
            pairs.append((out, inp))
            if primaryVideoInput == nil { primaryVideoInput = inp }
        }

        for at in audioTracks {
            let out = AVAssetReaderTrackOutput(track: at, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            let descs = try await at.load(.formatDescriptions)
            let inp = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: descs.first)
            inp.expectsMediaDataInRealTime = false
            reader.add(out)
            writer.add(inp)
            pairs.append((out, inp))
        }

        // Optional native 3GPP Timed Text (tx3g) chapter track recognized by QuickTime, Final Cut, VLC & AVFoundation.
        var chapterInput: AVAssetWriterInput?
        var chapterSamples: [CMSampleBuffer] = []
        let normalizedChapters = normalizeChapters(chapters, totalDuration: totalDurationSeconds)
        if !normalizedChapters.isEmpty, let vIn = primaryVideoInput, let textDesc = makeTX3GFormatDescription() {
            let tIn = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: textDesc)
            tIn.expectsMediaDataInRealTime = false
            tIn.marksOutputTrackAsEnabled = false
            tIn.extendedLanguageTag = "en"
            if writer.canAdd(tIn) {
                writer.add(tIn)
                vIn.addTrackAssociation(withTrackOf: tIn, type: AVAssetTrack.AssociationType.chapterList.rawValue)
                chapterInput = tIn
                for (idx, ch) in normalizedChapters.enumerated() {
                    let endSec = (idx + 1 < normalizedChapters.count)
                        ? normalizedChapters[idx + 1].timeSeconds
                        : max(ch.timeSeconds + 0.1, totalDurationSeconds)
                    if let sb = makeTX3GSampleBuffer(title: ch.label, start: ch.timeSeconds, duration: max(0.05, endSec - ch.timeSeconds), desc: textDesc) {
                        chapterSamples.append(sb)
                    }
                }
            }
        }

        guard reader.startReading() else {
            throw NSError(domain: "Framelock", code: 40, userInfo: [NSLocalizedDescriptionKey: reader.error?.localizedDescription ?? "Remux reader failed"])
        }
        guard writer.startWriting() else {
            throw NSError(domain: "Framelock", code: 41, userInfo: [NSLocalizedDescriptionKey: writer.error?.localizedDescription ?? "Remux writer failed"])
        }
        writer.startSession(atSourceTime: .zero)

        // Pump video, audio, and chapter tracks concurrently so AVAssetWriter interleaves cleanly.
        try await withThrowingTaskGroup(of: Void.self) { group in
            if let cIn = chapterInput {
                nonisolated(unsafe) let chapIn = cIn
                nonisolated(unsafe) let chapBufs = chapterSamples
                group.addTask {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        let q = DispatchQueue(label: "com.framelock.remux.chapters")
                        var idx = 0
                        var done = false
                        chapIn.requestMediaDataWhenReady(on: q) {
                            while !done && chapIn.isReadyForMoreMediaData {
                                if idx < chapBufs.count {
                                    if !chapIn.append(chapBufs[idx]) {
                                        done = true
                                        chapIn.markAsFinished()
                                        cont.resume(throwing: NSError(domain: "Framelock", code: 44, userInfo: [NSLocalizedDescriptionKey: "Failed appending chapter track."]))
                                        return
                                    }
                                    idx += 1
                                } else {
                                    done = true
                                    chapIn.markAsFinished()
                                    cont.resume(returning: ())
                                    return
                                }
                            }
                        }
                    }
                }
            }
            for (idx, pair) in pairs.enumerated() {
                nonisolated(unsafe) let readerOut = pair.0
                nonisolated(unsafe) let writerIn = pair.1
                group.addTask {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        let q = DispatchQueue(label: "com.framelock.remux.\(idx)")
                        var done = false
                        writerIn.requestMediaDataWhenReady(on: q) {
                            while !done && writerIn.isReadyForMoreMediaData {
                                if let sb = readerOut.copyNextSampleBuffer() {
                                    if !writerIn.append(sb) {
                                        done = true
                                        writerIn.markAsFinished()
                                        cont.resume(throwing: NSError(domain: "Framelock", code: 42, userInfo: [NSLocalizedDescriptionKey: "Failed copying track during remux."]))
                                        return
                                    }
                                } else {
                                    done = true
                                    writerIn.markAsFinished()
                                    cont.resume(returning: ())
                                    return
                                }
                            }
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw NSError(domain: "Framelock", code: 43, userInfo: [NSLocalizedDescriptionKey: writer.error?.localizedDescription ?? "Remux finalization failed"])
        }
    }

    private static func makeTX3GFormatDescription() -> CMFormatDescription? {
        let tx3gBody: [UInt8] = [
            0x00, 0x00, 0x00, 0x00, // displayFlags
            0x01, 0xFF,             // horizontal / vertical justification
            0x00, 0x00, 0x00, 0xFF, // bgColorRGBA
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // defaultTextBox
            0x00, 0x00, 0x00, 0x00, // startChar, endChar
            0x00, 0x01, 0x00, 0x12, // fontID=1, faceStyle=0, fontSize=18
            0xFF, 0xFF, 0xFF, 0xFF, // textColorRGBA
            // ftab atom: 1 font ("Arial")
            0x00, 0x00, 0x00, 0x12,
            0x66, 0x74, 0x61, 0x62,
            0x00, 0x01, 0x00, 0x01,
            0x05, 0x41, 0x72, 0x69, 0x61, 0x6C
        ]
        var entry = Data()
        var totalSize = UInt32(16 + tx3gBody.count).bigEndian
        withUnsafeBytes(of: &totalSize) { entry.append(contentsOf: $0) }
        entry.append(contentsOf: "tx3g".utf8)
        entry.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 1]) // reserved + dataRefIndex=1
        entry.append(contentsOf: tx3gBody)

        var desc: CMFormatDescription?
        let status = entry.withUnsafeBytes { raw -> OSStatus in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
            return CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(
                allocator: kCFAllocatorDefault,
                bigEndianTextDescriptionData: ptr,
                size: entry.count,
                flavor: nil,
                mediaType: kCMMediaType_Text,
                formatDescriptionOut: &desc
            )
        }
        return status == noErr ? desc : nil
    }

    private static func makeTX3GSampleBuffer(title: String, start: Double, duration: Double, desc: CMFormatDescription) -> CMSampleBuffer? {
        let utf8 = Data(title.utf8.prefix(1024))
        var payload = Data()
        var lenBE = UInt16(utf8.count).bigEndian
        withUnsafeBytes(of: &lenBE) { payload.append(contentsOf: $0) }
        payload.append(utf8)

        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: payload.count, flags: 0, blockBufferOut: &bb
        ) == noErr, let bb else { return nil }

        let copyStatus = payload.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: payload.count)
        }
        guard copyStatus == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(seconds: duration, preferredTimescale: 600),
            presentationTimeStamp: CMTime(seconds: start, preferredTimescale: 600),
            decodeTimeStamp: .invalid
        )
        var size = payload.count
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: desc,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb
        ) == noErr else { return nil }
        return sb
    }

    private static func normalizeChapters(_ markers: [ChapterMarker], totalDuration: Double) -> [ChapterMarker] {
        guard !markers.isEmpty else { return [] }
        var sorted = markers.sorted { $0.timeSeconds < $1.timeSeconds }
        if sorted[0].timeSeconds > 0.5 {
            sorted.insert(ChapterMarker(timeSeconds: 0, label: "Start"), at: 0)
        }
        return sorted.map { m in
            ChapterMarker(timeSeconds: min(max(0, m.timeSeconds), max(0, totalDuration - 0.05)), label: m.label)
        }
    }
}
