import SwiftUI
import AppKit

/// Converts a top-left CoreGraphics screen rect into AppKit bottom-left screen coordinates.
func cgRectToAppKit(_ cgRect: CGRect) -> CGRect {
    let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
    return CGRect(
        x: cgRect.origin.x,
        y: mainHeight - cgRect.origin.y - cgRect.height,
        width: cgRect.width,
        height: cgRect.height
    )
}

/// Floating draggable HUD pill shown while recording/paused.
/// Uses `.nonactivatingPanel` + `sharingType = .none` so it NEVER steals focus and NEVER appears in recordings.
@MainActor
final class HUDPanelController {
    private var panel: NSPanel?
    private var lastOrigin: NSPoint?

    func show(recorder: RecorderController) {
        if let panel {
            panel.orderFront(nil)
            return
        }
        let view = HUDPillView(recorder: recorder) { [weak self] delta in
            guard let panel = self?.panel else { return }
            let next = NSPoint(x: panel.frame.origin.x + delta.width, y: panel.frame.origin.y - delta.height)
            panel.setFrameOrigin(next)
            self?.lastOrigin = next
        }
        let hosting = NSHostingController(rootView: view)
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 48),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isReleasedWhenClosed = false
        p.contentViewController = hosting
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.sharingType = .none // Invisible in ScreenCaptureKit recordings!
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false

        let fitSize = hosting.view.fittingSize
        p.setContentSize(fitSize)

        if let saved = lastOrigin, NSScreen.screens.contains(where: { $0.visibleFrame.contains(saved) }) {
            p.setFrameOrigin(saved)
        } else if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let x = vf.midX - fitSize.width / 2
            let y = vf.maxY - fitSize.height - 14
            p.setFrameOrigin(NSPoint(x: x, y: y))
        }
        p.orderFront(nil)
        self.panel = p
    }

    func hide() {
        if let frame = panel?.frame {
            lastOrigin = frame.origin
        }
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct HUDPillView: View {
    @ObservedObject var recorder: RecorderController
    let onDrag: (CGSize) -> Void
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(recorder.isPaused ? FLTheme.warn : FLTheme.rec)
                .frame(width: 10, height: 10)
                .opacity(recorder.isPaused ? 1.0 : (pulse ? 0.35 : 1.0))
                .animation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true), value: pulse)
                .onAppear { pulse = true }

            Text(Formatters.duration(recorder.elapsedSeconds))
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .foregroundColor(FLTheme.text)
                .frame(minWidth: 58, alignment: .leading)

            if recorder.fileSizeBytes > 0 {
                Text(Formatters.bytes(recorder.fileSizeBytes))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(FLTheme.textMuted)
            }

            if recorder.micAlert {
                Text("NO MIC")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(FLTheme.rec)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(FLTheme.rec.opacity(0.2))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(FLTheme.rec, lineWidth: 1))
                    .help("Microphone unavailable — your voice is not being recorded")
            }

            HStack(spacing: 4) {
                Button {
                    recorder.togglePause()
                } label: {
                    Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(FLIconButtonStyle(size: 28))
                .help(recorder.isPaused ? "Resume recording" : "Pause recording")

                Button {
                    recorder.addMarker()
                } label: {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(FLIconButtonStyle(size: 28))
                .help("Add chapter marker")

                Button {
                    Task { await recorder.stopRecording() }
                } label: {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(FLTheme.rec)
                        .frame(width: 11, height: 11)
                }
                .buttonStyle(FLIconButtonStyle(size: 28))
                .help("Stop recording")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .background(Color(hex: 0x16181D, opacity: 0.94))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(FLTheme.stroke, lineWidth: 1))
        .padding(6)
    }
}

/// Click-through 2px outline around the recorded area (invisible in recordings).
@MainActor
final class RegionBorderController {
    private var window: NSWindow?
    private var timer: Timer?

    func show(rectProvider: @escaping () -> CGRect?) {
        hide()
        let w = NSWindow(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        w.isReleasedWhenClosed = false
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .floating
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.sharingType = .none

        let borderView = RegionBorderNSView()
        w.contentView = borderView
        self.window = w

        let update = { [weak w] in
            guard let w, let cgRect = rectProvider(), cgRect.width > 10, cgRect.height > 10 else {
                w?.orderOut(nil)
                return
            }
            let padded = cgRect.insetBy(dx: -3, dy: -3)
            w.setFrame(cgRectToAppKit(padded), display: true)
            w.orderFront(nil)
        }
        update()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            Task { @MainActor in update() }
        }
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        window?.orderOut(nil)
        window = nil
    }
}

private final class RegionBorderNSView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        FLTheme.nsRec.setStroke()
        path.lineWidth = 2
        path.stroke()
    }
}

/// Silent capture-excluded 3-2-1 countdown ring centered on the capture area.
@MainActor
final class CountdownPanelController {
    private var window: NSWindow?
    private var timer: Timer?

