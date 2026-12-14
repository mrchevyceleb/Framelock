import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import ImageIO
import UniformTypeIdentifiers
import AppKit
import CryptoKit

/// Companion editing audio lives right beside the video (`video.mp4.audio.m4a`)
/// so the video itself always has a single unambiguous combined playback track.
enum AudioCompanion {
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    static func path(for videoURL: URL) -> URL {
        URL(fileURLWithPath: videoURL.path + ".audio.m4a")
    }

    static func chaptersPath(for videoURL: URL) -> URL {
        videoURL.deletingPathExtension().appendingPathExtension("chapters.txt")
    }

    static func exists(for videoURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: path(for: videoURL).path)
    }

    static func moveAlongside(from audioURL: URL?, to videoURL: URL) throws {
        guard let audioURL, FileManager.default.fileExists(atPath: audioURL.path) else { return }
        let dst = path(for: videoURL)
        guard audioURL.standardizedFileURL != dst.standardizedFileURL else { return }
        if FileManager.default.fileExists(atPath: dst.path) {
            try FileManager.default.removeItem(at: dst)
        }
        try FileManager.default.moveItem(at: audioURL, to: dst)
    }
}

struct MediaInfo: Equatable {
    let url: URL
    let durationSeconds: Double
    let width: Int
    let height: Int
    let fps: Double
    let videoCodec: String
    let videoTrackCount: Int
    let audioTrackCount: Int
    let companionAudioURL: URL?
    let hasSeparateTracks: Bool
    let chapterCount: Int

    var hasVideo: Bool { videoTrackCount > 0 && width > 0 && height > 0 }
    var canFixAudio: Bool { audioTrackCount > 0 || hasSeparateTracks }

    var metaSummary: String {
        var parts: [String] = []
        if hasVideo { parts.append("\(width)×\(height)") }
        if fps > 0 { parts.append("\(Int(fps.rounded())) fps") }
        if hasSeparateTracks {
            parts.append("mixed audio · editing audio saved")
        } else if audioTrackCount == 1 {
            parts.append("mixed audio")
        } else if audioTrackCount == 0 {
            parts.append("no audio")
        } else {
            parts.append("\(audioTrackCount) audio tracks")
        }
        if chapterCount > 0 {
            parts.append("\(chapterCount) chapters")
        }
        return parts.joined(separator: " · ")
    }
}

enum MediaInspector {
    static func inspect(url: URL) async throws -> MediaInfo {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let durationSec = max(0, CMTimeGetSeconds(duration).isFinite ? CMTimeGetSeconds(duration) : 0)

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        var width = 0
        var height = 0
        var fps = 0.0
        var codecName = ""

        if let vt = videoTracks.first {
            let naturalSize = try await vt.load(.naturalSize)
            let transform = try await vt.load(.preferredTransform)
            let transformed = naturalSize.applying(transform)
            width = abs(Int(transformed.width.rounded()))
            height = abs(Int(transformed.height.rounded()))
            let nominal = try await vt.load(.nominalFrameRate)
            fps = Double(nominal)
            let descs = try await vt.load(.formatDescriptions)
            if let desc = descs.first {
                let sub = CMFormatDescriptionGetMediaSubType(desc)
                codecName = fourCCString(sub)
            }
        }

        let companion = AudioCompanion.path(for: url)
        var validCompanion: URL? = nil
        var hasSeparate = false
        if FileManager.default.fileExists(atPath: companion.path) {
            let compAsset = AVURLAsset(url: companion)
            let compAudio = (try? await compAsset.loadTracks(withMediaType: .audio)) ?? []
            if compAudio.count >= 2 {
                validCompanion = companion
                hasSeparate = true
            }
        }

        let locales = (try? await asset.load(.availableChapterLocales)) ?? []
        var chapterCount = 0
        if let loc = locales.first {
            let groups = (try? await asset.loadChapterMetadataGroups(withTitleLocale: loc, containingItemsWithCommonKeys: [])) ?? []
            chapterCount = groups.count
        }

        return MediaInfo(
            url: url,
            durationSeconds: durationSec,
            width: width,
            height: height,
            fps: fps,
            videoCodec: codecName,
            videoTrackCount: videoTracks.count,
            audioTrackCount: audioTracks.count,
            companionAudioURL: validCompanion,
            hasSeparateTracks: hasSeparate,
            chapterCount: chapterCount
        )
    }

