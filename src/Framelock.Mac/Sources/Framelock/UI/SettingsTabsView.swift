import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum SettingsTab: String, CaseIterable, Identifiable {
    case output = "Output"
    case encoder = "Encoder"
    case audio = "Audio"
    case overlays = "Overlays"
    case hotkeys = "Hotkeys"
    case general = "General"
    case recordings = "Recordings"
    var id: String { rawValue }
}

struct SettingsTabsPanel: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var store: SettingsStore
    @ObservedObject var library: RecordingsLibrary
    @Binding var selectedTab: SettingsTab
    @Binding var selectedOverlayID: String?
    let onFixAudio: (URL) -> Void

    var body: some View {
        FLCard(padding: 12) {
            VStack(spacing: 12) {
                // Clean pill tab bar
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(SettingsTab.allCases) { tab in
                            Button {
                                selectedTab = tab
                                if tab == .recordings {
                                    library.refresh(folder: store.data.outputFolder)
                                }
                            } label: {
                                Text(tab.rawValue)
                                    .font(.system(size: 12, weight: selectedTab == tab ? .semibold : .medium))
                                    .foregroundColor(selectedTab == tab ? FLTheme.text : FLTheme.textDim)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(selectedTab == tab ? FLTheme.bg4 : Color.clear)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(FLTheme.bg2)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                // Active tab content
                Group {
                    switch selectedTab {
                    case .output: outputTab
                    case .encoder: encoderTab
                    case .audio: audioTab
                    case .overlays: overlaysTab
                    case .hotkeys: hotkeysTab
                    case .general: generalTab
                    case .recordings:
                        RecordingsTabView(
                            library: library,
                            outputFolder: store.data.outputFolder,
                            onFixAudio: onFixAudio
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    // MARK: - Output Tab

    private var outputTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                FLSectionHeader("Quick presets")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6)], spacing: 6) {
                    ForEach(Presets.quick) { p in
                        Button {
                            var d = store.data
                            d.useSourceResolution = false
                            d.outputWidth = p.width
                            d.outputHeight = p.height
                            d.fps = p.fps
                            d.quality = p.quality
                            store.data = d
                        } label: {
                            Text(p.name)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(FLGhostButtonStyle(compact: true))
                        .help(p.description)
                        .disabled(!recorder.canEditPipelineSettings)
                    }
                }

                Group {
                    FLFieldLabel("Output resolution")
                    Picker("", selection: Binding<String>(
                        get: {
                            if store.data.useSourceResolution { return "Match source (no scaling)-0x0" }
                            if let match = Presets.resolutions.first(where: { $0.width == store.data.outputWidth && $0.height == store.data.outputHeight }) {
                                return match.id
                            }
                            return "Custom…--1x-1"
                        },
                        set: { id in
                            guard let preset = Presets.resolutions.first(where: { $0.id == id }) else { return }
                            if preset.isSource {
                                store.data.useSourceResolution = true
                            } else if !preset.isCustom {
                                store.data.useSourceResolution = false
                                store.data.outputWidth = preset.width
                                store.data.outputHeight = preset.height
                            } else {
                                store.data.useSourceResolution = false
                            }
                        }
                    )) {
                        ForEach(Presets.resolutions) { r in
                            Text(r.label).tag(r.id)
                        }
                    }
                    .labelsHidden()

                    if !store.data.useSourceResolution {
                        HStack(spacing: 8) {
                            TextField("Width", value: $store.data.outputWidth, format: .number)
                                .textFieldStyle(.roundedBorder)
                            Text("×").foregroundColor(FLTheme.textMuted)
                            TextField("Height", value: $store.data.outputHeight, format: .number)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    FLHint("Exact output pixels. Pick an exact region preset (4K, 1440p, 1080p, 720p, Shorts) for zero scaling distortion on ultrawides.")

                    FLFieldLabel("Frame rate")
                    Picker("", selection: $store.data.fps) {
                        ForEach(Presets.frameRates, id: \.self) { f in
                            Text("\(f) fps").tag(f)
                        }
                    }
                    .labelsHidden()

                    FLFieldLabel("Scaling mode")
                    Picker("", selection: $store.data.scaleMode) {
                        ForEach(ScaleMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                .disabled(!recorder.canEditPipelineSettings)

                FLFieldLabel("Bar colour (Fit mode)")
                TextField("#000000", text: $store.data.backgroundColorHex)
                    .textFieldStyle(.roundedBorder)
            }
            .padding(.trailing, 4)
        }
    }

    // MARK: - Encoder Tab

    private var encoderTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                FLFieldLabel("Video encoder")
                Picker("", selection: $store.data.videoCodec) {
                    ForEach(VideoCodecChoice.allCases) { c in
                        Text(c.label).tag(c)
                    }
                }
                .labelsHidden()
                FLHint("Apple Silicon Media Engine hardware VideoToolbox encoding costs almost zero CPU.")

                FLFieldLabel("Rate control")
                Picker("", selection: $store.data.rateControl) {
                    ForEach(RateControlMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if store.data.rateControl == .constantQuality {
                    HStack {
                        FLFieldLabel("Quality")
                        Spacer()
                        Text("\(Presets.qualityLabel(store.data.quality)) · \(store.data.quality)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(FLTheme.text)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(46 - store.data.quality) },
                            set: { store.data.quality = 46 - Int($0.rounded()) }
                        ),
                        in: 12...34,
                        step: 1
                    )
                    FLHint("Lower number = sharper picture. 18–22 is visually lossless for YouTube uploads.")
                } else {
                    HStack {
                        FLFieldLabel("Target bitrate")
                        Spacer()
                        Text("\(store.data.bitrateMbps) Mbps")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(FLTheme.text)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(store.data.bitrateMbps) },
                            set: { store.data.bitrateMbps = Int($0.rounded()) }
                        ),
                        in: 5...250,
                        step: 1
                    )
                    let (w, h) = recorder.resolvedOutputSize()
                    let suggested = Presets.suggestedBitrateMbps(width: w, height: h, fps: store.data.fps)
                    HStack {
                        FLHint("Suggested for \(w)×\(h)@\(store.data.fps): \(suggested) Mbps")
                        Spacer()
                        Button("Use") { store.data.bitrateMbps = suggested }
                            .buttonStyle(FLGhostButtonStyle(compact: true))
                    }
                }

                FLFieldLabel("Keyframe interval")
                Picker("", selection: $store.data.keyframeSeconds) {
                    ForEach(Presets.keyframeChoices, id: \.self) { k in
                        Text("Every \(k) s").tag(k)
                    }
                }
                .labelsHidden()

                Divider().overlay(FLTheme.stroke)
                FLSectionHeader("File")

                FLFieldLabel("Container")
                Picker("", selection: $store.data.container) {
                    ForEach(ContainerFormat.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Toggle("Crash-safe recording", isOn: $store.data.crashSafe)
                    .toggleStyle(.switch)
                FLHint("Writes playable fragmented MP4 chunks every 2 seconds while recording, then fast-remuxes cleanly with faststart on stop (zero re-encoding).")
            }
            .disabled(!recorder.canEditPipelineSettings)
            .padding(.trailing, 4)
        }
    }

    // MARK: - Audio Tab

    private var audioTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    FLSectionHeader("System / Game Audio")
                    Spacer()
                    Toggle("", isOn: $store.data.desktopAudioEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                if store.data.desktopAudioEnabled {
                    FLHint("Native macOS ScreenCaptureKit audio — no BlackHole or virtual drivers needed.")
                    HStack(spacing: 8) {
                        Button {
                            store.data.desktopMuted.toggle()
                        } label: {
                            Image(systemName: store.data.desktopMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .foregroundColor(store.data.desktopMuted ? FLTheme.rec : FLTheme.textDim)
                        }
                        .buttonStyle(FLIconButtonStyle(size: 28))

                        Slider(value: $store.data.desktopVolume, in: 0...2, step: 0.05)

                        Text("\(Int((store.data.desktopVolume * 100).rounded()))%")
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(width: 42, alignment: .trailing)
                    }
                    FLMeterBar(level: recorder.desktopLevel)
                }

                Divider().overlay(FLTheme.stroke)

                HStack {
                    FLSectionHeader("Microphone")
                    Spacer()
                    Toggle("", isOn: $store.data.micEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                if store.data.micEnabled {
                    Picker("", selection: Binding<String>(
                        get: { store.data.micDeviceID ?? "" },
                        set: { id in
                            store.data.micDeviceID = id.isEmpty ? nil : id
                            store.data.micDeviceName = recorder.microphones.first(where: { $0.id == id })?.name
                        }
                    )) {
                        Text("System default").tag("")
                        ForEach(recorder.microphones) { mic in
                            Text(mic.label).tag(mic.id)
                        }
                    }
                    .labelsHidden()

                    HStack(spacing: 8) {
                        Button {
                            store.data.micMuted.toggle()
                        } label: {
                            Image(systemName: store.data.micMuted ? "mic.slash.fill" : "mic.fill")
                                .foregroundColor(store.data.micMuted ? FLTheme.rec : FLTheme.textDim)
                        }
                        .buttonStyle(FLIconButtonStyle(size: 28))

                        Slider(value: $store.data.micVolume, in: 0...3, step: 0.05)

                        Text("\(Int((store.data.micVolume * 100).rounded()))%")
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(width: 42, alignment: .trailing)
                    }
                    FLMeterBar(level: recorder.micLevel)

                    if let warn = recorder.micWarning {
                        Text(warn)
                            .font(.system(size: 11.5))
                            .foregroundColor(FLTheme.rec)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(FLTheme.rec.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        FLHint("Active: \(recorder.micStatus)")
                    }

                    Toggle("Noise gate (silence background noise)", isOn: $store.data.micNoiseGate)
                        .toggleStyle(.switch)
                    if store.data.micNoiseGate {
                        HStack {
                            Slider(value: $store.data.micGateDb, in: -70...(-20), step: 1)
                            Text("\(Int(store.data.micGateDb)) dB")
                                .font(.system(size: 11.5, design: .monospaced))
                                .frame(width: 50, alignment: .trailing)
                        }
                    }

                    HStack {
                        FLFieldLabel("Mic sync offset")
                        Spacer()
                        Text("\(store.data.micSyncOffsetMs) ms")
                            .font(.system(size: 11.5, design: .monospaced))
                    }
                    Slider(
                        value: Binding(
                            get: { Double(store.data.micSyncOffsetMs) },
                            set: { store.data.micSyncOffsetMs = Int($0.rounded()) }
                        ),
                        in: -300...300,
                        step: 5
                    )
                }

                Divider().overlay(FLTheme.stroke)
                FLSectionHeader("Tracks")
                Group {
                    Toggle("Keep separate system & mic audio for editing", isOn: $store.data.separateAudioTracks)
                        .toggleStyle(.switch)
                    FLHint("Videos always play system + mic together in one track. Separate tracks live in a small .audio.m4a companion file for Fix Audio.")

                    FLFieldLabel("Audio quality (AAC)")
                    Picker("", selection: $store.data.audioBitrateKbps) {
                        ForEach(Presets.audioBitrates, id: \.self) { kb in
                            Text("\(kb) kbps").tag(kb)
                        }
                    }
                    .labelsHidden()
                }
                .disabled(!recorder.canEditPipelineSettings)
            }
            .padding(.trailing, 4)
        }
    }

    // MARK: - Overlays Tab

    private var overlaysTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Button("Add webcam") {
                        let item = OverlayItem(name: "Webcam", kind: .webcam, width: 0.24, anchor: .bottomRight)
                        store.data.overlays.append(item)
                        selectedOverlayID = item.id
                    }
                    .buttonStyle(FLPrimaryButtonStyle(compact: true))

                    Button("Add text") {
                        let item = OverlayItem(name: "Text", kind: .text, text: "@framelock", width: 0.22, anchor: .bottomLeft)
                        store.data.overlays.append(item)
                        selectedOverlayID = item.id
                    }
                    .buttonStyle(FLGhostButtonStyle(compact: true))

                    Button("Add image") {
                        pickOverlayImage()
                    }
                    .buttonStyle(FLGhostButtonStyle(compact: true))
                }

                if store.data.sourceKind == .webcam || store.data.overlays.contains(where: { $0.kind == .webcam }) {
                    webcamSettingsBlock
                }

                if store.data.overlays.isEmpty {
                    FLHint("Add a webcam picture-in-picture overlay, text handle, or PNG logo. Drag overlays directly on the preview.")
                } else {
                    VStack(spacing: 5) {
                        ForEach($store.data.overlays) { $item in
                            HStack(spacing: 8) {
                                Toggle("", isOn: $item.visible)
                                    .toggleStyle(.checkbox)
                                    .labelsHidden()
                                Text(item.name)
                                    .font(.system(size: 12.5, weight: selectedOverlayID == item.id ? .semibold : .regular))
                                    .foregroundColor(FLTheme.text)
                                Spacer()
                                Text(item.kind.rawValue)
                                    .font(.system(size: 11))
                                    .foregroundColor(FLTheme.textMuted)
                                Button {
                                    store.data.overlays.removeAll { $0.id == item.id }
                                    if selectedOverlayID == item.id { selectedOverlayID = nil }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundColor(FLTheme.rec)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(selectedOverlayID == item.id ? FLTheme.bg3 : FLTheme.bg2)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .onTapGesture { selectedOverlayID = item.id }
                        }
                    }

                    if let selID = selectedOverlayID,
                       let idx = store.data.overlays.firstIndex(where: { $0.id == selID }) {
                        overlayEditor(item: $store.data.overlays[idx])
                    }
                }
            }
            .padding(.trailing, 4)
        }
    }

    private var webcamSettingsBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            FLSectionHeader("Camera")
            Picker("", selection: Binding<String>(
                get: { store.data.webcamDeviceID ?? "" },
                set: { store.data.webcamDeviceID = $0.isEmpty ? nil : $0 }
            )) {
                Text("Default camera").tag("")
                ForEach(recorder.cameras) { cam in
                    Text(cam.name).tag(cam.id)
                }
            }
            .labelsHidden()

            HStack {
                Toggle("Mirror horizontally", isOn: $store.data.webcamMirror)
                    .toggleStyle(.switch)
            }
            FLHint(recorder.webcamStatus)
        }
        .padding(10)
        .background(FLTheme.bg2)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func overlayEditor(item: Binding<OverlayItem>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(FLTheme.stroke)
            FLFieldLabel("Name")
            TextField("Name", text: item.name)
                .textFieldStyle(.roundedBorder)

            if item.wrappedValue.kind == .text {
                FLFieldLabel("Text")
                TextField("@handle", text: item.text)
                    .textFieldStyle(.roundedBorder)
                Toggle("Drop shadow", isOn: item.shadow).toggleStyle(.switch)
            } else if item.wrappedValue.kind == .webcam {
                Toggle("Rounded corners", isOn: item.roundedCorners).toggleStyle(.switch)
            }

            FLFieldLabel("Anchor position")
            LazyVGrid(columns: [GridItem(.fixed(32)), GridItem(.fixed(32)), GridItem(.fixed(32))], spacing: 4) {
                ForEach([OverlayAnchor.topLeft, .topCenter, .topRight, .middleLeft, .center, .middleRight, .bottomLeft, .bottomCenter, .bottomRight], id: \.self) { anc in
                    Button {
                        item.anchor.wrappedValue = anc
                    } label: {
                        Circle()
                            .fill(item.anchor.wrappedValue == anc ? .white : FLTheme.textDim)
                            .frame(width: 6, height: 6)
                            .frame(width: 28, height: 22)
                            .background(item.anchor.wrappedValue == anc ? FLTheme.accent : FLTheme.bg3)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack {
                FLFieldLabel("Size")
                Spacer()
                Text("\(Int((item.width.wrappedValue * 100).rounded()))%")
                    .font(.system(size: 11.5, design: .monospaced))
            }
            Slider(value: item.width, in: 0.05...0.75)

            HStack {
                FLFieldLabel("Opacity")
                Spacer()
                Text("\(Int((item.opacity.wrappedValue * 100).rounded()))%")
                    .font(.system(size: 11.5, design: .monospaced))
            }
            Slider(value: item.opacity, in: 0.1...1.0)
        }
    }

    private func pickOverlayImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .heic]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            let item = OverlayItem(
                name: url.deletingPathExtension().lastPathComponent,
                kind: .image,
                imagePath: url.path,
                width: 0.16,
                anchor: .topRight
            )
            store.data.overlays.append(item)
            selectedOverlayID = item.id
        }
    }

    // MARK: - Hotkeys Tab

    private var hotkeysTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                hotkeyRow("Start / stop recording", binding: $store.data.hotkeyRecord)
                hotkeyRow("Pause / resume", binding: $store.data.hotkeyPause)
                hotkeyRow("Add marker / chapter", binding: $store.data.hotkeyMarker)
                hotkeyRow("Screenshot", binding: $store.data.hotkeyScreenshot)
                hotkeyRow("Mute / unmute mic", binding: $store.data.hotkeyMicMute)
                FLHint("Global hotkeys work across every app and fullscreen space with zero Accessibility prompts. Click a box and press new keys; Delete clears.")
            }
            .padding(.trailing, 4)
        }
    }

    private func hotkeyRow(_ title: String, binding: Binding<String>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundColor(FLTheme.text)
            Spacer()
            HotkeyRecorderField(hotkey: binding)
                .frame(width: 145, height: 28)
        }
    }

    // MARK: - General Tab

    private var generalTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                FLFieldLabel("Save recordings to")
                HStack(spacing: 6) {
                    TextField("Output folder", text: $store.data.outputFolder)
                        .textFieldStyle(.roundedBorder)
                    Button("Browse…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, let url = panel.url {
                            store.data.outputFolder = url.path
                        }
                    }
                    .buttonStyle(FLGhostButtonStyle(compact: true))
                }

                FLFieldLabel("File name")
                TextField("{source} {date} {time}", text: $store.data.fileNameTemplate)
                    .textFieldStyle(.roundedBorder)
                FLHint("{source} {date} {time} {res} {fps} expand automatically.")

                FLFieldLabel("Countdown before recording")
                Picker("", selection: $store.data.countdownSeconds) {
                    ForEach(Presets.countdowns, id: \.self) { s in
                        Text(s == 0 ? "None (instant)" : "\(s) seconds").tag(s)
                    }
                }
                .labelsHidden()

                Divider().overlay(FLTheme.stroke)
                FLSectionHeader("While recording")
                Toggle("Show floating recording HUD", isOn: $store.data.showHud).toggleStyle(.switch)
                Toggle("Outline recorded region", isOn: $store.data.showRegionBorder).toggleStyle(.switch)
                Toggle("Keep Framelock out of recordings", isOn: $store.data.hideAppFromCapture).toggleStyle(.switch)
                Toggle("Live preview while recording", isOn: $store.data.previewWhileRecording).toggleStyle(.switch)
                Toggle("Markers become chapters (+ YouTube list)", isOn: $store.data.saveMarkers).toggleStyle(.switch)
                Toggle("Closing window keeps Framelock in menu bar", isOn: $store.data.closeToMenuBar).toggleStyle(.switch)

                HStack(spacing: 8) {
                    Button("Open logs") {
                        NSWorkspace.shared.open(Paths.logs)
                    }
                    .buttonStyle(FLGhostButtonStyle(compact: true))
                }
                .padding(.top, 4)
            }
            .padding(.trailing, 4)
        }
    }
}
