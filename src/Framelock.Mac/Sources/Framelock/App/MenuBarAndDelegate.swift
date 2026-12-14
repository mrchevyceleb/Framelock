import AppKit
import SwiftUI
import Combine

/// Always-accessible macOS Menu Bar extra showing recording status, live timer, and quick controls.
@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private unowned let recorder: RecorderController
    private let onShowWindow: () -> Void
    private let onQuit: () -> Void
    private var timer: Timer?

    init(recorder: RecorderController, onShowWindow: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.recorder = recorder
        self.onShowWindow = onShowWindow
        self.onQuit = onQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        updateIcon()
        rebuildMenu()

        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateIcon()
            }
        }
    }

    func updateIcon() {
        guard let button = statusItem.button else { return }
        switch recorder.state {
        case .recording:
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            button.contentTintColor = FLTheme.nsRec
            button.title = " " + Formatters.duration(recorder.elapsedSeconds)
        case .paused:
            button.image = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "Paused")
            button.contentTintColor = .systemYellow
            button.title = " " + Formatters.duration(recorder.elapsedSeconds)
        case .starting, .finalizing:
            button.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Framelock")
            button.contentTintColor = FLTheme.nsAccent
            button.title = ""
        case .idle:
            button.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Framelock")
            button.contentTintColor = nil
            button.title = ""
        }
    }

    func rebuildMenu() {
        let menu = NSMenu()

        let recTitle = recorder.isRecording ? "Stop Recording" : "Start Recording"
        let recItem = NSMenuItem(title: recTitle, action: #selector(toggleRecord), keyEquivalent: "")
        recItem.target = self
        menu.addItem(recItem)

        if recorder.isRecording {
            let pauseItem = NSMenuItem(title: recorder.isPaused ? "Resume Recording" : "Pause Recording", action: #selector(togglePause), keyEquivalent: "")
            pauseItem.target = self
            menu.addItem(pauseItem)

            let markerItem = NSMenuItem(title: "Add Chapter Marker", action: #selector(addMarker), keyEquivalent: "")
            markerItem.target = self
            menu.addItem(markerItem)
        }

        let shotItem = NSMenuItem(title: "Take Screenshot", action: #selector(takeShot), keyEquivalent: "")
        shotItem.target = self
        menu.addItem(shotItem)

        menu.addItem(.separator())

        let showItem = NSMenuItem(title: "Show Framelock", action: #selector(showMain), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let folderItem = NSMenuItem(title: "Open Recordings Folder", action: #selector(openFolder), keyEquivalent: "")
        folderItem.target = self
        menu.addItem(folderItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Framelock", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func toggleRecord() { recorder.toggleRecording() }
    @objc private func togglePause() { recorder.togglePause() }
    @objc private func addMarker() { recorder.addMarker() }
    @objc private func takeShot() { recorder.takeScreenshot() }
    @objc private func showMain() { onShowWindow() }
    @objc private func openFolder() { NSWorkspace.shared.open(URL(fileURLWithPath: recorder.settings.outputFolder)) }
    @objc private func quitApp() { onQuit() }
}

/// Application delegate owning the main studio window, menu bar extra, global hotkeys,
/// floating HUD, region border, countdown, toasts, and Fix Audio window.
@MainActor
final class FramelockAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let store = SettingsStore()
    private lazy var recorder = RecorderController(store: store)
    private let library = RecordingsLibrary()
    private let hotkeys = HotkeyManager()
    private let hud = HUDPanelController()
    private let border = RegionBorderController()
    private let countdown = CountdownPanelController()
    private let toast = ToastPanelController()
    private let fixAudio = FixAudioWindowController()

    private var mainWindow: NSWindow?
    private var menuBar: MenuBarController?
    private var settingsCancellable: AnyCancellable?
    private var shouldReallyQuit = false
    private let startHiddenInMenuBar: Bool

    init(startHidden: Bool) {
        self.startHiddenInMenuBar = startHidden
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)

        setupMenuBar()
        setupMainWindow()
        setupCallbacks()

        hotkeys.apply(settings: store.data)
        recorder.startLivePipeline()

        if !startHiddenInMenuBar {
            showMainWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if recorder.isRecording {
            Task {
                await recorder.stopRecording()
                recorder.shutdown()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        recorder.shutdown()
        return .terminateNow
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !shouldReallyQuit && store.data.closeToMenuBar {
            sender.orderOut(nil)
            return false
        }
        return true
    }

    private func setupMainWindow() {
        let rootView = MainWindowView(
            recorder: recorder,
            store: store,
            library: library,
            onFixAudio: { [weak self] url in
                self?.openFixAudio(url)
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.title = "Framelock"
        win.titleVisibility = .hidden
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(FLTheme.bg0)
        win.titlebarAppearsTransparent = true
        win.sharingType = store.data.hideAppFromCapture ? .none : .readOnly
        win.contentViewController = hosting
        win.setContentSize(NSSize(width: 1320, height: 820))
        win.delegate = self
        win.center()
        self.mainWindow = win
    }

    private func setupMenuBar() {
        menuBar = MenuBarController(
            recorder: recorder,
            onShowWindow: { [weak self] in self?.showMainWindow() },
            onQuit: { [weak self] in
                self?.shouldReallyQuit = true
                NSApp.terminate(nil)
            }
        )
    }

    private func setupCallbacks() {
        hotkeys.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleRecord: self.recorder.toggleRecording()
            case .togglePause: self.recorder.togglePause()
            case .addMarker: self.recorder.addMarker()
            case .screenshot: self.recorder.takeScreenshot()
            case .toggleMicMute: self.recorder.toggleMicMute()
            }
        }

        toast.onFixAudio = { [weak self] url in
            self?.openFixAudio(url)
        }

        recorder.onNotification = { [weak self] note in
            self?.toast.show(note)
        }

        recorder.onRecordingSaved = { [weak self] _ in
            guard let self else { return }
            self.library.refresh(folder: self.store.data.outputFolder)
        }

        recorder.onCountdownRequested = { [weak self] rect, secs in
            self?.countdown.show(in: rect, seconds: secs)
        }

        recorder.onStateChanged = { [weak self] state in
            guard let self else { return }
            self.menuBar?.rebuildMenu()
            self.menuBar?.updateIcon()
            switch state {
            case .recording, .paused:
                if self.store.data.showHud {
                    self.hud.show(recorder: self.recorder)
                }
                if self.store.data.showRegionBorder && self.store.data.sourceKind != .display {
                    self.border.show { [weak self] in self?.recorder.captureScreenRectInPoints() }
                }
                if self.store.data.minimizeWhileRecording {
                    self.mainWindow?.orderOut(nil)
                }
            case .idle, .finalizing, .starting:
                self.hud.hide()
                self.border.hide()
                if state != .starting {
                    self.countdown.hide()
                }
            }
        }

        settingsCancellable = store.$data
            .dropFirst()
            .sink { [weak self] data in
                guard let self else { return }
                self.hotkeys.apply(settings: data)
                self.mainWindow?.sharingType = data.hideAppFromCapture ? .none : .readOnly
                if self.recorder.isRecording {
                    if data.showHud { self.hud.show(recorder: self.recorder) } else { self.hud.hide() }
                }
            }
    }

    private func showMainWindow() {
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openFixAudio(_ url: URL) {
        fixAudio.open(for: url) { [weak self] savedURL in
            guard let self else { return }
            self.library.refresh(folder: self.store.data.outputFolder)
            self.toast.show(FramelockNotification(
                title: "Audio updated",
                message: savedURL.lastPathComponent,
                fileURL: savedURL
            ))
        }
    }
}
