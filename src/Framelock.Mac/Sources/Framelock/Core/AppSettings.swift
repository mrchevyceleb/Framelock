import Foundation
import Combine

enum SourceKind: String, Codable, CaseIterable, Identifiable {
    case display = "Display"
    case window = "Window"
    case region = "Region"
    case webcam = "Webcam"
    var id: String { rawValue }
}

enum ScaleMode: String, Codable, CaseIterable, Identifiable {
    case fit = "Fit"
    case fill = "Fill"
    case stretch = "Stretch"
    var id: String { rawValue }
}

enum VideoCodecChoice: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case hevc = "hevc"
    case h264 = "h264"
    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto (HEVC Hardware)"
        case .hevc: return "HEVC / H.265 (Apple VideoToolbox)"
        case .h264: return "H.264 / AVC (Apple VideoToolbox)"
        }
    }

    var shortLabel: String {
        switch self {
        case .auto, .hevc: return "HEVC Hardware"
        case .h264: return "H.264 Hardware"
        }
    }
}

enum RateControlMode: String, Codable, CaseIterable, Identifiable {
    case constantQuality = "Quality"
    case vbr = "VBR"
    var id: String { rawValue }
}

enum ContainerFormat: String, Codable, CaseIterable, Identifiable {
    case mp4 = "MP4"
    case mov = "MOV"
    var id: String { rawValue }
    var fileExtension: String { rawValue.lowercased() }
}

enum DesktopAudioMode: String, Codable, CaseIterable, Identifiable {
    case allSystem = "AllSystem"
    case capturedApp = "CapturedApp"
    var id: String { rawValue }

    var label: String {
        switch self {
        case .allSystem: return "Everything you hear"
        case .capturedApp: return "Only the recorded window's app"
        }
    }
}

enum OverlayKind: String, Codable, CaseIterable {
    case webcam = "Webcam"
    case text = "Text"
    case image = "Image"
}

enum OverlayAnchor: String, Codable, CaseIterable {
    case custom, topLeft, topCenter, topRight, middleLeft, center, middleRight, bottomLeft, bottomCenter, bottomRight
}

struct OverlayItem: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String = "Overlay"
    var kind: OverlayKind = .text
    var visible: Bool = true
    var imagePath: String?
    var text: String = "@framelock"
    var textColorHex: String = "#FFFFFF"
    var outlineColorHex: String = "#000000"
    var shadow: Bool = true
    var x: Double = 0.025
    var y: Double = 0.03
    var width: Double = 0.22
    var anchor: OverlayAnchor = .bottomRight
    var margin: Double = 0.025
    var opacity: Double = 1.0
    var roundedCorners: Bool = true
}

struct ChapterMarker: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var timeSeconds: Double
    var label: String
}

struct AppSettingsData: Codable, Equatable {
    // Source
    var sourceKind: SourceKind = .display
    var displayID: UInt32 = 0
    var windowID: UInt32 = 0
    var windowTitle: String = ""
    var windowAppName: String = ""
    var regionDisplayID: UInt32 = 0
    var regionX: Int = 0
    var regionY: Int = 0
    var regionWidth: Int = 1920
    var regionHeight: Int = 1080
    var captureCursor: Bool = true

    // Webcam
    var webcamDeviceID: String? = nil
    var webcamWidth: Int = 1280
    var webcamHeight: Int = 720
    var webcamFps: Int = 30
    var webcamMirror: Bool = false

    // Output
    var useSourceResolution: Bool = false
    var outputWidth: Int = 3840
    var outputHeight: Int = 2160
    var scaleMode: ScaleMode = .fit
    var backgroundColorHex: String = "#000000"
    var fps: Int = 60

    // Encoder
    var videoCodec: VideoCodecChoice = .auto
    var rateControl: RateControlMode = .constantQuality
    var quality: Int = 20
    var bitrateMbps: Int = 60
    var keyframeSeconds: Int = 2
    var container: ContainerFormat = .mp4
    var crashSafe: Bool = true

    // Audio
    var desktopAudioEnabled: Bool = true
    var desktopAudioMode: DesktopAudioMode = .allSystem
    var desktopVolume: Double = 1.0
    var desktopMuted: Bool = false

    var micEnabled: Bool = true
    var micDeviceID: String? = nil
    var micDeviceName: String? = nil
    var micVolume: Double = 1.0
    var micMuted: Bool = false
    var micNoiseGate: Bool = false
    var micGateDb: Double = -45
    var micSyncOffsetMs: Int = 0

    var separateAudioTracks: Bool = true
    var audioBitrateKbps: Int = 256

    // Overlays
    var overlays: [OverlayItem] = []

    // Hotkeys (macOS style: Ctrl+Opt+F9 etc.)
    var hotkeyRecord: String = "Ctrl+Opt+F9"
    var hotkeyPause: String = "Ctrl+Opt+F8"
    var hotkeyMarker: String = "Ctrl+Opt+F12"
    var hotkeyScreenshot: String = "Ctrl+Opt+F11"
    var hotkeyMicMute: String = "Ctrl+Opt+F7"

    // General
    var outputFolder: String = Paths.defaultOutputFolder
    var fileNameTemplate: String = "{source} {date} {time}"
    var countdownSeconds: Int = 3
    var showHud: Bool = true
    var showRegionBorder: Bool = true
    var hideAppFromCapture: Bool = true
    var minimizeWhileRecording: Bool = false
    var closeToMenuBar: Bool = true
    var previewWhileRecording: Bool = true
    var saveMarkers: Bool = true
}

@MainActor
final class SettingsStore: ObservableObject {
    @Published var data: AppSettingsData {
        didSet {
            guard persistEnabled, data != oldValue else { return }
            scheduleSave()
        }
    }

    private let url: URL
    private let persistEnabled: Bool
    private var saveWorkItem: DispatchWorkItem?

    init(url: URL = Paths.settingsFile, initial: AppSettingsData? = nil, persist: Bool = true) {
        self.url = url
        self.persistEnabled = persist
        if let initial {
            self.data = initial
        } else if let raw = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode(AppSettingsData.self, from: raw) {
            self.data = decoded
        } else {
            self.data = AppSettingsData()
        }
        if self.data.outputFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.data.outputFolder = Paths.defaultOutputFolder
        }
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let snapshot = data
        let targetURL = url
        let work = DispatchWorkItem {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let bytes = try? enc.encode(snapshot) else { return }
            let tmp = targetURL.appendingPathExtension("tmp")
            do {
                try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: tmp, options: .atomic)
                _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: tmp)
            } catch {
                try? bytes.write(to: targetURL, options: .atomic)
            }
        }
        saveWorkItem = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func saveNow() {
        guard persistEnabled else { return }
        saveWorkItem?.cancel()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let bytes = try? enc.encode(data) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? bytes.write(to: url, options: .atomic)
    }
}
