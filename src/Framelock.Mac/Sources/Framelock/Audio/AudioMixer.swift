import Foundation
import CoreMedia
import AVFoundation

/// Ring buffer storing stereo interleaved Float32 samples on a shared 48 kHz timeline.
final class AudioTimelineBuffer {
    static let sampleRate = 48_000
    private let capacityFrames: Int
    private var storage: [Float]
    private var writeCursor: Int64 = 0
    private var hasAnchor = false
    private let lock = NSLock()

    init(seconds: Int = 4) {
        self.capacityFrames = Self.sampleRate * seconds
        self.storage = [Float](repeating: 0, count: capacityFrames * 2)
    }

    func reset() {
        lock.withLock {
            hasAnchor = false
            writeCursor = 0
            storage.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        }
    }

    /// Writes interleaved stereo samples starting at `framePosition` on the timeline.
    func write(at framePosition: Int64, samples: [Float]) {
        let frames = samples.count / 2
        guard frames > 0 else { return }
        lock.withLock {
            if !hasAnchor {
                writeCursor = framePosition
                hasAnchor = true
            }
            // Clear any gap between previous writeCursor and new framePosition (capped at buffer size).
            if framePosition > writeCursor {
                let gap = min(Int(framePosition - writeCursor), capacityFrames)
                for i in 0..<gap {
                    let idx = Int((writeCursor + Int64(i)) % Int64(capacityFrames))
                    let safeIdx = idx < 0 ? idx + capacityFrames : idx
                    storage[safeIdx * 2] = 0
                    storage[safeIdx * 2 + 1] = 0
                }
            }
            for i in 0..<frames {
                let pos = framePosition + Int64(i)
                let raw = Int(pos % Int64(capacityFrames))
                let idx = raw < 0 ? raw + capacityFrames : raw
                storage[idx * 2] = samples[i * 2]
                storage[idx * 2 + 1] = samples[i * 2 + 1]
            }
            writeCursor = max(writeCursor, framePosition + Int64(frames))
        }
    }

    /// Reads `frameCount` stereo frames starting at `framePosition` into `dest` (zero-fills unwritten regions).
    func read(at framePosition: Int64, frameCount: Int, into dest: inout [Float]) {
        let needed = frameCount * 2
        if dest.count != needed { dest = [Float](repeating: 0, count: needed) }
        lock.withLock {
            guard hasAnchor else {
                for i in 0..<needed { dest[i] = 0 }
                return
            }
            let oldest = writeCursor - Int64(capacityFrames)
            for i in 0..<frameCount {
                let pos = framePosition + Int64(i)
                if pos < oldest || pos >= writeCursor {
                    dest[i * 2] = 0
                    dest[i * 2 + 1] = 0
                } else {
                    let raw = Int(pos % Int64(capacityFrames))
                    let idx = raw < 0 ? raw + capacityFrames : raw
                    dest[i * 2] = storage[idx * 2]
                    dest[i * 2 + 1] = storage[idx * 2 + 1]
                }
            }
        }
    }
}

struct AudioMixControls {
    var desktopEnabled: Bool = true
    var desktopMuted: Bool = false
    var desktopVolume: Float = 1.0
    var micEnabled: Bool = true
    var micMuted: Bool = false
    var micVolume: Float = 1.0
    var micNoiseGate: Bool = false
    var micGateDb: Float = -45.0
    var micSyncOffsetMs: Int = 0
}

struct AudioMixBlock {
    let hostTime: CMTime
    let frameCount: Int
    let mix: [Float]
    let desktop: [Float]
    let mic: [Float]
}

/// Real-time 48 kHz stereo audio mixer matching Framelock's Windows AudioEngine:
/// mixes desktop + mic into 1024-sample blocks ~80 ms behind host time so jittery packets land in place,
/// applies smooth ramped gain, noise gate, mic sync offset, and Framelock's tanh SoftClip limiter.
final class AudioMixer {
    static let sampleRate = 48_000
    static let blockSize = 1024
    static let marginSamples: Int64 = 3_840 // 80 ms safety margin