    /// Headless-safe pure ImageIO/AVFoundation thumbnail grabber (never touches AppKit).
    static func thumbnailCGImage(for url: URL, cacheKey: String, atSeconds: Double, writeCache: Bool = true) async -> CGImage? {
        let digest = SHA256.hash(data: Data(cacheKey.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let thumbURL = Paths.thumbs.appendingPathComponent("\(digest).jpg")
        if writeCache, FileManager.default.fileExists(atPath: thumbURL.path),
           let src = CGImageSourceCreateWithURL(thumbURL as CFURL, nil),
           let cached = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            return cached
        }

        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320, height: 180)
        let time = CMTime(seconds: max(0, atSeconds), preferredTimescale: 600)

        guard let cgImage = try? await gen.image(at: time).image else { return nil }
        if writeCache, let dest = CGImageDestinationCreateWithURL(thumbURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            let props = [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
            CGImageDestinationAddImage(dest, cgImage, props)
            CGImageDestinationFinalize(dest)
        }
        return cgImage
    }

    static func thumbnail(for url: URL, cacheKey: String, atSeconds: Double) async -> NSImage? {
        guard let cg = await thumbnailCGImage(for: url, cacheKey: cacheKey, atSeconds: atSeconds) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "vid"
    }
}

struct RemixLevels: Equatable {
    var desktop: Float = 1.0
    var mic: Float = 1.0
}

/// Lossless video-passthrough audio rebalancer matching Framelock's Fix Audio feature.
/// Video packets are copied bit-for-bit untouched; only the combined AAC mix track is rebuilt
/// from the separate editing companion tracks (or single track) using SoftClip(d*gD + m*gM).
enum AudioRemixer {
    enum RemixError: LocalizedError {
        case noAudioTracks
        case exportFailed(String)

        var errorDescription: String? {
            switch self {
            case .noAudioTracks: return "This recording has no audio to rebalance."
            case .exportFailed(let m): return m
            }
        }
    }

    static func suggestRemixURL(for input: URL) -> URL {
        let dir = input.deletingLastPathComponent()
        let ext = input.pathExtension
        var stem = input.deletingPathExtension().lastPathComponent
        if let range = stem.range(of: #" \(remix(?: \d+)?\)$"#, options: .regularExpression) {
            stem.removeSubrange(range)
        }
        var candidate = dir.appendingPathComponent("\(stem) (remix).\(ext)")
        var idx = 2
        while FileManager.default.fileExists(atPath: candidate.path)
            || AudioCompanion.exists(for: candidate) {
            candidate = dir.appendingPathComponent("\(stem) (remix \(idx)).\(ext)")
            idx += 1
        }
        return candidate
    }

    static func export(
        input: URL,
        info: MediaInfo,
        levels: RemixLevels,
        replaceOriginal: Bool,
        audioBitrateKbps: Int = 256,
        progress: ((Double) -> Void)? = nil
    ) async throws -> URL {
        guard info.canFixAudio else { throw RemixError.noAudioTracks }

        let dir = input.deletingLastPathComponent()
        let ext = input.pathExtension.lowercased()
        let fileType: AVFileType = ext == "mov" ? .mov : .mp4
        let tempVideo = dir.appendingPathComponent(".\(UUID().uuidString).remix.\(ext)")
        let tempCompanion = AudioCompanion.path(for: tempVideo)

        defer {
            try? FileManager.default.removeItem(at: tempVideo)
            try? FileManager.default.removeItem(at: tempCompanion)
        }

        // 1. Decode separate tracks (or single mix track) into 48 kHz stereo Float32 and mix with SoftClip.
        let mixedSamples: [Float]
        if let compURL = info.companionAudioURL, info.hasSeparateTracks {
            let compAsset = AVURLAsset(url: compURL)
            let tracks = try await compAsset.loadTracks(withMediaType: .audio)
            guard tracks.count >= 2 else { throw RemixError.noAudioTracks }
            let desktopPCM = try await decodeTrackToStereo48k(asset: compAsset, track: tracks[0])
            let micPCM = try await decodeTrackToStereo48k(asset: compAsset, track: tracks[1])
            let count = max(desktopPCM.count, micPCM.count)
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let d = i < desktopPCM.count ? desktopPCM[i] : 0
                let m = i < micPCM.count ? micPCM[i] : 0
                out[i] = AudioMixer.softClip(d * levels.desktop + m * levels.mic)
            }
            mixedSamples = out
        } else {
            let mainAsset = AVURLAsset(url: input)
            let tracks = try await mainAsset.loadTracks(withMediaType: .audio)
            guard let only = tracks.first else { throw RemixError.noAudioTracks }
            let pcm = try await decodeTrackToStereo48k(asset: mainAsset, track: only)
            let g = levels.desktop
            if g <= 1.0 {
                mixedSamples = pcm.map { $0 * g }
            } else {
                mixedSamples = pcm.map { AudioMixer.softClip($0 * g) }
            }
        }
        progress?(0.35)

