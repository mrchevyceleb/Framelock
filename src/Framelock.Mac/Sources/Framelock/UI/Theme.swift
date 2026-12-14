import SwiftUI
import AppKit

/// Exact Framelock dark studio design tokens (matching src/Framelock/Themes/Theme.xaml).
enum FLTheme {
    static let bg0 = Color(hex: 0x0D0E12)
    static let bg1 = Color(hex: 0x14161C)
    static let bg2 = Color(hex: 0x1B1E26)
    static let bg3 = Color(hex: 0x252A35)
    static let bg4 = Color(hex: 0x2F3542)
    static let stroke = Color(hex: 0x2A2F3B)
    static let text = Color(hex: 0xE9EBF1)
    static let textDim = Color(hex: 0xA0A7B8)
    static let textMuted = Color(hex: 0x6C7386)
    static let accent = Color(hex: 0x5B8CFF)
    static let accentHover = Color(hex: 0x7AA2FF)
    static let rec = Color(hex: 0xFF3B4E)
    static let recHover = Color(hex: 0xFF5A6A)
    static let good = Color(hex: 0x34D399)
    static let warn = Color(hex: 0xFBBF24)

    static let nsBg1 = NSColor(srgbRed: 0x14/255.0, green: 0x16/255.0, blue: 0x1C/255.0, alpha: 0.94)
    static let nsBg2 = NSColor(srgbRed: 0x1B/255.0, green: 0x1E/255.0, blue: 0x26/255.0, alpha: 1.0)
    static let nsStroke = NSColor(srgbRed: 0x2A/255.0, green: 0x2F/255.0, blue: 0x3B/255.0, alpha: 1.0)
    static let nsAccent = NSColor(srgbRed: 0x5B/255.0, green: 0x8C/255.0, blue: 0xFF/255.0, alpha: 1.0)
    static let nsRec = NSColor(srgbRed: 0xFF/255.0, green: 0x3B/255.0, blue: 0x4E/255.0, alpha: 1.0)
    static let nsGood = NSColor(srgbRed: 0x34/255.0, green: 0xD3/255.0, blue: 0x99/255.0, alpha: 1.0)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: opacity
        )
    }
}

struct FramelockLogoMark: View {
    var size: CGFloat = 22
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .stroke(FLTheme.accent, lineWidth: max(1.8, size * 0.095))
                .frame(width: size, height: size)
            Circle()
                .fill(FLTheme.rec)
                .frame(width: size * 0.38, height: size * 0.38)
        }
    }
}

struct FLCard<Content: View>: View {
    var padding: CGFloat = 14
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(padding)
            .background(FLTheme.bg1)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(FLTheme.stroke, lineWidth: 1)
            )
    }
}

struct FLSectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.6)
            .foregroundColor(FLTheme.textMuted)
    }
}

struct FLFieldLabel: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(FLTheme.textDim)
    }
}

struct FLHint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundColor(FLTheme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Crisp green → amber → red logarithmic audio level meter matching Windows Framelock.
struct FLMeterBar: View {
    let level: Float // linear 0..1

    private var normalized: CGFloat {
        guard level > 0.0005 else { return 0 }
        let db = 20.0 * log10(Double(level))
        return CGFloat(max(0, min(1, (db + 54.0) / 54.0)))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(FLTheme.bg3)
                LinearGradient(
                    stops: [
                        .init(color: FLTheme.good, location: 0),
                        .init(color: FLTheme.warn, location: 0.75),
                        .init(color: FLTheme.rec, location: 1.0)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .mask(
                    HStack(spacing: 0) {
                        Capsule().frame(width: max(0, geo.size.width * normalized))
                        Spacer(minLength: 0)
                    }
                )
            }
        }
        .frame(height: 6)
    }
}

struct FLGhostButtonStyle: ButtonStyle {
    var compact: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .medium))
            .foregroundColor(FLTheme.text)
            .padding(.horizontal, compact ? 10 : 14)
            .padding(.vertical, compact ? 5 : 7)
            .background(configuration.isPressed ? FLTheme.bg4 : FLTheme.bg2)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(FLTheme.stroke, lineWidth: 1)
            )
    }
}

struct FLPrimaryButtonStyle: ButtonStyle {
    var compact: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, compact ? 11 : 15)
            .padding(.vertical, compact ? 5 : 8)
            .background(configuration.isPressed ? FLTheme.accent.opacity(0.85) : FLTheme.accent)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

struct FLIconButtonStyle: ButtonStyle {
    var size: CGFloat = 34
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size, height: size)
            .background(configuration.isPressed ? FLTheme.bg4 : FLTheme.bg2.opacity(0.75))
            .foregroundColor(FLTheme.text)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(FLTheme.stroke.opacity(0.7), lineWidth: 1)
            )
    }
}

/// Interactive global hotkey recorder box: click to capture keys, Backspace/Delete clears.
struct HotkeyRecorderField: NSViewRepresentable {
    @Binding var hotkey: String

    func makeNSView(context: Context) -> HotkeyCaptureNSView {
        let view = HotkeyCaptureNSView()
        view.currentHotkey = hotkey
        view.onHotkeyChanged = { newVal in
            hotkey = newVal
        }
        return view
    }

    func updateNSView(_ nsView: HotkeyCaptureNSView, context: Context) {
        if nsView.currentHotkey != hotkey {
            nsView.currentHotkey = hotkey
            nsView.needsDisplay = true
        }
    }
}

final class HotkeyCaptureNSView: NSView {
    var currentHotkey: String = "" { didSet { needsDisplay = true } }
    var onHotkeyChanged: ((String) -> Void)?
    private var isCapturing = false { didSet { needsDisplay = true } }

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 155, height: 28) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        isCapturing = true
    }

    override func resignFirstResponder() -> Bool {
        isCapturing = false
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isCapturing else { super.keyDown(with: event); return }
        // Escape cancels editing
        if event.keyCode == 53 {
            isCapturing = false
            window?.makeFirstResponder(nil)
            return
        }
        // Backspace / Forward Delete clears hotkey
        if event.keyCode == 51 || event.keyCode == 117 {
            currentHotkey = ""
            onHotkeyChanged?("")
            isCapturing = false
            window?.makeFirstResponder(nil)
            return
        }
        let mods = event.modifierFlags.intersection([.control, .option, .shift, .command])
        // Require at least one modifier (or an F-key) so normal typing isn't swallowed globally.
        let isFunctionKey = (event.keyCode >= 96 && event.keyCode <= 122)
        guard (!mods.isEmpty || isFunctionKey),
              let formatted = ParsedHotkey.format(keyCode: event.keyCode, flags: mods) else {
            return
        }
        currentHotkey = formatted
        onHotkeyChanged?(formatted)
        isCapturing = false
        window?.makeFirstResponder(nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        FLTheme.nsBg2.setFill()
        path.fill()
        (isCapturing ? FLTheme.nsAccent : FLTheme.nsStroke).setStroke()
        path.lineWidth = isCapturing ? 1.5 : 1.0
        path.stroke()

        let text = isCapturing ? "Press keys…" : (currentHotkey.isEmpty ? "Not set" : currentHotkey)
        let color: NSColor = isCapturing ? FLTheme.nsAccent : (currentHotkey.isEmpty ? .secondaryLabelColor : .white)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: color
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        str.draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: (bounds.height - sz.height) / 2))
    }
}