    private let queue = DispatchQueue(label: "com.framelock.audiomixer", qos: .userInteractive)
    private let desktopBuffer = AudioTimelineBuffer()
    private let micBuffer = AudioTimelineBuffer()
    private let controlsLock = NSLock()
    private var controls = AudioMixControls()

    private var timer: DispatchSourceTimer?
    private var originHostSeconds: Double = 0
    private var readCursor: Int64 = 0
    private var running = false

    // Smooth DSP state (owned exclusively by `queue`)
    private var desktopGain: Float = 1.0
    private var micGain: Float = 1.0
    private var gateGain: Float = 1.0
    private var gateHoldBlocks = 0
    private var dBuf = [Float](repeating: 0, count: blockSize * 2)
    private var mBuf = [Float](repeating: 0, count: blockSize * 2)
    private var mixBuf = [Float](repeating: 0, count: blockSize * 2)

    // Smoothed UI peak levels (0..1)
    private let levelLock = NSLock()
    private var _desktopLevel: Float = 0
    private var _micLevel: Float = 0

    var desktopLevel: Float { levelLock.withLock { _desktopLevel } }
    var micLevel: Float { levelLock.withLock { _micLevel } }

    var onMixBlock: ((AudioMixBlock) -> Void)?

    /// Framelock's exact tanh soft-clipper (t = 0.9), identical to Windows AudioEngine.SoftClip.
    @inline(__always)
    static func softClip(_ x: Float) -> Float {
        let t: Float = 0.9
        let a = abs(x)
        if a <= t { return x }
        let y = t + (1.0 - t) * tanhf((a - t) / (1.0 - t))
        return x < 0 ? -y : y
    }

    func updateControls(_ newControls: AudioMixControls) {
        controlsLock.withLock { controls = newControls }
    }

