import SwiftUI
import AppKit

@MainActor
final class RecordingEntry: ObservableObject, Identifiable {
    let url: URL
    let size: Int64
    let modified: Date
    let cacheKey: String

    nonisolated var id: String { cacheKey }
    var name: String { url.deletingPathExtension().lastPathComponent }

    @Published var info: MediaInfo?
    @Published var thumbnail: NSImage?
    @Published var loadError: String?
    @Published var copiedRecently = false

    init(url: URL, size: Int64, modified: Date) {
        self.url = url
        self.size = size
        self.modified = modified
        self.cacheKey = "\(url.path)|\(size)|\(modified.timeIntervalSince1970)"
    }

    var whenText: String {
        let cal = Calendar.current
        let tf = DateFormatter()
        tf.timeStyle = .short
        let day: String
        if cal.isDateInToday(modified) {
            day = "Today"
        } else if cal.isDateInYesterday(modified) {
            day = "Yesterday"
        } else {
            let df = DateFormatter()
            df.dateFormat = cal.isDate(modified, equalTo: Date(), toGranularity: .year) ? "MMM d" : "MMM d, yyyy"
            day = df.string(from: modified)
        }
        return "\(day) \(tf.string(from: modified)) · \(Formatters.bytes(size))"
    }
}

@MainActor
final class RecordingsLibrary: ObservableObject {
    @Published private(set) var items: [RecordingEntry] = []
    @Published private(set) var summary: String = ""

    private var loadTask: Task<Void, Never>?

    func refresh(folder: String) {
        loadTask?.cancel()
        let dir = URL(fileURLWithPath: folder, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else {
            items = []
            summary = ""
            return
        }

        let existing = Dictionary(uniqueKeysWithValues: items.map { ($0.cacheKey, $0) })
        var found: [RecordingEntry] = []
        var totalSize: Int64 = 0

        for u in urls {
            let ext = u.pathExtension.lowercased()
            guard AudioCompanion.videoExtensions.contains(ext) else { continue }
            if u.lastPathComponent.contains(".recording.") { continue }
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(vals?.fileSize ?? 0)
            let mod = vals?.contentModificationDate ?? Date.distantPast
            let key = "\(u.path)|\(sz)|\(mod.timeIntervalSince1970)"
            let entry = existing[key] ?? RecordingEntry(url: u, size: sz, modified: mod)
            found.append(entry)
            totalSize += sz
        }

        found.sort { $0.modified > $1.modified }
        if found.count > 100 { found = Array(found.prefix(100)) }
        items = found
        summary = found.isEmpty ? "" : "\(found.count) video\(found.count == 1 ? "" : "s") · \(Formatters.bytes(totalSize))"

        let todo = found.filter { $0.info == nil || $0.thumbnail == nil }
        guard !todo.isEmpty else { return }

        loadTask = Task {
            for entry in todo {
                if Task.isCancelled { return }
                do {
                    let info = try await MediaInspector.inspect(url: entry.url)
                    entry.info = info
                    if info.hasVideo {
                        entry.thumbnail = await MediaInspector.thumbnail(
                            for: entry.url,
                            cacheKey: entry.cacheKey,
                            atSeconds: min(info.durationSeconds * 0.1, 10)
                        )
                    }
                } catch {
                    entry.loadError = "Reading…"
                }
            }
        }
    }

    func trashRecording(_ entry: RecordingEntry, folder: String) {
        try? FileManager.default.trashItem(at: entry.url, resultingItemURL: nil)
        let comp = AudioCompanion.path(for: entry.url)
        if FileManager.default.fileExists(atPath: comp.path) {
            try? FileManager.default.trashItem(at: comp, resultingItemURL: nil)
        }
        let ch = AudioCompanion.chaptersPath(for: entry.url)
        if FileManager.default.fileExists(atPath: ch.path) {
            try? FileManager.default.trashItem(at: ch, resultingItemURL: nil)
        }
        refresh(folder: folder)
    }
}

struct RecordingsTabView: View {
    @ObservedObject var library: RecordingsLibrary
    let outputFolder: String
    let onFixAudio: (URL) -> Void

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(library.summary.isEmpty ? "Recordings" : library.summary)
                    .font(.system(size: 11.5))
                    .foregroundColor(FLTheme.textMuted)
                Spacer()
                Button {
                    library.refresh(folder: outputFolder)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(FLIconButtonStyle(size: 26))
                .help("Refresh recordings")

                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: outputFolder))
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                }
                .buttonStyle(FLIconButtonStyle(size: 26))
                .help("Open recordings folder")
            }

            if library.items.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "film")
                        .font(.system(size: 28))
                        .foregroundColor(FLTheme.textMuted)
                    Text("No recordings yet")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(FLTheme.text)
                    FLHint("Finished videos show up here, newest first. Copy video to clipboard or rebalance audio with one click.")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(library.items) { entry in
                            RecordingRowCard(
                                entry: entry,
                                onFixAudio: { onFixAudio(entry.url) },
                                onTrash: { library.trashRecording(entry, folder: outputFolder) }
                            )
                        }
                    }
                    .padding(.bottom, 10)
                }
            }
        }
        .onAppear { library.refresh(folder: outputFolder) }
    }
}

