import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo

struct ScreenCaptureConfig: Equatable {
    let sourceKind: SourceKind
    let display: DisplayDescriptor?
    let windowID: CGWindowID
    /// Display-local physical pixel crop rect when `sourceKind == .region`.
    let regionPhysicalRect: CGRect?
    let captureWidth: Int
    let captureHeight: Int
    let fps: Int
    let showCursor: Bool
    let captureSystemAudio: Bool
    let desktopAudioMode: DesktopAudioMode
    let hideFramelockWindows: Bool
}

/// Native macOS 14+ ScreenCaptureKit source delivering zero-copy IOSurface video frames
/// AND native macOS system audio (zero virtual audio drivers / zero BlackHole).
final class ScreenCaptureSource: NSObject, SCStreamOutput, SCStreamDelegate {
    private let videoQueue = DispatchQueue(label: "com.framelock.sck.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.framelock.sck.audio", qos: .userInteractive)
    private let audioNormalizer = PCMNormalizer()
    private var stream: SCStream?

    var onVideoFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onSystemAudio: (([Float], CMTime) -> Void)?
    var onStopped: ((String) -> Void)?

    /// Non-prompting check so headless runs never pop up a permission dialog.
    static var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    static func fetchShareableWindows() async throws -> [WindowDescriptor] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let selfPID = getpid()
        return content.windows.compactMap { win -> WindowDescriptor? in
            guard let app = win.owningApplication,
                  app.processID != selfPID,
                  win.frame.width >= 80, win.frame.height >= 80,
                  win.isOnScreen else { return nil }
            let title = win.title ?? ""
            if app.applicationName == "Window Server" || app.applicationName == "Dock" || app.applicationName == "Control Center" {
                return nil
            }
            return WindowDescriptor(
                id: win.windowID,
                ownerPID: app.processID,
                appName: app.applicationName,
                title: title,
                frame: win.frame
            )
        }
    }

    func start(config: ScreenCaptureConfig) async throws {
        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let selfPID = getpid()
        let selfApps = config.hideFramelockWindows
            ? content.applications.filter { $0.processID == selfPID }
            : []

        let filter: SCContentFilter
        let scConfig = SCStreamConfiguration()
        scConfig.pixelFormat = kCVPixelFormatType_32BGRA
        scConfig.colorSpaceName = CGColorSpace.sRGB
        scConfig.showsCursor = config.showCursor
        scConfig.queueDepth = 5
        scConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, config.fps)))
        scConfig.capturesAudio = config.captureSystemAudio
        scConfig.excludesCurrentProcessAudio = true
        scConfig.sampleRate = AudioMixer.sampleRate
        scConfig.channelCount = 2

        switch config.sourceKind {
        case .window:
            guard let scWindow = content.windows.first(where: { $0.windowID == config.windowID }) else {
                throw NSError(domain: "Framelock", code: 10, userInfo: [NSLocalizedDescriptionKey: "Selected window is no longer open."])
            }
            filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let scale = NSScreen.main?.backingScaleFactor ?? 2.0
            let natW = max(64, Int((scWindow.frame.width * scale).rounded()) & ~1)
            let natH = max(64, Int((scWindow.frame.height * scale).rounded()) & ~1)
            scConfig.width = config.captureWidth > 0 ? config.captureWidth : natW
            scConfig.height = config.captureHeight > 0 ? config.captureHeight : natH
            scConfig.scalesToFit = true

        case .region:
            guard let disp = config.display,
                  let scDisplay = content.displays.first(where: { $0.displayID == disp.id }) ?? content.displays.first,
                  let pxRect = config.regionPhysicalRect else {
                throw NSError(domain: "Framelock", code: 11, userInfo: [NSLocalizedDescriptionKey: "Could not resolve display for selected region."])
            }
            filter = SCContentFilter(display: scDisplay, excludingApplications: selfApps, exceptingWindows: [])
            scConfig.sourceRect = disp.pointsRect(fromPhysicalPixelRect: pxRect)
            // Exact physical pixel output dimensions — zero scaling distortion on 5120x1440 ultrawides!
            scConfig.width = max(64, Int(pxRect.width.rounded()) & ~1)
            scConfig.height = max(64, Int(pxRect.height.rounded()) & ~1)
            scConfig.scalesToFit = false

        case .display, .webcam:
            let targetID = config.display?.id ?? CGMainDisplayID()
            guard let scDisplay = content.displays.first(where: { $0.displayID == targetID }) ?? content.displays.first else {
                throw NSError(domain: "Framelock", code: 12, userInfo: [NSLocalizedDescriptionKey: "No display available to capture."])
            }
            filter = SCContentFilter(display: scDisplay, excludingApplications: selfApps, exceptingWindows: [])
            // Capture display at native physical pixels so Fit/Fill/Stretch & 1:1 passthrough stay exact.
            let nativeW = config.display?.pixelWidth ?? config.captureWidth
            let nativeH = config.display?.pixelHeight ?? config.captureHeight
            scConfig.width = max(64, nativeW & ~1)
            scConfig.height = max(64, nativeH & ~1)
            scConfig.scalesToFit = false
        }

        let stream = SCStream(filter: filter, configuration: scConfig, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if config.captureSystemAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }
        try await stream.startCapture()
        self.stream = stream
        Log.info("ScreenCaptureKit started: \(config.sourceKind.rawValue) \(scConfig.width)×\(scConfig.height) @ \(config.fps)fps audio=\(config.captureSystemAudio)")
    }

    func stop() async {
        guard let existing = stream else { return }
        stream = nil
        try? await existing.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        switch type {
        case .screen:
            // Filter idle/blank status frames so only real video frames enter the pipeline.
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let rawStatus = attachments.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: rawStatus),
               status != .complete && status != .started {
                return
            }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            onVideoFrame?(pixelBuffer, pts)

        case .audio:
            guard let samples = audioNormalizer.convertToStereo48k(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            onSystemAudio?(samples, pts)

        case .microphone:
            break
        @unknown default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.warn("ScreenCaptureKit stopped with error: \(error.localizedDescription)")
        onStopped?(error.localizedDescription)
    }
}