        // 2. Remux video untouched (passthrough!) + encode rebuilt stereo AAC mix + copy chapters.
        let mainAsset = AVURLAsset(url: input)
        let reader = try AVAssetReader(asset: mainAsset)
        let writer = try AVAssetWriter(outputURL: tempVideo, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = true

        let videoTracks = try await mainAsset.loadTracks(withMediaType: .video)
        let textTracks = try await mainAsset.loadTracks(withMediaType: .text)
        let metadataTracks = try await mainAsset.loadTracks(withMediaType: .metadata)

        var videoOutput: AVAssetReaderTrackOutput?
        var videoInput: AVAssetWriterInput?
        if let vt = videoTracks.first {
            let out = AVAssetReaderTrackOutput(track: vt, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            let descs = try await vt.load(.formatDescriptions)
            let inp = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: descs.first)
            inp.expectsMediaDataInRealTime = false
            inp.transform = try await vt.load(.preferredTransform)
            reader.add(out)
            writer.add(inp)
            videoOutput = out
            videoInput = inp
        }

        var chapterOutput: AVAssetReaderTrackOutput?
        var chapterInput: AVAssetWriterInput?
        if let chTrack = textTracks.first ?? metadataTracks.first {
            let out = AVAssetReaderTrackOutput(track: chTrack, outputSettings: nil)
            let descs = try await chTrack.load(.formatDescriptions)
            let inp = AVAssetWriterInput(mediaType: chTrack.mediaType, outputSettings: nil, sourceFormatHint: descs.first)
            inp.expectsMediaDataInRealTime = false
            inp.marksOutputTrackAsEnabled = false
            inp.extendedLanguageTag = (try? await chTrack.load(.extendedLanguageTag)) ?? "en"
            if let videoInput {
                videoInput.addTrackAssociation(withTrackOf: inp, type: AVAssetTrack.AssociationType.chapterList.rawValue)
            }
            reader.add(out)
            writer.add(inp)
            chapterOutput = out
            chapterInput = inp
        }

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioMixer.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: audioBitrateKbps * 1000
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        writer.add(audioInput)

        guard reader.startReading() else {
            throw RemixError.exportFailed(reader.error?.localizedDescription ?? "Failed reading video")
        }
        guard writer.startWriting() else {
            throw RemixError.exportFailed(writer.error?.localizedDescription ?? "Failed creating output file")
        }
        writer.startSession(atSourceTime: .zero)

        let totalSec = max(0.01, info.durationSeconds)
        try await withThrowingTaskGroup(of: Void.self) { group in
            if let vOut = videoOutput, let vIn = videoInput {
                group.addTask {
                    try await Self.pumpPassthrough(from: vOut, to: vIn, totalSeconds: totalSec) { p in
                        progress?(0.35 + p * 0.45)
                    }
                }
            }
            if let cOut = chapterOutput, let cIn = chapterInput {
                group.addTask {
                    try await Self.pumpPassthrough(from: cOut, to: cIn, totalSeconds: totalSec, onProgress: nil)
                }
            }
            group.addTask {
                try await Self.pumpAudio(samples: mixedSamples, to: audioInput, maxSeconds: info.hasVideo ? info.durationSeconds : nil) { p in
                    progress?(0.80 + p * 0.18)
                }
            }
            try await group.waitForAll()
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw RemixError.exportFailed(writer.error?.localizedDescription ?? "Failed finishing remixed file")
        }

        if let compURL = info.companionAudioURL {
            try FileManager.default.copyItem(at: compURL, to: tempCompanion)
        }

        let remixURL = suggestRemixURL(for: input)
        try FileManager.default.moveItem(at: tempVideo, to: remixURL)
        if FileManager.default.fileExists(atPath: tempCompanion.path) {
            try AudioCompanion.moveAlongside(from: tempCompanion, to: remixURL)
        }

        progress?(1.0)
        if !replaceOriginal {
            return remixURL
        }

        // Replace safely: original goes to macOS Trash first, then remix takes its exact name & timestamps.
        let attrs = try? FileManager.default.attributesOfItem(atPath: input.path)
        try FileManager.default.trashItem(at: input, resultingItemURL: nil)
        try FileManager.default.moveItem(at: remixURL, to: input)
        let remixComp = AudioCompanion.path(for: remixURL)
        if FileManager.default.fileExists(atPath: remixComp.path) {
            let origComp = AudioCompanion.path(for: input)
            if FileManager.default.fileExists(atPath: origComp.path) {
                try? FileManager.default.trashItem(at: origComp, resultingItemURL: nil)
            }
            try AudioCompanion.moveAlongside(from: remixComp, to: input)
        }
        if let attrs {
            var preserved: [FileAttributeKey: Any] = [:]
            if let c = attrs[.creationDate] { preserved[.creationDate] = c }
            if let m = attrs[.modificationDate] { preserved[.modificationDate] = m }
            try? FileManager.default.setAttributes(preserved, ofItemAtPath: input.path)
        }
        return input
    }