private struct RecordingRowCard: View {
    @ObservedObject var entry: RecordingEntry
    let onFixAudio: () -> Void
    let onTrash: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(FLTheme.bg3)
                    .frame(width: 112, height: 64)
                    .overlay {
                        if let img = entry.thumbnail {
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 112, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            Image(systemName: "film")
                                .foregroundColor(FLTheme.textMuted)
                        }
                    }

                if let dur = entry.info?.durationSeconds, dur > 0 {
                    Text(Formatters.duration(dur))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.black.opacity(0.75))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
            }
            .onTapGesture(count: 2) { NSWorkspace.shared.open(entry.url) }

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(FLTheme.text)
                    .lineLimit(1)
                    .help(entry.url.path)

                Text(entry.info?.metaSummary ?? entry.loadError ?? "Reading…")
                    .font(.system(size: 11))
                    .foregroundColor(FLTheme.textMuted)
                    .lineLimit(1)

                Text(entry.whenText)
                    .font(.system(size: 11))
                    .foregroundColor(FLTheme.textMuted)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Button(entry.copiedRecently ? "Copied ✓" : "Copy video") {
                        if RecorderController.copyVideoToClipboard(entry.url) {
                            entry.copiedRecently = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                entry.copiedRecently = false
                            }
                        }
                    }
                    .buttonStyle(FLGhostButtonStyle(compact: true))
                    .help("Copy video file to clipboard to paste into Slack, Discord, Finder, or Messages")

                    Button("Fix audio") { onFixAudio() }
                        .buttonStyle(FLGhostButtonStyle(compact: true))
                        .disabled(entry.info?.canFixAudio != true)

                    Button {
                        NSWorkspace.shared.open(entry.url)
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(FLIconButtonStyle(size: 24))
                    .help("Open video")

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(FLIconButtonStyle(size: 24))
                    .help("Show in Finder")
                }
                .padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(FLTheme.bg2)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(FLTheme.stroke, lineWidth: 1))
        .contextMenu {
            Button("Copy Video") { _ = RecorderController.copyVideoToClipboard(entry.url) }
            Button("Copy Path") { _ = RecorderController.copyPathToClipboard(entry.url) }
            Button("Open") { NSWorkspace.shared.open(entry.url) }
            Button("Fix Audio…") { onFixAudio() }.disabled(entry.info?.canFixAudio != true)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
            Divider()
            Button("Move to Trash", role: .destructive) { onTrash() }
        }
    }
}

/// Interactive Fix Audio window controller (capture-excluded).
@MainActor
final class FixAudioWindowController {
    private var window: NSWindow?

    func open(for url: URL, onSaved: @escaping (URL) -> Void) {
        window?.close()
        let view = FixAudioSheetView(url: url, onClose: { [weak self] in
            self?.window?.close()
            self?.window = nil
        }, onSaved: onSaved)
        let hosting = NSHostingController(rootView: view)
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.isReleasedWhenClosed = false
        w.title = "Fix Audio · Framelock"
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = NSColor(FLTheme.bg1)
        w.sharingType = .none
        w.contentViewController = hosting
        w.center()
        w.makeKeyAndOrderFront(nil)
        self.window = w
    }
}

private struct FixAudioSheetView: View {
    let url: URL
    let onClose: () -> Void
    let onSaved: (URL) -> Void

