import Foundation
@preconcurrency import AVFoundation
import CoreVideo
import CoreMedia

struct CameraDevice: Identifiable, Hashable {
    let id: String
    let name: String
}

/// Native macOS AVFoundation webcam capture supporting both standalone webcam recording
/// and picture-in-picture webcam overlays.
final class WebcamCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.framelock.webcam", qos: .userInteractive)
    private var session: AVCaptureSession?
    private var disconnectObserver: NSObjectProtocol?
    private let lock = NSLock()
    private var _latestFrame: CVPixelBuffer?

    private(set) var deviceName: String = ""
    private(set) var actualWidth: Int = 0
    private(set) var actualHeight: Int = 0
    private(set) var actualFps: Double = 0

    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onDisconnected: ((String) -> Void)?

    var latestFrame: CVPixelBuffer? {
        lock.withLock { _latestFrame }
    }

    static func cameras() -> [CameraDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.map { CameraDevice(id: $0.uniqueID, name: $0.localizedName) }
    }

    func start(deviceID: String?, width: Int, height: Int, fps: Int) async throws -> String {
        stop()

        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        if auth == .denied || auth == .restricted {
            throw NSError(domain: "Framelock", code: 20, userInfo: [
                NSLocalizedDescriptionKey: "Camera access is blocked. Enable Framelock in System Settings → Privacy & Security → Camera."
            ])
        }
        if auth == .notDetermined {
            let ok = await AVCaptureDevice.requestAccess(for: .video)
            if !ok {
                throw NSError(domain: "Framelock", code: 20, userInfo: [
                    NSLocalizedDescriptionKey: "Camera access was denied."
                ])
            }
        }

        let cams = Self.cameras()
        guard let pickedID = (deviceID.flatMap { id in cams.first(where: { $0.id == id })?.id }) ?? cams.first?.id,
              let device = AVCaptureDevice(uniqueID: pickedID) else {
            throw NSError(domain: "Framelock", code: 21, userInfo: [NSLocalizedDescriptionKey: "No camera found."])
        }

        let session = AVCaptureSession()
        session.beginConfiguration()

        // Pick closest matching format to requested resolution & fps
        try? device.lockForConfiguration()
        if let best = selectBestFormat(for: device, width: width, height: height, fps: fps) {
            device.activeFormat = best.format
            device.activeVideoMinFrameDuration = best.frameDuration
            device.activeVideoMaxFrameDuration = best.frameDuration
            let dims = CMVideoFormatDescriptionGetDimensions(best.format.formatDescription)
            actualWidth = Int(dims.width)
            actualHeight = Int(dims.height)
            actualFps = 1.0 / CMTimeGetSeconds(best.frameDuration)
        }
        device.unlockForConfiguration()

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw NSError(domain: "Framelock", code: 22, userInfo: [NSLocalizedDescriptionKey: "Cannot attach camera input."])
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            throw NSError(domain: "Framelock", code: 23, userInfo: [NSLocalizedDescriptionKey: "Cannot attach camera output."])
        }
        session.addOutput(output)
        session.commitConfiguration()

        self.session = session
        let camName = device.localizedName
        self.deviceName = camName
        disconnectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: device,
            queue: nil
        ) { [weak self] _ in
            self?.onDisconnected?("Webcam \"\(camName)\" disconnected.")
        }

        session.startRunning()
        let status = "\(deviceName) · \(actualWidth)×\(actualHeight) · \(Int(actualFps.rounded())) fps"
        Log.info("Webcam started: \(status)")
        return status
    }

    func stop() {
        if let obs = disconnectObserver {
            NotificationCenter.default.removeObserver(obs)
            disconnectObserver = nil
        }
        session?.stopRunning()
        session = nil
        lock.withLock { _latestFrame = nil }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.withLock { _latestFrame = pb }
        onFrame?(pb, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    private func selectBestFormat(for device: AVCaptureDevice, width: Int, height: Int, fps: Int) -> (format: AVCaptureDevice.Format, frameDuration: CMTime)? {
        var best: (format: AVCaptureDevice.Format, frameDuration: CMTime, score: Double)?
        let targetFps = Double(fps)
        for fmt in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let w = Int(dims.width)
            let h = Int(dims.height)
            for range in fmt.videoSupportedFrameRateRanges {
                let clampedFps = min(max(targetFps, range.minFrameRate), range.maxFrameRate)
                let sizePenalty = abs(Double(w - width)) / Double(max(1, width)) + abs(Double(h - height)) / Double(max(1, height))
                let fpsPenalty = abs(clampedFps - targetFps) / max(1.0, targetFps)
                let score = sizePenalty * 2.0 + fpsPenalty * 3.0
                let dur = CMTime(value: 1, timescale: CMTimeScale(max(1, Int(clampedFps.rounded()))))
                if best == nil || score < best!.score {
                    best = (fmt, dur, score)
                }
            }
        }
        return best.map { ($0.format, $0.frameDuration) }
    }
}