    static func decodeTrackToStereo48k(asset: AVURLAsset, track: AVAssetTrack) async throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: AudioMixer.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(out)
        guard reader.startReading() else {
            throw RemixError.exportFailed(reader.error?.localizedDescription ?? "Failed decoding audio track")
        }
        var all: [Float] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var dataPtr: UnsafeMutablePointer<Int8>?
            if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPtr) == noErr,
               let dataPtr, length > 0 {
                let floatCount = length / MemoryLayout<Float>.size
                dataPtr.withMemoryRebound(to: Float.self, capacity: floatCount) { ptr in
                    all.append(contentsOf: UnsafeBufferPointer(start: ptr, count: floatCount))
                }
            }
        }
        return all
    }

    private static func pumpPassthrough(
        from output: AVAssetReaderTrackOutput,
        to input: AVAssetWriterInput,
        totalSeconds: Double,
        onProgress: ((Double) -> Void)?
    ) async throws {
        nonisolated(unsafe) let readerOut = output
        nonisolated(unsafe) let writerIn = input
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let q = DispatchQueue(label: "com.framelock.remix.copy")
            var done = false
            writerIn.requestMediaDataWhenReady(on: q) {
                while !done && writerIn.isReadyForMoreMediaData {
                    if let sb = readerOut.copyNextSampleBuffer() {
                        if let onProgress {
                            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                            if pts.isFinite { onProgress(min(1.0, max(0, pts / totalSeconds))) }
                        }
                        if !writerIn.append(sb) {
                            done = true
                            writerIn.markAsFinished()
                            cont.resume(throwing: RemixError.exportFailed("Failed appending passthrough track."))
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

    private static func pumpAudio(
        samples: [Float],
        to input: AVAssetWriterInput,
        maxSeconds: Double?,
        onProgress: ((Double) -> Void)?
    ) async throws {
        nonisolated(unsafe) let writerIn = input
        let totalFrames: Int
        if let maxSeconds, maxSeconds > 0 {
            totalFrames = min(samples.count / 2, Int((maxSeconds * Double(AudioMixer.sampleRate)).rounded()))
        } else {
            totalFrames = samples.count / 2
        }
        let block = AudioMixer.blockSize
        var frameOffset = 0

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let q = DispatchQueue(label: "com.framelock.remix.audio")
            var done = false
            writerIn.requestMediaDataWhenReady(on: q) {
                while !done && writerIn.isReadyForMoreMediaData {
                    if frameOffset >= totalFrames {
                        done = true
                        writerIn.markAsFinished()
                        cont.resume(returning: ())
                        return
                    }
                    let count = min(block, totalFrames - frameOffset)
                    let slice = Array(samples[(frameOffset * 2)..<((frameOffset + count) * 2)])
                    let pts = CMTime(value: CMTimeValue(frameOffset), timescale: CMTimeScale(AudioMixer.sampleRate))
                    if let sb = AudioMixer.makeSampleBuffer(from: slice, pts: pts) {
                        if !writerIn.append(sb) {
                            done = true
                            writerIn.markAsFinished()
                            cont.resume(throwing: RemixError.exportFailed("Failed encoding remixed audio."))
                            return
                        }
                    }
                    frameOffset += count
                    onProgress?(Double(frameOffset) / Double(max(1, totalFrames)))
                }
            }
        }
    }
}

/// Interactive dual-track live preview player for the Fix Audio window.
final class RemixPreviewPlayer: ObservableObject {
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var desktopLevel: Float = 0
    @Published var micLevel: Float = 0

    private var desktopPCM: [Float] = []
    private var micPCM: [Float] = []
    private var hasSeparate = false

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private let stateLock = NSLock()
    private var readFrame: Int = 0
    private var totalFrames: Int = 0
    private var desktopGain: Float = 1.0
    private var micGain: Float = 1.0
    private var latestDesktopPeak: Float = 0
    private var latestMicPeak: Float = 0
    private var uiTimer: Timer?

    func load(url: URL, info: MediaInfo) async throws {
        if let compURL = info.companionAudioURL, info.hasSeparateTracks {
            let compAsset = AVURLAsset(url: compURL)
            let tracks = try await compAsset.loadTracks(withMediaType: .audio)
            guard tracks.count >= 2 else { throw AudioRemixer.RemixError.noAudioTracks }
            desktopPCM = try await AudioRemixer.decodeTrackToStereo48k(asset: compAsset, track: tracks[0])
            micPCM = try await AudioRemixer.decodeTrackToStereo48k(asset: compAsset, track: tracks[1])
            hasSeparate = true
        } else {
            let mainAsset = AVURLAsset(url: url)
            let tracks = try await mainAsset.loadTracks(withMediaType: .audio)
            guard let only = tracks.first else { throw AudioRemixer.RemixError.noAudioTracks }
            desktopPCM = try await AudioRemixer.decodeTrackToStereo48k(asset: mainAsset, track: only)
            micPCM = []
            hasSeparate = false
        }

        let frames = max(desktopPCM.count / 2, micPCM.count / 2)
        stateLock.withLock {
            totalFrames = frames
            readFrame = 0
        }
        await MainActor.run {
            duration = Double(frames) / Double(AudioMixer.sampleRate)
            currentTime = 0
        }
        setupEngine()
    }

    func setGains(desktop: Float, mic: Float) {
        stateLock.withLock {
            desktopGain = max(0, desktop)
            micGain = max(0, mic)
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, duration))
        stateLock.withLock {
            readFrame = Int((clamped * Double(AudioMixer.sampleRate)).rounded())
        }
        currentTime = clamped
    }

    func togglePlay() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        let atEnd = stateLock.withLock { readFrame >= totalFrames }
        if atEnd { seek(to: 0) }
        try? engine.start()
        isPlaying = true
        startUITimer()
    }

    func pause() {
        engine.pause()
        isPlaying = false
        uiTimer?.invalidate()
        uiTimer = nil
        desktopLevel = 0
        micLevel = 0
    }

    func stop() {
        pause()
        engine.stop()
    }

    private func setupEngine() {
        if let existing = sourceNode {
            engine.detach(existing)
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(AudioMixer.sampleRate), channels: 2)!
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self else { return noErr }
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }

            let (start, total, gD, gM) = self.stateLock.withLock {
                let s = self.readFrame
                let advance = min(Int(frameCount), max(0, self.totalFrames - s))
                self.readFrame = s + advance
                return (s, self.totalFrames, self.desktopGain, self.micGain)
            }

            var dPeak: Float = 0
            var mPeak: Float = 0
            for i in 0..<Int(frameCount) {
                let idx = start + i
                if idx >= total {
                    outL[i] = 0
                    outR[i] = 0
                    continue
                }
                let si = idx * 2
                let dL = si + 1 < self.desktopPCM.count ? self.desktopPCM[si] * gD : 0
                let dR = si + 1 < self.desktopPCM.count ? self.desktopPCM[si + 1] * gD : 0
                let mL = self.hasSeparate && si + 1 < self.micPCM.count ? self.micPCM[si] * gM : 0
                let mR = self.hasSeparate && si + 1 < self.micPCM.count ? self.micPCM[si + 1] * gM : 0
                dPeak = max(dPeak, max(abs(dL), abs(dR)))
                mPeak = max(mPeak, max(abs(mL), abs(mR)))
                if self.hasSeparate || gD > 1.0 {
                    outL[i] = AudioMixer.softClip(dL + mL)
                    outR[i] = AudioMixer.softClip(dR + mR)
                } else {
                    outL[i] = dL
                    outR[i] = dR
                }
            }
            self.stateLock.withLock {
                self.latestDesktopPeak = max(self.latestDesktopPeak, dPeak)
                self.latestMicPeak = max(self.latestMicPeak, mPeak)
            }
            return noErr
        }
        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    private func startUITimer() {
        uiTimer?.invalidate()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let (frame, total, dPeak, mPeak) = self.stateLock.withLock {
                let dp = self.latestDesktopPeak
                let mp = self.latestMicPeak
                self.latestDesktopPeak = 0
                self.latestMicPeak = 0
                return (self.readFrame, self.totalFrames, dp, mp)
            }
            self.currentTime = Double(frame) / Double(AudioMixer.sampleRate)
            self.desktopLevel = max(dPeak, self.desktopLevel * 0.8)
            self.micLevel = max(mPeak, self.micLevel * 0.8)
            if frame >= total {
                self.pause()
            }
        }
    }
}
