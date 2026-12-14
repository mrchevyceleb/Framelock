import Foundation
import CoreGraphics

enum Formatters {
    static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func chapterTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    static func bytes(_ count: Int64) -> String {
        if count < 1024 { return "\(count) B" }
        let kb = Double(count) / 1024.0
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }

    static func sanitizeFileName(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\*?\"<>|\n\r\t")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Recording" : cleaned
    }

    static func buildOutputURL(
        folder: String,
        template: String,
        sourceName: String,
        width: Int,
        height: Int,
        fps: Int,
        ext: String
    ) -> URL {
        let now = Date()
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let tf = DateFormatter()
        tf.dateFormat = "HH-mm-ss"

        let expanded = template
            .replacingOccurrences(of: "{source}", with: sourceName)
            .replacingOccurrences(of: "{date}", with: df.string(from: now))
            .replacingOccurrences(of: "{time}", with: tf.string(from: now))
            .replacingOccurrences(of: "{res}", with: "\(width)x\(height)")
            .replacingOccurrences(of: "{fps}", with: "\(fps)fps")

        let baseName = sanitizeFileName(expanded)
        let dir = URL(fileURLWithPath: folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var candidate = dir.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path)
            || FileManager.default.fileExists(atPath: AudioCompanion.path(for: candidate).path)
            || FileManager.default.fileExists(atPath: AudioCompanion.recordingPath(for: candidate).path) {
            candidate = dir.appendingPathComponent("\(baseName) (\(suffix)).\(ext)")
            suffix += 1
        }
        return candidate
    }

    static func youtubeChaptersText(markers: [ChapterMarker]) -> String {
        var list = markers.sorted { $0.timeSeconds < $1.timeSeconds }
        if list.isEmpty || list[0].timeSeconds > 0.5 {
            list.insert(ChapterMarker(timeSeconds: 0, label: "Start"), at: 0)
        }
        return list.map { "\(chapterTimestamp($0.timeSeconds)) \($0.label)" }.joined(separator: "\n") + "\n"
    }

    static func parseHexColor(_ hex: String) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let s = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var val: UInt64 = 0
        Scanner(string: s).scanHexInt64(&val)
        switch s.count {
        case 6:
            return (
                CGFloat((val >> 16) & 0xFF) / 255.0,
                CGFloat((val >> 8) & 0xFF) / 255.0,
                CGFloat(val & 0xFF) / 255.0,
                1.0
            )
        case 8:
            return (
                CGFloat((val >> 24) & 0xFF) / 255.0,
                CGFloat((val >> 16) & 0xFF) / 255.0,
                CGFloat((val >> 8) & 0xFF) / 255.0,
                CGFloat(val & 0xFF) / 255.0
            )
        default:
            return (0, 0, 0, 1)
        }
    }
}