    func start() {
        queue.sync {
            guard !running else { return }
            running = true
            desktopBuffer.reset()
            micBuffer.reset()
            originHostSeconds = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
            readCursor = -Self.marginSamples

            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in
                self?.tick()
            }
            timer = t
            t.resume()
        }
    }

    func stop() {
        queue.sync {
            guard running else { return }
            running = false
            timer?.cancel()
            timer = nil
            levelLock.withLock {
                _desktopLevel = 0
                _micLevel = 0
            }
        }
    }

    func pushDesktop(samples: [Float], hostTime: CMTime) {
        let pos = samplePosition(for: hostTime)
        desktopBuffer.write(at: pos, samples: samples)
    }

    func pushMic(samples: [Float], hostTime: CMTime) {
        let offsetFrames = controlsLock.withLock { Int64(controls.micSyncOffsetMs) * 48 }
        let pos = samplePosition(for: hostTime) + offsetFrames
        micBuffer.write(at: pos, samples: samples)
    }

    private func samplePosition(for hostTime: CMTime) -> Int64 {
        let sec = CMTimeGetSeconds(hostTime)
        guard sec.isFinite else { return nowSamples() }
        let delta = sec - originHostSeconds
        let measured = Int64((delta * Double(Self.sampleRate)).rounded())
        let now = nowSamples()
        // Clamp bogus timestamps far away from wall clock to arrival time.
        if abs(measured - now) > Int64(Self.sampleRate / 2) {
            return now - Int64(Self.blockSize)
        }
        return measured
    }

    private func nowSamples() -> Int64 {
        let nowSec = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        return Int64(((nowSec - originHostSeconds) * Double(Self.sampleRate)).rounded())
    }

    private func tick() {
        let limit = nowSamples() - Self.marginSamples
        if limit - readCursor > Int64(Self.sampleRate * 2) {
            readCursor = limit - Int64(Self.blockSize)
        }
        while readCursor + Int64(Self.blockSize) <= limit {
            mixOneBlock(at: readCursor)
            readCursor += Int64(Self.blockSize)
        }
    }

    /// Synchronous single-block mixer also usable by deterministic headless tests.
    func mixOneBlock(at samplePos: Int64) {
        let ctl = controlsLock.withLock { controls }

        if ctl.desktopEnabled {
            desktopBuffer.read(at: samplePos, frameCount: Self.blockSize, into: &dBuf)
        } else {
            for i in 0..<dBuf.count { dBuf[i] = 0 }
        }
        if ctl.micEnabled {
            micBuffer.read(at: samplePos, frameCount: Self.blockSize, into: &mBuf)
        } else {
            for i in 0..<mBuf.count { mBuf[i] = 0 }
        }

        // Desktop ramped gain
        let dTarget: Float = (ctl.desktopEnabled && !ctl.desktopMuted) ? ctl.desktopVolume : 0
        let dPeak = applyRampedGain(&dBuf, gain: &desktopGain, target: dTarget, rate: 0.002)

        // Mic noise gate
        var gateOpen = true
        if ctl.micNoiseGate && ctl.micEnabled {
            var sumSq: Double = 0
            for s in mBuf { sumSq += Double(s) * Double(s) }
            let db = 10.0 * log10(sumSq / Double(mBuf.count) + 1e-12)
            if db > Double(ctl.micGateDb) {
                gateHoldBlocks = 10 // ~213 ms hold
            } else if gateHoldBlocks > 0 {
                gateHoldBlocks -= 1
            }
            gateOpen = gateHoldBlocks > 0
        }
        let gateTarget: Float = gateOpen ? 1.0 : 0.0
        for i in 0..<Self.blockSize {
            gateGain += (gateTarget - gateGain) * (gateTarget > gateGain ? 0.02 : 0.0015)
            mBuf[i * 2] *= gateGain
            mBuf[i * 2 + 1] *= gateGain
        }

        // Mic ramped gain
        let mTarget: Float = (ctl.micEnabled && !ctl.micMuted) ? ctl.micVolume : 0
        let mPeak = applyRampedGain(&mBuf, gain: &micGain, target: mTarget, rate: 0.003)

        levelLock.withLock {
            _desktopLevel = max(dPeak, _desktopLevel * 0.85)
            _micLevel = max(mPeak, _micLevel * 0.85)
        }

        for i in 0..<mixBuf.count {
            mixBuf[i] = Self.softClip(dBuf[i] + mBuf[i])
            dBuf[i] = Self.softClip(dBuf[i])
            mBuf[i] = Self.softClip(mBuf[i])
        }

        let hostSec = originHostSeconds + Double(samplePos) / Double(Self.sampleRate)
        let hostTime = CMTime(seconds: hostSec, preferredTimescale: CMTimeScale(Self.sampleRate))

        onMixBlock?(AudioMixBlock(
            hostTime: hostTime,
            frameCount: Self.blockSize,
            mix: mixBuf,
            desktop: dBuf,
            mic: mBuf
        ))
    }

    private func applyRampedGain(_ buf: inout [Float], gain: inout Float, target: Float, rate: Float) -> Float {
        var peak: Float = 0
        for i in 0..<Self.blockSize {
            gain += (target - gain) * rate
            let l = buf[i * 2] * gain
            let r = buf[i * 2 + 1] * gain
            buf[i * 2] = l
            buf[i * 2 + 1] = r
            let a = max(abs(l), abs(r))
            if a > peak { peak = a }
        }
        return peak
    }

    /// Creates a stereo 48 kHz Float32 CMSampleBuffer ready for AVAssetWriterInput.
    static func makeSampleBuffer(from interleavedFloat32: [Float], pts: CMTime) -> CMSampleBuffer? {
        let frameCount = interleavedFloat32.count / 2
        guard frameCount > 0 else { return nil }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else { return nil }

        let byteCount = interleavedFloat32.count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else { return nil }

        let replaceStatus = interleavedFloat32.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard replaceStatus == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }

        return sampleBuffer
    }
}
