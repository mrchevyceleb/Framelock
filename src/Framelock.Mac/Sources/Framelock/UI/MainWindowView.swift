import SwiftUI
import AppKit

struct MainWindowView: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var store: SettingsStore
    @ObservedObject var library: RecordingsLibrary
    let onFixAudio: (URL) -> Void

    @State private var selectedTab: SettingsTab
    @State private var selectedOverlayID: String?

    init(
        recorder: RecorderController,
        store: SettingsStore,
        library: RecordingsLibrary,
        initialTab: SettingsTab = .output,
        onFixAudio: @escaping (URL) -> Void
    ) {
        self.recorder = recorder
        self.store = store
        self.library = library
        self._selectedTab = State(initialValue: initialTab)
        self.onFixAudio = onFixAudio
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeaderBar
            HStack(spacing: 14) {
                // Left studio column: source bar, live preview, tactile transport bar
                VStack(spacing: 12) {
                    sourceBar
                    previewStage
                    transportBar
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Right column: crisp Framelock settings & recordings tabs
                SettingsTabsPanel(
                    recorder: recorder,
                    store: store,
                    library: library,
                    selectedTab: $selectedTab,
                    selectedOverlayID: $selectedOverlayID,
                    onFixAudio: onFixAudio
                )
                .frame(width: 430)
            }
            .padding(14)
        }
        .background(FLTheme.bg0)
        .preferredColorScheme(.dark)
        .frame(minWidth: 1080, idealWidth: 1320, minHeight: 680, idealHeight: 820)
    }

    // MARK: - Top Header Bar

    private var topHeaderBar: some View {
        HStack(spacing: 12) {
            FramelockLogoMark(size: 20)
            Text("Framelock")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(FLTheme.text)

            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                Text(recorder.statusText)
                    .font(.system(size: 12))
                    .foregroundColor(FLTheme.textDim)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(FLTheme.bg2)
            .clipShape(Capsule())

            Spacer()

            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: store.data.outputFolder))
            } label: {
                Label("Recordings", systemImage: "folder")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(FLGhostButtonStyle(compact: true))
            .help("Open recordings folder")
        }
        .padding(.leading, 80) // Clear macOS traffic-light window controls cleanly
        .padding(.trailing, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var statusDotColor: Color {
        switch recorder.state {
        case .recording: return FLTheme.rec
        case .paused: return FLTheme.warn
        case .starting, .finalizing: return FLTheme.accent
        case .idle: return FLTheme.good
        }
    }

    // MARK: - Source Bar

    private var sourceBar: some View {
        FLCard(padding: 10) {
            HStack(spacing: 10) {
                // Source segmented selector
                HStack(spacing: 2) {
                    ForEach(SourceKind.allCases) { kind in
                        Button {
                            store.data.sourceKind = kind
                            recorder.refreshDevices()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: iconForSource(kind))
                                    .font(.system(size: 12))
                                Text(kind.rawValue)
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundColor(store.data.sourceKind == kind ? FLTheme.text : FLTheme.textDim)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(store.data.sourceKind == kind ? FLTheme.bg4 : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(FLTheme.bg2)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .disabled(recorder.isBusy)

                // Source target selector
                Group {
                    switch store.data.sourceKind {
                    case .display:
                        Picker("", selection: $store.data.displayID) {
                            ForEach(recorder.displays) { d in
                                Text(d.label).tag(d.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)

                    case .window:
                        Picker("", selection: $store.data.windowID) {
                            Text("Choose a window…").tag(UInt32(0))
                            ForEach(recorder.windows) { w in
                                Text("\(w.displayTitle) (\(w.sizeLabel))").tag(w.id)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: store.data.windowID) { _, newID in
                            if let w = recorder.windows.first(where: { $0.id == newID }) {
                                store.data.windowTitle = w.title
                                store.data.windowAppName = w.appName
                            }
                        }
                        .frame(maxWidth: .infinity)

                    case .region:
                        HStack(spacing: 10) {
                            Button {
                                launchRegionPicker()
                            } label: {
                                Label("Select region", systemImage: "viewfinder")
                            }
                            .buttonStyle(FLPrimaryButtonStyle(compact: true))

                            Text("\(store.data.regionWidth)×\(store.data.regionHeight) at \(store.data.regionX), \(store.data.regionY)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(FLTheme.textDim)
                                .lineLimit(1)
                            Spacer()
                        }

                    case .webcam:
                        Picker("", selection: Binding<String>(
                            get: { store.data.webcamDeviceID ?? "" },
                            set: { store.data.webcamDeviceID = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("Default camera").tag("")
                            ForEach(recorder.cameras) { c in
                                Text(c.name).tag(c.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                    }
                }
                .disabled(recorder.isBusy)

                if store.data.sourceKind != .webcam {
                    Toggle("Cursor", isOn: $store.data.captureCursor)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Live Preview Stage

    private var previewStage: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(hex: 0x08090B))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(FLTheme.stroke, lineWidth: 1)
                )

            if let cg = recorder.previewImage {
                GeometryReader { geo in
                    let imgAspect = CGFloat(cg.width) / max(1, CGFloat(cg.height))
                    let box = fitRect(aspect: imgAspect, inside: geo.size.insetBy(dx: 10, dy: 10))
                    ZStack(alignment: .topLeading) {
                        Image(decorative: cg, scale: 1.0)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: box.width, height: box.height)
                            .position(x: geo.size.width / 2, y: geo.size.height / 2)

                        // Interactive overlay drag hit targets when on Overlays tab
                        if selectedTab == .overlays {
                            ForEach($store.data.overlays) { $item in
                                if item.visible {
                                    let aspect: CGFloat = item.kind == .webcam ? 9.0 / 16.0 : 0.25
                                    let r = FrameCompositor.overlayRect(item: item, contentAspect: aspect, outputSize: box.size)
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(selectedOverlayID == item.id ? FLTheme.accent : FLTheme.accent.opacity(0.4), lineWidth: 2)
                                        .background(FLTheme.accent.opacity(selectedOverlayID == item.id ? 0.12 : 0.03))
                                        .frame(width: r.width, height: r.height)
                                        .position(x: box.minX + r.midX, y: box.minY + r.midY)
                                        .gesture(
                                            DragGesture()
                                                .onChanged { val in
                                                    selectedOverlayID = item.id
                                                    item.anchor = .custom
                                                    let nx = (val.location.x - box.minX - r.width / 2) / max(1, box.width)
                                                    let ny = (val.location.y - box.minY - r.height / 2) / max(1, box.height)
                                                    item.x = max(0, min(1.0 - item.width, Double(nx)))
                                                    item.y = max(0, min(0.95, Double(ny)))
                                                }
                                        )
                                }
                            }
                        }
                    }
                }
            } else if !recorder.hasScreenPermission && store.data.sourceKind != .webcam {
                VStack(spacing: 10) {
                    Image(systemName: "rectangle.dashed.badge.record")
                        .font(.system(size: 34))
                        .foregroundColor(FLTheme.accent)
                    Text("Screen Recording Permission Needed")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(FLTheme.text)
                    FLHint("Framelock uses native macOS ScreenCaptureKit for ultra-fast capture and system audio (no BlackHole required).")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                    Button("Grant Screen Recording Access") {
                        recorder.requestScreenPermission()
                    }
                    .buttonStyle(FLPrimaryButtonStyle())
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "display")
                        .font(.system(size: 32))
                        .foregroundColor(FLTheme.textMuted)
                    Text("Preview warming up…")
                        .font(.system(size: 13))
                        .foregroundColor(FLTheme.textDim)
                }
            }

            // Output + Live FPS badges
            VStack {
                HStack {
                    Text(recorder.outputInfo)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(FLTheme.textDim)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color(hex: 0x0D0E12, opacity: 0.78))
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                    Spacer()

                    if !recorder.statsText.isEmpty {
                        Text(recorder.statsText)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(FLTheme.textDim)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color(hex: 0x0D0E12, opacity: 0.78))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
                Spacer()
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Tactile Record Transport Bar

    private var transportBar: some View {
        FLCard(padding: 12) {
            HStack(spacing: 14) {
                // Iconic Record / Stop ring button
                Button {
                    recorder.toggleRecording()
                } label: {
                    ZStack {
                        Circle()
                            .fill(FLTheme.bg2)
                            .overlay(
                                Circle().stroke(recorder.isRecording ? FLTheme.rec : FLTheme.bg4, lineWidth: 3)
                            )
                            .frame(width: 54, height: 54)

                        if recorder.isRecording {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(FLTheme.rec)
                                .frame(width: 20, height: 20)
                        } else {
                            Circle()
                                .fill(FLTheme.rec)
                                .frame(width: 24, height: 24)
                        }
                    }
                }
                .buttonStyle(.plain)
                .opacity(recorder.isBusy ? 0.55 : 1.0)
                .disabled(recorder.state == .finalizing)
                .help("Start / stop recording (\(store.data.hotkeyRecord))")

                // True Pause / Resume button
                Button {
                    recorder.togglePause()
                } label: {
                    Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(recorder.isPaused ? FLTheme.warn : FLTheme.text)
                }
                .buttonStyle(FLIconButtonStyle(size: 40))
                .disabled(!recorder.isRecording)
                .help(recorder.isPaused ? "Resume recording (\(store.data.hotkeyPause))" : "Pause recording (\(store.data.hotkeyPause))")

                // Monospace timer + file size
                VStack(alignment: .leading, spacing: 2) {
                    Text(Formatters.duration(recorder.elapsedSeconds))
                        .font(.system(size: 26, weight: .semibold, design: .monospaced))
                        .foregroundColor(recorder.isPaused ? FLTheme.warn : FLTheme.text)
                    Text(recorder.fileSizeBytes > 0 ? Formatters.bytes(recorder.fileSizeBytes) : (recorder.isPaused ? "Paused" : "Ready"))
                        .font(.system(size: 11.5))
                        .foregroundColor(FLTheme.textMuted)
                }
                .frame(minWidth: 96, alignment: .leading)

                // Live dual VU meters + active mic name / red Mic unavailable warning
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Image(systemName: store.data.desktopMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 11))
                            .foregroundColor(store.data.desktopMuted ? FLTheme.rec : FLTheme.textMuted)
                            .frame(width: 14)
                        FLMeterBar(level: recorder.desktopLevel)
                    }
                    HStack(spacing: 8) {
                        Button {
                            recorder.toggleMicMute()
                        } label: {
                            Image(systemName: store.data.micMuted ? "mic.slash.fill" : "mic.fill")
                                .font(.system(size: 11))
                                .foregroundColor(store.data.micMuted ? FLTheme.rec : FLTheme.textMuted)
                                .frame(width: 14)
                        }
                        .buttonStyle(.plain)
                        .help("Mute / unmute mic")
                        FLMeterBar(level: recorder.micLevel)
                    }
                    if recorder.micAlert {
                        Button {
                            selectedTab = .audio
                        } label: {
                            Text("Mic unavailable — fix in Audio")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(FLTheme.rec)
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 22)
                        .help(recorder.micWarning ?? "Microphone unavailable")
                    } else {
                        Text(recorder.micStatus)
                            .font(.system(size: 10.5))
                            .foregroundColor(FLTheme.textMuted)
                            .lineLimit(1)
                            .padding(.leading, 22)
                    }
                }
                .frame(minWidth: 150, maxWidth: 240)

                Spacer(minLength: 4)

                // Marker + Screenshot actions
                HStack(spacing: 6) {
                    Button {
                        recorder.addMarker()
                    } label: {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(FLIconButtonStyle(size: 38))
                    .disabled(!recorder.isRecording)
                    .help("Add chapter marker (\(store.data.hotkeyMarker))")

                    Button {
                        recorder.takeScreenshot()
                    } label: {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(FLIconButtonStyle(size: 38))
                    .help("Screenshot PNG (\(store.data.hotkeyScreenshot))")
                }
            }
        }
    }

    private func iconForSource(_ kind: SourceKind) -> String {
        switch kind {
        case .display: return "display"
        case .window: return "macwindow"
        case .region: return "viewfinder"
        case .webcam: return "web.camera"
        }
    }

    private func launchRegionPicker() {
        let out: (Int, Int)? = store.data.useSourceResolution ? nil : (store.data.outputWidth, store.data.outputHeight)
        let lastRect = CGRect(
            x: store.data.regionX,
            y: store.data.regionY,
            width: store.data.regionWidth,
            height: store.data.regionHeight
        )
        RegionPickerSession.pick(
            outputSize: out,
            lastDisplayID: store.data.regionDisplayID,
            lastPhysicalRect: lastRect
        ) { result in
            guard let result else { return }
            recorder.applyPickedRegion(
                displayID: result.displayID,
                physicalRect: result.physicalRect,
                exactSize: result.exactSize
            )
        }
    }

    private func fitRect(aspect: CGFloat, inside size: CGSize) -> CGRect {
        let w: CGFloat
        let h: CGFloat
        if size.width / max(1, size.height) > aspect {
            h = size.height
            w = h * aspect
        } else {
            w = size.width
            h = w / aspect
        }
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }
}

private extension CGSize {
    func insetBy(dx: CGFloat, dy: CGFloat) -> CGSize {
        CGSize(width: max(1, width - dx * 2), height: max(1, height - dy * 2))
    }
}
