import Foundation
@preconcurrency import AVFoundation
import CoreMedia

/// Converts arbitrary PCM CMSampleBuffers (from ScreenCaptureKit or AVCaptureAudioDataOutput)
/// into 48 kHz interleaved stereo Float32 PCM frames.
final class PCMNormalizer {
    static let targetSampleRate: Double = 48_000
    static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: targetSampleRate,
        channels: 2,
        interleaved: true
    )!

    private var converter: AVAudioConverter?
    private var lastSourceASBD: AudioStreamBasicDescription?

    func convertToStereo48k(_ sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }

        var asbd = asbdPtr.pointee
        guard let srcFormat = AVAudioFormat(streamDescription: &asbd) else { return nil }

        // Copy audio buffer list out of CMSampleBuffer into AVAudioPCMBuffer.
        guard let srcPCM = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return nil
        }
        srcPCM.frameLength = AVAudioFrameCount(frameCount)

        var blockBuffer: CMBlockBuffer?
        var ablSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &ablSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard ablSize > 0 else { return nil }

        let rawABL = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: ablSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let srcBuffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let dstBuffers = UnsafeMutableAudioBufferListPointer(srcPCM.mutableAudioBufferList)
        let copyCount = min(srcBuffers.count, dstBuffers.count)
        for i in 0..<copyCount {
            guard let sData = srcBuffers[i].mData, let dData = dstBuffers[i].mData else { continue }
            let byteCount = min(Int(srcBuffers[i].mDataByteSize), Int(dstBuffers[i].mDataByteSize))
            if byteCount > 0 {
                memcpy(dData, sData, byteCount)
            }
        }

        // Fast path: already 48 kHz stereo Float32 interleaved.
        if asbd.mSampleRate == Self.targetSampleRate,
           asbd.mChannelsPerFrame == 2,
           srcFormat.commonFormat == .pcmFormatFloat32,
           srcFormat.isInterleaved,
           let ptr = srcPCM.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: ptr, count: frameCount * 2))
        }

        // Fast path: 48 kHz Float32 non-interleaved (ScreenCaptureKit's native format!).
        if asbd.mSampleRate == Self.targetSampleRate,
           srcFormat.commonFormat == .pcmFormatFloat32,
           !srcFormat.isInterleaved,
           let chData = srcPCM.floatChannelData {
            var out = [Float](repeating: 0, count: frameCount * 2)
            let left = chData[0]
            let right = asbd.mChannelsPerFrame >= 2 ? chData[1] : chData[0]
            for i in 0..<frameCount {
                out[i * 2] = left[i]
                out[i * 2 + 1] = right[i]
            }
            return out
        }

        // General path: resample / channel-convert via AVAudioConverter.
        if converter == nil || !asbdMatches(lastSourceASBD, asbd) {
            converter = AVAudioConverter(from: srcFormat, to: Self.targetFormat)
            lastSourceASBD = asbd
        }
        guard let converter else { return nil }

        let ratio = Self.targetSampleRate / max(1.0, asbd.mSampleRate)
        let outCap = AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 64
        guard let outPCM = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: outCap) else { return nil }

        var consumed = false
        var err: NSError?
        converter.convert(to: outPCM, error: &err) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return srcPCM
        }
        guard err == nil, outPCM.frameLength > 0,
              let interleaved = outPCM.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
            return nil
        }
        return Array(UnsafeBufferPointer(start: interleaved, count: Int(outPCM.frameLength) * 2))
    }

    private func asbdMatches(_ a: AudioStreamBasicDescription?, _ b: AudioStreamBasicDescription) -> Bool {
        guard let a else { return false }
        return a.mSampleRate == b.mSampleRate
            && a.mFormatID == b.mFormatID
            && a.mFormatFlags == b.mFormatFlags
            && a.mChannelsPerFrame == b.mChannelsPerFrame
            && a.mBitsPerChannel == b.mBitsPerChannel
    }
}