    @StateObject private var preview = RemixPreviewPlayer()
    @State private var info: MediaInfo?
    @State private var desktopGain: Double = 1.0
    @State private var micGain: Double = 1.0
    @State private var desktopMuted = false
    @State private var micMuted = false
    @State private var replaceOriginal = false
    @State private var isExporting = false
    @State private var progress: Double = 0
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(FLTheme.text)
                    .lineLimit(1)
                Text(info?.metaSummary ?? "Loading audio tracks…")
                    .font(.system(size: 12))
                    .foregroundColor(FLTheme.textMuted)
            }

            // Live playback scrub bar
            FLCard(padding: 10) {
                HStack(spacing: 10) {
                    Button {
                        preview.togglePlay()
                    } label: {
                        Image(systemName: preview.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(FLIconButtonStyle(size: 34))
                    .disabled(info == nil || isExporting)

                    Slider(
                        value: Binding(
                            get: { preview.currentTime },
                            set: { preview.seek(to: $0) }
                        ),
                        in: 0...max(0.1, preview.duration)
                    )
                    .disabled(info == nil || isExporting)

                    Text("\(Formatters.duration(preview.currentTime)) / \(Formatters.duration(preview.duration))")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(FLTheme.textDim)
                }
            }

            // Levels
            HStack {
                FLSectionHeader("Levels")
                Spacer()
                Button("Reset") {
                    desktopGain = 1.0
                    micGain = 1.0
                    desktopMuted = false
                    micMuted = false
                    pushGains()
                }
                .buttonStyle(FLGhostButtonStyle(compact: true))
            }

            VStack(spacing: 10) {
                levelRow(
                    title: info?.hasSeparateTracks == true ? "System / Game" : "Volume",
                    icon: desktopMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    muted: $desktopMuted,
                    value: $desktopGain,
                    meter: preview.desktopLevel
                )
                if info?.hasSeparateTracks == true {
                    levelRow(
                        title: "Microphone",
                        icon: micMuted ? "mic.slash.fill" : "mic.fill",
                        muted: $micMuted,
                        value: $micGain,
                        meter: preview.micLevel
                    )
                }
                FLHint("100% is as recorded. Video is copied untouched with zero quality loss.")
            }

            // Save mode
            FLSectionHeader("Save")
            Picker("", selection: $replaceOriginal) {
                Text("Save as a new file (keeps original)").tag(false)
                Text("Replace original (moves old file to Trash)").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            if isExporting {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress)
                    FLHint("Rebuilding audio mix without re-encoding video… \(Int(progress * 100))%")
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 12))
                    .foregroundColor(FLTheme.rec)
            }

            Spacer(minLength: 4)

            HStack {
                Spacer()
                Button("Cancel") {
                    preview.stop()
                    onClose()
                }
                .buttonStyle(FLGhostButtonStyle())
                .disabled(isExporting)

                Button("Save") {
                    saveRemix()
                }
                .buttonStyle(FLPrimaryButtonStyle())
                .disabled(info == nil || isExporting)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(FLTheme.bg1)
        .task {
            do {
                let loaded = try await MediaInspector.inspect(url: url)
                info = loaded
                try await preview.load(url: url, info: loaded)
                pushGains()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        .onDisappear { preview.stop() }
    }

    private func levelRow(title: String, icon: String, muted: Binding<Bool>, value: Binding<Double>, meter: Float) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundColor(FLTheme.text)
                    .frame(width: 108, alignment: .leading)
                Button {
                    muted.wrappedValue.toggle()
                    pushGains()
                } label: {
                    Image(systemName: icon)
                        .font(.system(size: 12))
                        .foregroundColor(muted.wrappedValue ? FLTheme.rec : FLTheme.textDim)
                }
                .buttonStyle(FLIconButtonStyle(size: 26))

                Slider(value: value, in: 0...3, step: 0.05)
                    .onChange(of: value.wrappedValue) { _, _ in pushGains() }

                Text("\(Int((value.wrappedValue * 100).rounded()))%")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(FLTheme.text)
                    .frame(width: 44, alignment: .trailing)
            }
            FLMeterBar(level: meter)
                .padding(.leading, 146)
                .padding(.trailing, 52)
        }
    }

    private func pushGains() {
        preview.setGains(
            desktop: desktopMuted ? 0 : Float(desktopGain),
            mic: micMuted ? 0 : Float(micGain)
        )
    }

    private func saveRemix() {
        guard let info else { return }
        preview.stop()
        isExporting = true
        errorMessage = nil
        progress = 0
        let levels = RemixLevels(
            desktop: desktopMuted ? 0 : Float(desktopGain),
            mic: micMuted ? 0 : Float(micGain)
        )
        Task {
            do {
                let savedURL = try await AudioRemixer.export(
                    input: url,
                    info: info,
                    levels: levels,
                    replaceOriginal: replaceOriginal
                ) { p in
                    Task { @MainActor in progress = p }
                }
                onSaved(savedURL)
                onClose()
            } catch {
                errorMessage = error.localizedDescription
                isExporting = false
            }
        }
    }
}
