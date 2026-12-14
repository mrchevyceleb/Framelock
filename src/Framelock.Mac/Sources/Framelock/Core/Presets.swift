import Foundation

struct ResolutionPreset: Identifiable, Hashable {
    var id: String { "\(name)-\(width)x\(height)" }
    let name: String
    let width: Int
    let height: Int
    let aspect: String

    var isSource: Bool { width == 0 }
    var isCustom: Bool { width < 0 }
    var label: String {
        if isSource || isCustom { return name }
        return "\(name) — \(width)×\(height)"
    }
}

struct QuickPreset: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let description: String
    let width: Int
    let height: Int
    let fps: Int
    let quality: Int
}

struct ExactRegionPreset: Identifiable, Hashable {
    var id: String { label }
    let label: String
    let width: Int
    let height: Int

    var chipLabel: String { "\(label) · \(width)×\(height)" }
}

enum Presets {
    static let resolutions: [ResolutionPreset] = [
        ResolutionPreset(name: "Match source (no scaling)", width: 0, height: 0, aspect: ""),
        ResolutionPreset(name: "4K UHD", width: 3840, height: 2160, aspect: "16:9"),
        ResolutionPreset(name: "1440p QHD", width: 2560, height: 1440, aspect: "16:9"),
        ResolutionPreset(name: "1080p Full HD", width: 1920, height: 1080, aspect: "16:9"),
        ResolutionPreset(name: "720p HD", width: 1280, height: 720, aspect: "16:9"),
        ResolutionPreset(name: "5K", width: 5120, height: 2880, aspect: "16:9"),
        ResolutionPreset(name: "Ultrawide 1440p", width: 3440, height: 1440, aspect: "21:9"),
        ResolutionPreset(name: "Ultrawide 1080p", width: 2560, height: 1080, aspect: "21:9"),
        ResolutionPreset(name: "Super ultrawide", width: 5120, height: 1440, aspect: "32:9"),
        ResolutionPreset(name: "Vertical 1080 (Shorts / TikTok)", width: 1080, height: 1920, aspect: "9:16"),
        ResolutionPreset(name: "Vertical 4K", width: 2160, height: 3840, aspect: "9:16"),
        ResolutionPreset(name: "Square 1080", width: 1080, height: 1080, aspect: "1:1"),
        ResolutionPreset(name: "Classic 4:3 1440", width: 1920, height: 1440, aspect: "4:3"),
        ResolutionPreset(name: "Custom…", width: -1, height: -1, aspect: "")
    ]

    static let exactRegions: [ExactRegionPreset] = [
        ExactRegionPreset(label: "4K", width: 3840, height: 2160),
        ExactRegionPreset(label: "1440p", width: 2560, height: 1440),
        ExactRegionPreset(label: "1080p", width: 1920, height: 1080),
        ExactRegionPreset(label: "720p", width: 1280, height: 720),
        ExactRegionPreset(label: "Shorts", width: 1080, height: 1920)
    ]

    static let frameRates: [Int] = [24, 25, 30, 48, 50, 60, 90, 100, 120]

    static let quick: [QuickPreset] = [
        QuickPreset(name: "YouTube 4K · 60", description: "3840×2160, 60 fps, very high quality", width: 3840, height: 2160, fps: 60, quality: 20),
        QuickPreset(name: "YouTube 4K · 120", description: "3840×2160, 120 fps for smooth motion", width: 3840, height: 2160, fps: 120, quality: 21),
        QuickPreset(name: "YouTube 1440p · 120", description: "2560×1440, 120 fps", width: 2560, height: 1440, fps: 120, quality: 20),
        QuickPreset(name: "YouTube 1080p · 60", description: "1920×1080, 60 fps, small files", width: 1920, height: 1080, fps: 60, quality: 20),
        QuickPreset(name: "Shorts / TikTok", description: "1080×1920 vertical, 60 fps", width: 1080, height: 1920, fps: 60, quality: 20)
    ]

    static let audioBitrates: [Int] = [128, 160, 192, 256, 320]
    static let countdowns: [Int] = [0, 3, 5, 10]
    static let keyframeChoices: [Int] = [1, 2, 3, 4, 5]
    static let webcamResolutions: [(label: String, w: Int, h: Int)] = [
        ("1080p (1920×1080)", 1920, 1080),
        ("720p (1280×720)", 1280, 720),
        ("4K (3840×2160)", 3840, 2160),
        ("480p (640×480)", 640, 480)
    ]

    /// YouTube's recommended upload bitrates with ~1.5x headroom for a master recording.
    static func suggestedBitrateMbps(width: Int, height: Int, fps: Int) -> Int {
        let pixels = Double(width) * Double(height)
        let baseMbps: Double
        if pixels >= 7680 * 4320 * 0.9 {
            baseMbps = 120
        } else if pixels >= 3840 * 2160 * 0.9 {
            baseMbps = 53
        } else if pixels >= 2560 * 1440 * 0.9 {
            baseMbps = 24
        } else if pixels >= 1920 * 1080 * 0.9 {
            baseMbps = 12
        } else {
            baseMbps = 7.5
        }
        let fpsFactor = fps <= 30 ? 0.66 : (fps <= 60 ? 1.0 : Double(fps) / 60.0 * 0.8)
        return max(5, Int((baseMbps * fpsFactor * 1.5).rounded()))
    }

    static func qualityLabel(_ q: Int) -> String {
        switch q {
        case ...14: return "Near-lossless (huge files)"
        case ...18: return "Visually lossless"
        case ...22: return "Very high"
        case ...26: return "High"
        case ...30: return "Good"
        default: return "Small files"
        }
    }

    /// Maps Framelock's CRF-style quality (12=best .. 34=smallest) to VideoToolbox normalized quality (0.0..1.0).
    static func videoToolboxQuality(from crf: Int) -> Float {
        let clamped = Float(min(max(crf, 12), 34))
        // 12 -> 0.94, 20 -> 0.76, 34 -> 0.44
        return max(0.35, min(0.95, 0.94 - (clamped - 12.0) * (0.50 / 22.0)))
    }
}
