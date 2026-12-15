import Foundation
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Combine

enum RecorderState: Equatable {
    case idle
    case starting
    case recording
    case paused
    case finalizing
}

struct FramelockNotification: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let fileURL: URL?
    let isError: Bool
    let requiresAcknowledgement: Bool

    init(title: String, message: String, fileURL: URL? = nil, isError: Bool = false, requiresAcknowledgement: Bool = false) {
        self.title = title
        self.message = message
        self.fileURL = fileURL
        self.isError = isError
        self.requiresAcknowledgement = requiresAcknowledgement
    }
}

/// Central recording state machine & pipeline coordinator (mirrors Windows RecorderController).
@MainActor
final class RecorderController: ObservableObject {
    let store: SettingsStore
    private let screenSource = ScreenCaptureSource()
    private let webcamCapture = WebcamCapture()
    private let micCapture = MicrophoneCapture()
    private let audioMixer = AudioMixer()
    private let compositor = FrameCompositor()

    private let pipelineLock = NSLock()
    private var activeWriter: RecordingWriter?
    private var latestCompositedBuffer: CVPixelBuffer?
    private var lastPreviewRenderTime: CFTimeInterval = 0
    private var frameCounterWindowStart: CFTimeInterval = CACurrentMediaTime()
    private var frameCounterWindowCount: Int = 0
    private var currentFps: Double = 0
    private var settingsSnapshot: AppSettingsData

    // Published state
    @Published private(set) var state: RecorderState = .idle
    @Published private(set) var elapsedSeconds: Double = 0
    @Published private(set) var fileSizeBytes: Int64 = 0
    @Published private(set) var statusText: String = "Ready"
    @Published private(set) var outputInfo: String = ""
    @Published private(set) var statsText: String = ""
    @Published private(set) var previewImage: CGImage?
    @Published private(set) var desktopLevel: Float = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var micStatus: String = "Off"
    @Published private(set) var micWarning: String? = nil
    @Published private(set) var micAlert: Bool = false
    @Published private(set) var webcamStatus: String = "Webcam is off"
    @Published private(set) var markerCount: Int = 0
    @Published private(set) var hasScreenPermission: Bool = ScreenCaptureSource.hasScreenRecordingPermission

    @Published var displays: [DisplayDescriptor] = []
    @Published var windows: [WindowDescriptor] = []
    @Published var microphones: [AudioInputDevice] = []
    @Published var cameras: [CameraDevice] = []

    var onNotification: ((FramelockNotification) -> Void)?
    var onRecordingSaved: ((URL) -> Void)?
    var onCountdownRequested: ((CGRect?, Int) -> Void)?
    var onStateChanged: ((RecorderState) -> Void)?

    private var uiTimer: Timer?
    private var settingsCancellable: AnyCancellable?
    private var lastMicFailoverAttempt: Date = .distantPast
    private var activeCaptureConfig: ScreenCaptureConfig?

    var settings: AppSettingsData {
        get { store.data }
        set { store.data = newValue }
    }

    var isRecording: Bool { state == .recording || state == .paused }
    var isPaused: Bool { state == .paused }
    var isIdle: Bool { state == .idle }
    var isBusy: Bool { state == .starting || state == .finalizing }
    var canEditPipelineSettings: Bool { state == .idle }