    func show(in cgRect: CGRect?, seconds: Int) {
        hide()
        guard seconds > 0 else { return }

        final class Model: ObservableObject {
            @Published var remaining: Int
            init(_ r: Int) { self.remaining = r }
        }
        let model = Model(seconds)

        let view = CountdownRingView(remaining: model.remaining)
        let hosting = NSHostingController(rootView: view)
        let size: CGFloat = 200
        let frame: CGRect
        if let cgRect {
            let appRect = cgRectToAppKit(cgRect)
            frame = CGRect(x: appRect.midX - size / 2, y: appRect.midY - size / 2, width: size, height: size)
        } else if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            frame = CGRect(x: vf.midX - size / 2, y: vf.midY - size / 2, width: size, height: size)
        } else {
            frame = CGRect(x: 400, y: 400, width: size, height: size)
        }

        let w = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentViewController = hosting
        w.isOpaque = false
        w.backgroundColor = .clear
        w.ignoresMouseEvents = true
        w.level = .statusBar
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.sharingType = .none
        w.orderFront(nil)
        self.window = w

        var left = seconds
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self, weak hosting] t in
            left -= 1
            if left <= 0 {
                t.invalidate()
                Task { @MainActor in self?.hide() }
            } else {
                Task { @MainActor in
                    hosting?.rootView = CountdownRingView(remaining: left)
                }
            }
        }
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        window?.orderOut(nil)
        window = nil
    }
}

private struct CountdownRingView: View {
    let remaining: Int
    var body: some View {
        ZStack {
            Circle()
                .fill(Color(hex: 0x101114, opacity: 0.85))
                .overlay(Circle().stroke(FLTheme.rec, lineWidth: 5))
            Text("\(remaining)")
                .font(.system(size: 86, weight: .bold, design: .rounded))
                .foregroundColor(.white)
        }
        .padding(10)
    }
}

private let toastWidth: CGFloat = 390

/// Capture-excluded bottom-right notification toasts with one-click Open, Show in Finder, Fix Audio, Copy Video, and Copy Path.
@MainActor
final class ToastPanelController {
    private var panel: NSPanel?
    private var dismissWork: DispatchWorkItem?
    var onFixAudio: ((URL) -> Void)?

    func show(_ note: FramelockNotification) {
        dismissWork?.cancel()
        panel?.orderOut(nil)

        let view = ToastCardView(
            note: note,
            onDismiss: { [weak self] in self?.hide() },
            onFixAudio: { [weak self] url in
                self?.hide()
                self?.onFixAudio?(url)
            }
        )
        let hosting = NSHostingController(rootView: view)
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: toastWidth, height: 110),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isReleasedWhenClosed = false
        p.contentViewController = hosting
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.sharingType = .none
        p.hidesOnDeactivate = false

        let fit = hosting.view.fittingSize
        p.setContentSize(NSSize(width: toastWidth, height: fit.height))
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: vf.maxX - toastWidth - 16, y: vf.minY + 16))
        }
        p.orderFront(nil)
        panel = p

        let life: Double = note.isError ? 9.0 : (note.fileURL != nil ? 7.0 : 3.5)
        let work = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + life, execute: work)
    }

    func hide() {
        dismissWork?.cancel()
        dismissWork = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct ToastCardView: View {
    let note: FramelockNotification
    let onDismiss: () -> Void
    let onFixAudio: (URL) -> Void
    @State private var copied = false
    @State private var copiedPath = false

    private var accentColor: Color {
        if note.isError { return FLTheme.rec }
        if note.fileURL != nil { return FLTheme.good }
        return FLTheme.accent
    }

    private var isVideoFile: Bool {
        guard let url = note.fileURL else { return false }
        return AudioCompanion.videoExtensions.contains(url.pathExtension.lowercased())
    }

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            RoundedRectangle(cornerRadius: 2)
                .fill(accentColor)
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 4) {
                Text(note.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(FLTheme.text)
                if !note.message.isEmpty {
                    Text(note.message)
                        .font(.system(size: 12))
                        .foregroundColor(FLTheme.textDim)
                        .lineLimit(3)
                }
                if let url = note.fileURL, FileManager.default.fileExists(atPath: url.path) {
                    // File actions, then clipboard actions. Fixed rows, so a "copied" label never reflows the panel.
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Button("Open") {
                                NSWorkspace.shared.open(url)
                                onDismiss()
                            }
                            Button("Show") {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                                onDismiss()
                            }
                            if isVideoFile {
                                Button("Fix audio") {
                                    onFixAudio(url)
                                }
                            }
                        }
                        HStack(spacing: 6) {
                            if isVideoFile {
                                Button(copied ? "Copied ✓" : "Copy video") {
                                    if RecorderController.copyVideoToClipboard(url) {
                                        copied = true
                                        copiedPath = false
                                    }
                                }
                            }
                            Button(copiedPath ? "Path copied ✓" : "Copy path") {
                                if RecorderController.copyPathToClipboard(url) {
                                    copiedPath = true
                                    copied = false
                                }
                            }
                            .help("Copy the full file path to your clipboard")
                        }
                    }
                    .buttonStyle(FLGhostButtonStyle(compact: true))
                    .padding(.top, 4)
                }
            }

            Spacer(minLength: 4)

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(FLTheme.textMuted)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(FLTheme.bg2)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(FLTheme.stroke, lineWidth: 1))
        .padding(6)
        .frame(width: toastWidth) // Wrap text at the panel width so fittingSize reports the real height.
    }
}
