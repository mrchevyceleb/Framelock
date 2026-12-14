import Foundation
import AppKit
import CoreGraphics

/// Exact physical pixel + point geometry for one connected macOS display.
struct DisplayDescriptor: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
    let isMain: Bool
    /// Top-left origin bounds in global CoreGraphics point coordinates.
    let cgBounds: CGRect
    /// Bottom-left origin frame in AppKit NSScreen coordinates.
    let nsFrame: CGRect
    /// Native physical backing pixel dimensions (e.g. 5120x1440 on Odyssey G9, 3840x2160 on 4K).
    let pixelWidth: Int
    let pixelHeight: Int
    /// Ratio of physical backing pixels to display points (1.0 on non-HiDPI, 2.0 on Retina).
    let pixelScale: Double
    let refreshRate: Double

    var label: String {
        let primary = isMain ? " · Primary" : ""
        let hz = refreshRate > 0 ? " · \(Int(refreshRate.rounded())) Hz" : ""
        return "\(name) (\(pixelWidth)×\(pixelHeight)\(hz)\(primary))"
    }

    /// Converts a physical pixel rectangle (display-local, top-left origin) into display-local points for ScreenCaptureKit `sourceRect`.
    func pointsRect(fromPhysicalPixelRect px: CGRect) -> CGRect {
        let scale = max(pixelScale, 1.0)
        return CGRect(
            x: px.origin.x / scale,
            y: px.origin.y / scale,
            width: px.size.width / scale,
            height: px.size.height / scale
        )
    }

    static func enumerateAll() -> [DisplayDescriptor] {
        var result: [DisplayDescriptor] = []
        let mainID = CGMainDisplayID()
        let screens = NSScreen.screens
        for (idx, screen) in screens.enumerated() {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let did = CGDirectDisplayID(num.uint32Value)
            let cgBounds = CGDisplayBounds(did)
            let mode = CGDisplayCopyDisplayMode(did)
            let backingScale = Double(screen.backingScaleFactor)
            let pxW = mode?.pixelWidth ?? Int((cgBounds.width * backingScale).rounded())
            let pxH = mode?.pixelHeight ?? Int((cgBounds.height * backingScale).rounded())
            let scale = cgBounds.width > 0 ? Double(pxW) / Double(cgBounds.width) : backingScale
            let hz = mode?.refreshRate ?? 60.0
            let name = screen.localizedName.isEmpty ? "Display \(idx + 1)" : screen.localizedName
            result.append(DisplayDescriptor(
                id: did,
                name: name,
                isMain: did == mainID,
                cgBounds: cgBounds,
                nsFrame: screen.frame,
                pixelWidth: max(2, pxW),
                pixelHeight: max(2, pxH),
                pixelScale: max(1.0, scale),
                refreshRate: hz > 0 ? hz : 60.0
            ))
        }
        return result.sorted { a, b in
            if a.isMain != b.isMain { return a.isMain }
            return a.cgBounds.minX < b.cgBounds.minX
        }
    }

    static func find(_ id: UInt32, in displays: [DisplayDescriptor]? = nil) -> DisplayDescriptor? {
        let all = displays ?? enumerateAll()
        if id != 0, let found = all.first(where: { $0.id == id }) { return found }
        return all.first(where: { $0.isMain }) ?? all.first
    }
}

struct WindowDescriptor: Identifiable, Hashable {
    let id: CGWindowID
    let ownerPID: pid_t
    let appName: String
    let title: String
    /// Top-left origin global CG point frame.
    let frame: CGRect

    var displayTitle: String {
        if title.isEmpty { return appName }
        return "\(title) — \(appName)"
    }

    var sizeLabel: String {
        "\(Int(frame.width.rounded()))×\(Int(frame.height.rounded()))"
    }

    /// Lightweight window list via CoreGraphics (used for region hover snap without triggering extra prompts).
    static func visibleWindows(excludingPID: pid_t = getpid()) -> [WindowDescriptor] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var out: [WindowDescriptor] = []
        for entry in list {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let wid = entry[kCGWindowNumber as String] as? UInt32,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  pid != excludingPID,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 64, rect.height >= 64
            else { continue }
            let owner = (entry[kCGWindowOwnerName as String] as? String) ?? "App"
            let name = (entry[kCGWindowName as String] as? String) ?? ""
            if owner == "Window Server" || owner == "Control Center" || owner == "Dock" { continue }
            out.append(WindowDescriptor(id: wid, ownerPID: pid, appName: owner, title: name, frame: rect))
        }
        return out
    }
}