    init(store: SettingsStore) {
        self.store = store
        self.settingsSnapshot = store.data
        wireCallbacks()
        refreshDevices()
        updateOutputInfo()

        settingsCancellable = store.$data
            .dropFirst()
            .sink { [weak self] newData in
                self?.handleSettingsChanged(newData)
            }

        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onUITick()
            }
        }
    }

    func startLivePipeline() {
        refreshDevices()
        audioMixer.updateControls(makeAudioControls(settings))
        audioMixer.start()
        // Launch capture subsystems concurrently so one permission prompt or slow device never stalls preview.
        Task { await syncScreenCapture() }
        Task { await syncMicrophone() }
        Task { await syncWebcam() }
    }

    func shutdown() {
        uiTimer?.invalidate()
        uiTimer = nil
        Task {
            if isRecording {
                await stopRecording()
            }
            await screenSource.stop()
            webcamCapture.stop()
            micCapture.stop()
            audioMixer.stop()
        }
        store.saveNow()
    }

    // MARK: - Device Enumeration

    func refreshDevices() {
        displays = DisplayDescriptor.enumerateAll()
        if settings.displayID == 0, let main = displays.first {
            settings.displayID = main.id
        }
        if settings.regionDisplayID == 0, let main = displays.first {
            settings.regionDisplayID = main.id
        }
        microphones = AudioDeviceCatalog.microphones()
        cameras = WebcamCapture.cameras()
        hasScreenPermission = ScreenCaptureSource.hasScreenRecordingPermission

        if hasScreenPermission {
            Task {
                if let wins = try? await ScreenCaptureSource.fetchShareableWindows() {
                    self.windows = wins
                }
            }
        }
    }

    func requestScreenPermission() {
        ScreenCaptureSource.requestScreenRecordingPermission()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshDevices()
            Task { await self?.syncScreenCapture() }
        }
    }

    // MARK: - Resolution & Target Geometry

    func resolvedOutputSize() -> (width: Int, height: Int) {
        let s = settings
        if s.useSourceResolution {
            switch s.sourceKind {
            case .region:
                return (max(64, s.regionWidth & ~1), max(64, s.regionHeight & ~1))
            case .display:
                if let d = DisplayDescriptor.find(s.displayID, in: displays) {
                    return (max(64, d.pixelWidth & ~1), max(64, d.pixelHeight & ~1))
                }
            case .window:
                if let w = windows.first(where: { $0.id == s.windowID }) {
                    let scale = NSScreen.main?.backingScaleFactor ?? 2.0
                    return (max(64, Int((w.frame.width * scale).rounded()) & ~1),
                            max(64, Int((w.frame.height * scale).rounded()) & ~1))
                }
            case .webcam:
                let w = webcamCapture.actualWidth > 0 ? webcamCapture.actualWidth : s.webcamWidth
                let h = webcamCapture.actualHeight > 0 ? webcamCapture.actualHeight : s.webcamHeight
                return (max(64, w & ~1), max(64, h & ~1))
            }
        }
        return (max(64, min(8192, s.outputWidth & ~1)), max(64, min(8192, s.outputHeight & ~1)))
    }

    func currentSourceName() -> String {
        switch settings.sourceKind {
        case .display:
            return DisplayDescriptor.find(settings.displayID, in: displays)?.name ?? "Display"
        case .window:
            return settings.windowAppName.isEmpty ? "Window" : settings.windowAppName
        case .region:
            return "Region"
        case .webcam:
            return webcamCapture.deviceName.isEmpty ? "Webcam" : webcamCapture.deviceName
        }
    }

    /// Global CG (top-left origin) rect of the currently targeted capture area (for border/countdown).
    func captureScreenRectInPoints() -> CGRect? {
        switch settings.sourceKind {
        case .region:
            guard let d = DisplayDescriptor.find(settings.regionDisplayID, in: displays) else { return nil }
            let localPt = d.pointsRect(fromPhysicalPixelRect: CGRect(
                x: settings.regionX, y: settings.regionY,
                width: settings.regionWidth, height: settings.regionHeight
            ))
            return CGRect(
                x: d.cgBounds.origin.x + localPt.origin.x,
                y: d.cgBounds.origin.y + localPt.origin.y,
                width: localPt.width,
                height: localPt.height
            )
        case .window:
            return WindowDescriptor.visibleWindows().first(where: { $0.id == settings.windowID })?.frame
        case .display:
            return DisplayDescriptor.find(settings.displayID, in: displays)?.cgBounds
        case .webcam:
            return NSScreen.main.map { _ in CGDisplayBounds(CGMainDisplayID()) }
        }
    }

    /// Applies an exact-pixel or freeform region chosen in the full-screen region picker.
    func applyPickedRegion(displayID: CGDirectDisplayID, physicalRect: CGRect, exactSize: Bool) {
        var s = settings
        s.sourceKind = .region
        s.regionDisplayID = displayID
        s.regionX = Int(physicalRect.origin.x.rounded())
        s.regionY = Int(physicalRect.origin.y.rounded())
        s.regionWidth = max(64, Int(physicalRect.width.rounded()) & ~1)
        s.regionHeight = max(64, Int(physicalRect.height.rounded()) & ~1)
        if exactSize {
            // Exact-pixel lock: output video matches box 1:1 with zero scaling distortion!
            s.useSourceResolution = false
            s.outputWidth = s.regionWidth
            s.outputHeight = s.regionHeight
        }
        settings = s
    }

    // MARK: - Recording State Machine (Silent Controls + True Pause/Resume)

    func toggleRecording() {
        switch state {
        case .idle:
            Task { await startRecording() }
        case .recording, .paused, .starting:
            Task { await stopRecording() }
        case .finalizing:
            break
        }
    }

    func startRecording() async {
        guard state == .idle else { return }
        setState(.starting)
        statusText = "Preparing…"

        do {
            // Ensure screen recording permission if capturing screen/window/region
            if settings.sourceKind != .webcam {
                hasScreenPermission = ScreenCaptureSource.hasScreenRecordingPermission
                if !hasScreenPermission {
                    throw NSError(domain: "Framelock", code: 50, userInfo: [
                        NSLocalizedDescriptionKey: "Screen Recording permission is required. Open System Settings → Privacy & Security → Screen & System Audio Recording, enable Framelock, then restart Framelock."
                    ])
                }
            }

            // v1.1.8 loud no-mic guard: never silently record without the user's voice when Mic is On!
            if settings.micEnabled {
                await syncMicrophone(forceRetry: !micCapture.isCapturing)
                guard micCapture.isCapturing else {
                    throw NSError(domain: "Framelock", code: 51, userInfo: [
                        NSLocalizedDescriptionKey: micWarning ?? "No active microphone found. Connect a mic or turn off Microphone in Audio."
                    ])
                }
            }

            // Ensure capture pipelines are running
            await syncWebcam()
            await syncScreenCapture(forceRestart: activeCaptureConfig == nil)
            guard state == .starting else { return } // cancelled during prep

            let (outW, outH) = resolvedOutputSize()
            let finalURL = Formatters.buildOutputURL(
                folder: settings.outputFolder,
                template: settings.fileNameTemplate,
                sourceName: currentSourceName(),
                width: outW,
                height: outH,
                fps: settings.fps,
                ext: settings.container.fileExtension
            )

            // Silent 3-2-1 countdown (never steals focus, excluded from capture)
            if settings.countdownSeconds > 0 {
                onCountdownRequested?(captureScreenRectInPoints(), settings.countdownSeconds)
                try await Task.sleep(nanoseconds: UInt64(settings.countdownSeconds) * 1_000_000_000)
                guard state == .starting else { return }
            }

            // Double-check mic didn't disconnect during countdown
            if settings.micEnabled && !micCapture.isCapturing {
                throw NSError(domain: "Framelock", code: 52, userInfo: [
                    NSLocalizedDescriptionKey: micWarning ?? "Microphone disconnected before recording started."
                ])
            }

            let writerConfig = RecordingWriterConfig(
                finalURL: finalURL,
                container: settings.container,
                crashSafe: settings.crashSafe,
                width: outW,
                height: outH,
                fps: settings.fps,
                codec: settings.videoCodec,
                rateControl: settings.rateControl,
                quality: settings.quality,
                bitrateMbps: settings.bitrateMbps,
                keyframeSeconds: settings.keyframeSeconds,
                audioEnabled: settings.desktopAudioEnabled || settings.micEnabled,
                separateAudioTracks: settings.separateAudioTracks,
                audioBitrateKbps: settings.audioBitrateKbps,
                saveMarkers: settings.saveMarkers
            )

            let writer = try RecordingWriter(config: writerConfig)
            // Seed frame 0 immediately if preview is already live so starting on a static slide never drops narration!
            let seedFrame = pipelineLock.withLock { latestCompositedBuffer }
            if let seedFrame {
                writer.appendVideo(pixelBuffer: seedFrame, hostTime: CMClockGetTime(CMClockGetHostTimeClock()))
            }
            pipelineLock.withLock { activeWriter = writer }
            markerCount = 0
            elapsedSeconds = 0
            fileSizeBytes = 0
            setState(.recording)
            statusText = "Recording"
            Log.info("Recording started → \(finalURL.lastPathComponent) (\(outW)×\(outH) @ \(settings.fps)fps)")
        } catch {
            Log.error("Could not start recording", error)
            setState(.idle)
            statusText = "Recording failed"
            onNotification?(FramelockNotification(
                title: "Recording did not start",
                message: error.localizedDescription,
                isError: true,
                requiresAcknowledgement: true
            ))
        }
    }

    func togglePause() {
        let writer = pipelineLock.withLock { activeWriter }
        guard let writer else { return }
        if state == .recording {
            writer.pause()
            setState(.paused)
            statusText = "Paused"
        } else if state == .paused {
            writer.resume()
            setState(.recording)
            statusText = "Recording"
        }
    }

    func stopRecording() async {
        if state == .starting {
            setState(.idle)
            statusText = "Ready"
            return
        }
        guard isRecording else { return }
        let writer = pipelineLock.withLock { () -> RecordingWriter? in
            let w = activeWriter
            activeWriter = nil
            return w
        }
        guard let writer else {
            setState(.idle)
            return
        }

        setState(.finalizing)
        statusText = settings.crashSafe ? "Finalizing clean MP4…" : "Finishing…"

        do {
            let result = try await writer.finish()
            setState(.idle)
            elapsedSeconds = 0
            fileSizeBytes = 0
            statusText = "Saved \(result.finalURL.lastPathComponent)"
            onRecordingSaved?(result.finalURL)
            let msg = "\(result.finalURL.lastPathComponent) · \(Formatters.duration(result.durationSeconds)) · \(Formatters.bytes(result.fileSizeBytes))"
            onNotification?(FramelockNotification(
                title: "Recording saved",
                message: msg,
                fileURL: result.finalURL
            ))
        } catch {
            Log.error("Finalizing recording failed", error)
            setState(.idle)
            elapsedSeconds = 0
            fileSizeBytes = 0
            statusText = "Recording failed"
            onNotification?(FramelockNotification(
                title: "Recording failed",
                message: error.localizedDescription,
                isError: true
            ))
        }
    }

    func addMarker() {
        let writer = pipelineLock.withLock { activeWriter }
        guard isRecording, let writer else { return }
        markerCount += 1
        let label = "Marker \(markerCount)"
        let marker = writer.addMarker(label: label)
        onNotification?(FramelockNotification(
            title: "Marker added",
            message: "\(label) at \(Formatters.duration(marker.timeSeconds))"
        ))
    }

    func toggleMicMute() {
        settings.micMuted.toggle()
        onNotification?(FramelockNotification(
            title: settings.micMuted ? "Microphone muted" : "Microphone live",
            message: ""
        ))
    }

    func takeScreenshot() {
        guard let pb = pipelineLock.withLock({ latestCompositedBuffer }) else {
            onNotification?(FramelockNotification(title: "Screenshot failed", message: "Capture isn't running yet.", isError: true))
            return
        }
        let (w, h) = resolvedOutputSize()
        let folder = URL(fileURLWithPath: settings.outputFolder).appendingPathComponent("Screenshots").path
        let url = Formatters.buildOutputURL(
            folder: folder,
            template: "Screenshot {source} {date} {time}",
            sourceName: currentSourceName(),
            width: w,
            height: h,
            fps: settings.fps,
            ext: "png"
        )
        do {
            try compositor.savePNG(pixelBuffer: pb, to: url)
            onNotification?(FramelockNotification(title: "Screenshot saved", message: url.lastPathComponent, fileURL: url))
        } catch {
            onNotification?(FramelockNotification(title: "Screenshot failed", message: error.localizedDescription, isError: true))
        }
    }

    static func copyVideoToClipboard(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([url as NSURL])
    }

    static func copyPathToClipboard(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(url.path, forType: .string)
    }

    // MARK: - Pipeline Synchronization

    private func handleSettingsChanged(_ newData: AppSettingsData) {
        let old = settingsSnapshot
        pipelineLock.withLock { settingsSnapshot = newData }
        audioMixer.updateControls(makeAudioControls(newData))
        updateOutputInfo()

        let micChanged = old.micEnabled != newData.micEnabled || old.micDeviceID != newData.micDeviceID
        let oldNeedsWebcam = old.sourceKind == .webcam || old.overlays.contains(where: { $0.kind == .webcam && $0.visible })
        let newNeedsWebcam = newData.sourceKind == .webcam || newData.overlays.contains(where: { $0.kind == .webcam && $0.visible })
        let camChanged = old.webcamDeviceID != newData.webcamDeviceID
            || old.webcamWidth != newData.webcamWidth
            || old.webcamHeight != newData.webcamHeight
            || old.webcamFps != newData.webcamFps
            || oldNeedsWebcam != newNeedsWebcam
            || (newData.sourceKind == .webcam && old.fps != newData.fps)
        let captureChanged = old.sourceKind != newData.sourceKind
            || old.displayID != newData.displayID
            || old.windowID != newData.windowID
            || old.regionDisplayID != newData.regionDisplayID
            || old.regionX != newData.regionX
            || old.regionY != newData.regionY
            || old.regionWidth != newData.regionWidth
            || old.regionHeight != newData.regionHeight
            || old.captureCursor != newData.captureCursor
            || old.desktopAudioEnabled != newData.desktopAudioEnabled
            || old.hideAppFromCapture != newData.hideAppFromCapture
            || old.fps != newData.fps
            || old.outputWidth != newData.outputWidth
            || old.outputHeight != newData.outputHeight
            || old.useSourceResolution != newData.useSourceResolution

        if micChanged {
            Task { await syncMicrophone(forceRetry: true) }
        }
        if camChanged {
            Task { await syncWebcam() }
        }
        if captureChanged && state == .idle {
            Task { await syncScreenCapture() }
        }
    }

    func syncMicrophone(forceRetry: Bool = false) async {
        guard settings.micEnabled else {
            micCapture.stop()
            micStatus = "Off"
            micWarning = nil
            micAlert = false
            return
        }
        if !forceRetry && micCapture.isCapturing { return }

        do {
            let resolved = try await micCapture.start(savedID: settings.micDeviceID, savedName: settings.micDeviceName)
            micStatus = resolved.name
            micWarning = nil
            micAlert = false
            // Self-heal stale ID / persist active mic name (v1.1.8)
            if settings.micDeviceID != resolved.id || settings.micDeviceName != resolved.name {
                let prevName = settings.micDeviceName
                settings.micDeviceID = resolved.id
                settings.micDeviceName = resolved.name
                if let prevName, !prevName.isEmpty, prevName != resolved.name {
                    onNotification?(FramelockNotification(
                        title: "Microphone switched",
                        message: "\"\(prevName)\" was unavailable — switched to \(resolved.name)."
                    ))
                }
            }
            microphones = AudioDeviceCatalog.microphones()
        } catch {
            let msg = error.localizedDescription
            let changed = micWarning != msg
            micStatus = "Mic unavailable"
            micWarning = msg
            micAlert = true
            if changed { Log.warn("Mic unavailable: \(msg)") }
        }
    }

    func syncWebcam() async {
        let needsWebcam = settings.sourceKind == .webcam
            || settings.overlays.contains(where: { $0.kind == .webcam && $0.visible })
        guard needsWebcam else {
            webcamCapture.stop()
            webcamStatus = "Webcam is off"
            return
        }
        let targetFps = settings.sourceKind == .webcam ? settings.fps : settings.webcamFps
        do {
            webcamStatus = "Starting webcam…"
            webcamStatus = try await webcamCapture.start(
                deviceID: settings.webcamDeviceID,
                width: settings.webcamWidth,
                height: settings.webcamHeight,
                fps: targetFps
            )
            updateOutputInfo()
        } catch {
            webcamStatus = "Webcam unavailable: \(error.localizedDescription)"
            Log.warn(webcamStatus)
        }
    }

    func syncScreenCapture(forceRestart: Bool = false) async {
        guard settings.sourceKind != .webcam else {
            await screenSource.stop()
            activeCaptureConfig = nil
            return
        }
        hasScreenPermission = ScreenCaptureSource.hasScreenRecordingPermission
        guard hasScreenPermission else {
            statusText = "Grant Screen Recording permission"
            return
        }

        let (outW, outH) = resolvedOutputSize()
        let disp: DisplayDescriptor?
        let regionRect: CGRect?
        switch settings.sourceKind {
        case .region:
            disp = DisplayDescriptor.find(settings.regionDisplayID, in: displays)
            regionRect = CGRect(x: settings.regionX, y: settings.regionY, width: settings.regionWidth, height: settings.regionHeight)
        case .display:
            disp = DisplayDescriptor.find(settings.displayID, in: displays)
            regionRect = nil
        case .window, .webcam:
            disp = DisplayDescriptor.find(settings.displayID, in: displays)
            regionRect = nil
        }

        let cfg = ScreenCaptureConfig(
            sourceKind: settings.sourceKind,
            display: disp,
            windowID: settings.windowID,
            regionPhysicalRect: regionRect,
            captureWidth: outW,
            captureHeight: outH,
            fps: settings.fps,
            showCursor: settings.captureCursor,
            captureSystemAudio: settings.desktopAudioEnabled,
            hideFramelockWindows: settings.hideAppFromCapture
        )

        if !forceRestart && cfg == activeCaptureConfig { return }

        do {
            try await screenSource.start(config: cfg)
            activeCaptureConfig = cfg
            if state == .idle {
                statusText = "Ready · \(currentSourceName())"
            }
        } catch {
            activeCaptureConfig = nil
            statusText = error.localizedDescription
            Log.warn("Screen capture start failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Internal Pipeline Callbacks

    private func wireCallbacks() {
        screenSource.onVideoFrame = { [weak self] pb, pts in
            self?.handleIncomingVideoFrame(pb, pts: pts, fromWebcam: false)
        }
        screenSource.onSystemAudio = { [weak self] samples, pts in
            self?.audioMixer.pushDesktop(samples: samples, hostTime: pts)
        }
        screenSource.onStopped = { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeCaptureConfig = nil
                self.statusText = "Capture stopped: \(reason)"
                if self.isRecording {
                    self.onNotification?(FramelockNotification(title: "Capture interrupted", message: reason, isError: true))
                    await self.stopRecording()
                }
            }
        }

        webcamCapture.onFrame = { [weak self] pb, pts in
            guard let self else { return }
            let isWebcamOnly = self.pipelineLock.withLock { self.settingsSnapshot.sourceKind == .webcam }
            if isWebcamOnly {
                self.handleIncomingVideoFrame(pb, pts: pts, fromWebcam: true)
            }
        }
        webcamCapture.onDisconnected = { [weak self] msg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.webcamStatus = msg
                self.onNotification?(FramelockNotification(title: "Webcam disconnected", message: msg, isError: true))
            }
        }

        micCapture.onSamples = { [weak self] samples, pts in
            self?.audioMixer.pushMic(samples: samples, hostTime: pts)
        }
        micCapture.onFailed = { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.micAlert = true
                self.micWarning = reason
                self.micStatus = "Mic unavailable"
                self.onNotification?(FramelockNotification(
                    title: "Microphone lost",
                    message: reason + " Attempting automatic failover…",
                    isError: true
                ))
                await self.syncMicrophone(forceRetry: true)
            }
        }

        audioMixer.onMixBlock = { [weak self] block in
            guard let self else { return }
            let writer = self.pipelineLock.withLock { self.activeWriter }
            writer?.appendAudio(block: block)
        }
    }

    private func handleIncomingVideoFrame(_ sourceBuffer: CVPixelBuffer, pts: CMTime, fromWebcam: Bool) {
        let (snap, writer) = pipelineLock.withLock { (settingsSnapshot, activeWriter) }
        let outW: Int
        let outH: Int
        if snap.useSourceResolution {
            outW = max(64, CVPixelBufferGetWidth(sourceBuffer) & ~1)
            outH = max(64, CVPixelBufferGetHeight(sourceBuffer) & ~1)
        } else {
            outW = max(64, snap.outputWidth & ~1)
            outH = max(64, snap.outputHeight & ~1)
        }

        let composed = compositor.compose(
            source: sourceBuffer,
            outputWidth: outW,
            outputHeight: outH,
            scaleMode: snap.scaleMode,
            backgroundHex: snap.backgroundColorHex,
            mirrorSource: fromWebcam && snap.webcamMirror,
            webcamFrame: fromWebcam ? nil : webcamCapture.latestFrame,
            mirrorWebcam: snap.webcamMirror,
            overlays: snap.overlays,
            pool: writer?.pixelBufferPool
        ) ?? sourceBuffer

        pipelineLock.withLock { latestCompositedBuffer = composed }
        writer?.appendVideo(pixelBuffer: composed, hostTime: pts)

        // Update rolling FPS counter + ~30fps UI preview
        let now = CACurrentMediaTime()
        frameCounterWindowCount += 1
        if now - frameCounterWindowStart >= 1.0 {
            currentFps = Double(frameCounterWindowCount) / (now - frameCounterWindowStart)
            frameCounterWindowStart = now
            frameCounterWindowCount = 0
        }

        let shouldRenderPreview = (writer == nil || snap.previewWhileRecording) && (now - lastPreviewRenderTime >= 1.0 / 30.0)
        if shouldRenderPreview {
            lastPreviewRenderTime = now
            if let cg = compositor.makePreviewCGImage(from: composed) {
                DispatchQueue.main.async { [weak self] in
                    self?.previewImage = cg
                }
            }
        }
    }

    private func onUITick() {
        desktopLevel = audioMixer.desktopLevel
        micLevel = audioMixer.micLevel

        // Detect silent mic stall / retry failover periodically
        if settings.micEnabled {
            if !micCapture.isCapturing {
                micAlert = true
                if Date().timeIntervalSince(lastMicFailoverAttempt) >= 3.0 {
                    lastMicFailoverAttempt = Date()
                    Task { await syncMicrophone(forceRetry: true) }
                }
            } else {
                micAlert = false
            }
        } else {
            micAlert = false
        }

        if let writer = pipelineLock.withLock({ activeWriter }), isRecording {
            elapsedSeconds = writer.currentRecordedSeconds()
            fileSizeBytes = writer.currentFileSizeBytes()
            statsText = String(format: "%.1f fps · %@", currentFps, Formatters.bytes(fileSizeBytes))
        } else if currentFps > 0.5 {
            statsText = String(format: "%.1f fps", currentFps)
        } else {
            statsText = ""
        }
    }

    private func updateOutputInfo() {
        let (w, h) = resolvedOutputSize()
        outputInfo = "\(w)×\(h) · \(settings.fps) fps · \(settings.videoCodec.shortLabel)"
    }

    private func setState(_ next: RecorderState) {
        state = next
        onStateChanged?(next)
    }

    private func makeAudioControls(_ s: AppSettingsData) -> AudioMixControls {
        AudioMixControls(
            desktopEnabled: s.desktopAudioEnabled,
            desktopMuted: s.desktopMuted,
            desktopVolume: Float(s.desktopVolume),
            micEnabled: s.micEnabled,
            micMuted: s.micMuted,
            micVolume: Float(s.micVolume),
            micNoiseGate: s.micNoiseGate,
            micGateDb: Float(s.micGateDb),
            micSyncOffsetMs: s.micSyncOffsetMs
        )
    }
}