/// Resilient microphone capture using AVCaptureSession with v1.1.8 fallback,
/// first-packet capture confirmation, and mid-recording dropout notification.
final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum MicError: LocalizedError {
        case permissionDenied
        case noActiveMicrophone
        case noPacketsReceived(String)
        case sessionStartFailed(String)

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "Microphone access is blocked. Enable Framelock in System Settings → Privacy & Security → Microphone."
            case .noActiveMicrophone:
                return "No active microphone found. Connect a mic or turn off Microphone in Audio."
            case .noPacketsReceived(let name):
                return "Microphone \"\(name)\" produced no audio packets."
            case .sessionStartFailed(let msg):
                return msg
            }
        }
    }

    private let queue = DispatchQueue(label: "com.framelock.mic", qos: .userInteractive)
    private let normalizer = PCMNormalizer()
    private var session: AVCaptureSession?
    private var activeDevice: AVCaptureDevice?
    private var observers: [NSObjectProtocol] = []

    private let lock = NSLock()
    private var firstPacketContinuation: CheckedContinuation<Void, Error>?
    private var confirmed = false
    private var failed = false
    private var lastPacketTime: CFTimeInterval = 0

    private(set) var deviceID: String = ""
    private(set) var deviceName: String = ""

    var onSamples: (([Float], CMTime) -> Void)?
    var onFailed: ((String) -> Void)?

    var isCapturing: Bool {
        lock.withLock { confirmed && !failed }
    }

    var secondsSinceLastPacket: CFTimeInterval {
        lock.withLock {
            guard lastPacketTime > 0 else { return 0 }
            return CACurrentMediaTime() - lastPacketTime
        }
    }

    /// Attempts candidates in priority order (saved ID → saved name → default → any active mic),
    /// confirming each actually delivers audio packets before accepting it.
    func start(savedID: String?, savedName: String?) async throws -> (id: String, name: String) {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        if auth == .denied || auth == .restricted {
            throw MicError.permissionDenied
        }
        if auth == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted { throw MicError.permissionDenied }
        }

        let available = AudioDeviceCatalog.microphones()
        let candidates = AudioDeviceCatalog.resolveCandidates(savedID: savedID, savedName: savedName, available: available)
        guard !candidates.isEmpty else { throw MicError.noActiveMicrophone }

        var lastError: Error = MicError.noActiveMicrophone
        for candidate in candidates {
            do {
                try await startDevice(candidate)
                if let savedID, !savedID.isEmpty, savedID != candidate.id {
                    Log.info("Microphone fallback: saved device unavailable, switched to [\(candidate.name)]")
                }
                return (candidate.id, candidate.name)
            } catch {
                Log.warn("Mic candidate [\(candidate.name)] failed: \(error.localizedDescription)")
                stop()
                lastError = error
            }
        }
        throw lastError
    }

    private func startDevice(_ candidate: AudioInputDevice) async throws {
        stop()
        guard let device = AVCaptureDevice(uniqueID: candidate.id) else {
            throw MicError.sessionStartFailed("Device \(candidate.name) disappeared.")
        }

        let session = AVCaptureSession()
        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw MicError.sessionStartFailed("Cannot attach input \(candidate.name).")
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            throw MicError.sessionStartFailed("Cannot attach audio output for \(candidate.name).")
        }
        session.addOutput(output)
        session.commitConfiguration()

        self.session = session
        self.activeDevice = device
        self.deviceID = candidate.id
        self.deviceName = candidate.name

        lock.withLock {
            confirmed = false
            failed = false
            lastPacketTime = 0
        }

        installDisconnectObservers(for: device, session: session)

        // Start capture and wait up to 1.5s for first real audio packet.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.withLock { firstPacketContinuation = cont }
            session.startRunning()

            queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                let pending: CheckedContinuation<Void, Error>? = self.lock.withLock {
                    guard !self.confirmed, let c = self.firstPacketContinuation else { return nil }
                    self.firstPacketContinuation = nil
                    self.failed = true
                    return c
                }
                pending?.resume(throwing: MicError.noPacketsReceived(candidate.name))
            }
        }
    }

    private func installDisconnectObservers(for device: AVCaptureDevice, session: AVCaptureSession) {
        let nc = NotificationCenter.default
        let devName = device.localizedName
        let obs1 = nc.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: device,
            queue: nil
        ) { [weak self] _ in
            self?.handleFailure("Microphone \"\(devName)\" disconnected.")
        }
        let obs2 = nc.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil
        ) { [weak self] note in
            let err = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "Microphone capture error"
            self?.handleFailure(err)
        }
        observers = [obs1, obs2]
    }

    private func handleFailure(_ reason: String) {
        let (pending, shouldNotify): (CheckedContinuation<Void, Error>?, Bool) = lock.withLock {
            if failed { return (nil, false) }
            failed = true
            let c = firstPacketContinuation
            firstPacketContinuation = nil
            return (c, confirmed)
        }
        if let pending {
            pending.resume(throwing: MicError.sessionStartFailed(reason))
        } else if shouldNotify {
            Log.warn("Active mic failed: \(reason)")
            onFailed?(reason)
        }
    }

    func stop() {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()

        let pending: CheckedContinuation<Void, Error>? = lock.withLock {
            let c = firstPacketContinuation
            firstPacketContinuation = nil
            confirmed = false
            return c
        }
        pending?.resume(throwing: CancellationError())

        session?.stopRunning()
        session = nil
        activeDevice = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let pending: CheckedContinuation<Void, Error>? = lock.withLock {
            lastPacketTime = CACurrentMediaTime()
            if !confirmed {
                confirmed = true
                let c = firstPacketContinuation
                firstPacketContinuation = nil
                return c
            }
            return nil
        }
        pending?.resume(returning: ())

        guard let samples = normalizer.convertToStereo48k(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onSamples?(samples, pts)
    }
}
