import AppKit
import CoreGraphics

struct RegionPickResult {
    let displayID: CGDirectDisplayID
    /// Display-local physical pixels (top-left origin).
    let physicalRect: CGRect
    /// True when the user selected an exact-pixel preset (4K, 1440p, 1080p, 720p, Shorts).
    let exactSize: Bool
}

/// Multi-monitor full-screen exact-pixel region picker (mirrors Windows RegionSelectorWindow).
/// Supports Free/Aspect shapes + exact-pixel 4K / 1440p / 1080p / 720p / Shorts presets,
/// window hover-snap, drag to move, corner resize, arrow-key 1px/10px nudge, Enter/Esc.
@MainActor
final class RegionPickerSession {
    struct AspectOption {
        let label: String
        let ratio: Double?
        let exactW: Int
        let exactH: Int
        var isExact: Bool { exactW > 0 && exactH > 0 }
    }

    private static var activeSession: RegionPickerSession?
    private var windows: [RegionOverlayWindow] = []
    private var completion: ((RegionPickResult?) -> Void)?
    let options: [AspectOption]
    var selectedOptionIndex: Int
    let topWindows: [WindowDescriptor]
    private var finished = false

    static func pick(
        outputSize: (Int, Int)?,
        lastDisplayID: CGDirectDisplayID,
        lastPhysicalRect: CGRect?,
        completion: @escaping (RegionPickResult?) -> Void
    ) {
        activeSession?.finish(nil)
        let displays = DisplayDescriptor.enumerateAll()
        guard !displays.isEmpty else { completion(nil); return }
        let session = RegionPickerSession(displays: displays, outputSize: outputSize, completion: completion)
        activeSession = session
        session.present(displays: displays, lastDisplayID: lastDisplayID, lastPhysicalRect: lastPhysicalRect)
    }

    private init(displays: [DisplayDescriptor], outputSize: (Int, Int)?, completion: @escaping (RegionPickResult?) -> Void) {
        self.completion = completion
        self.topWindows = WindowDescriptor.visibleWindows()

        var opts: [AspectOption] = [
            AspectOption(label: "Free", ratio: nil, exactW: 0, exactH: 0),
            AspectOption(label: "16:9", ratio: 16.0 / 9.0, exactW: 0, exactH: 0),
            AspectOption(label: "9:16", ratio: 9.0 / 16.0, exactW: 0, exactH: 0),
            AspectOption(label: "4:3", ratio: 4.0 / 3.0, exactW: 0, exactH: 0),
            AspectOption(label: "1:1", ratio: 1.0, exactW: 0, exactH: 0),
            AspectOption(label: "21:9", ratio: 21.0 / 9.0, exactW: 0, exactH: 0)
        ]
        for ex in Presets.exactRegions {
            opts.append(AspectOption(label: ex.chipLabel, ratio: Double(ex.width) / Double(ex.height), exactW: ex.width, exactH: ex.height))
        }
        self.options = opts

        // Default to the exact output size if a monitor can hold it 1:1; otherwise pick the largest fitting
        // exact 16:9 preset (e.g. 1440p 2560×1440 on a 5120×1440 ultrawide) for instant zero-scaling capture.
        if let (ow, oh) = outputSize,
           let idx = opts.firstIndex(where: { $0.exactW == ow && $0.exactH == oh && displays.contains(where: { d in ow <= d.pixelWidth && oh <= d.pixelHeight }) }) {
            self.selectedOptionIndex = idx
        } else if let idx = opts.firstIndex(where: { opt in
            opt.isExact && opt.exactW > opt.exactH && displays.contains(where: { d in opt.exactW <= d.pixelWidth && opt.exactH <= d.pixelHeight })
        }) {
            self.selectedOptionIndex = idx
        } else {
            self.selectedOptionIndex = 0
        }
    }

    var currentOption: AspectOption { options[selectedOptionIndex] }

    private func present(displays: [DisplayDescriptor], lastDisplayID: CGDirectDisplayID, lastPhysicalRect: CGRect?) {
        let opt = currentOption
        for d in displays {
            var initial: CGRect? = nil
            if d.id == lastDisplayID, let r = lastPhysicalRect,
               r.minX >= 0, r.minY >= 0, r.width >= 32, r.height >= 32,
               r.maxX <= CGFloat(d.pixelWidth), r.maxY <= CGFloat(d.pixelHeight) {
                initial = r
            }
            if let initR = initial, opt.isExact, (Int(initR.width) != opt.exactW || Int(initR.height) != opt.exactH) {
                if opt.exactW <= d.pixelWidth && opt.exactH <= d.pixelHeight {
                    initial = clampExact(cx: initR.midX, cy: initR.midY, w: opt.exactW, h: opt.exactH, display: d)
                } else {
                    initial = nil
                }
            }
            let win = RegionOverlayWindow(session: self, display: d, initialSelection: initial)
            windows.append(win)
            win.makeKeyAndOrderFront(nil)
        }

        // If exact size selected and no restored box, center a ready-to-drag exact box on a monitor that fits it.
        if opt.isExact && windows.allSatisfy({ $0.canvasView.selectionPx == nil }) {
            if let host = windows.first(where: { opt.exactW <= $0.display.pixelWidth && opt.exactH <= $0.display.pixelHeight }) {
                let cx = CGFloat(host.display.pixelWidth) / 2
                let cy = CGFloat(host.display.pixelHeight) / 2
                host.canvasView.selectionPx = clampExact(cx: cx, cy: cy, w: opt.exactW, h: opt.exactH, display: host.display)
                host.canvasView.needsDisplay = true
                host.makeKeyAndOrderFront(nil)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    fileprivate func selectOption(_ index: Int, initiator: RegionOverlayWindow) {
        selectedOptionIndex = index
        let opt = currentOption
        for w in windows {
            w.canvasView.updateToolbarSelection()
            if w !== initiator {
                w.canvasView.selectionPx = nil
                w.canvasView.needsDisplay = true
            }
        }
        if opt.isExact && opt.exactW <= initiator.display.pixelWidth && opt.exactH <= initiator.display.pixelHeight {
            let existing = initiator.canvasView.selectionPx
            let cx = existing?.midX ?? (CGFloat(initiator.display.pixelWidth) / 2)
            let cy = existing?.midY ?? (CGFloat(initiator.display.pixelHeight) / 2)
            initiator.canvasView.selectionPx = clampExact(cx: cx, cy: cy, w: opt.exactW, h: opt.exactH, display: initiator.display)
        } else if let ratio = opt.ratio, let s = initiator.canvasView.selectionPx {
            let area = Double(s.width * s.height)
            var w = sqrt(area * ratio)
            var h = w / ratio
            if w > Double(initiator.display.pixelWidth) { w = Double(initiator.display.pixelWidth); h = w / ratio }
            if h > Double(initiator.display.pixelHeight) { h = Double(initiator.display.pixelHeight); w = h * ratio }
            initiator.canvasView.selectionPx = clampExact(cx: s.midX, cy: s.midY, w: Int(w) & ~1, h: Int(h) & ~1, display: initiator.display)
        }
        initiator.canvasView.needsDisplay = true
        initiator.makeKeyAndOrderFront(nil)
    }

    fileprivate func clearSelectionsExcept(_ keep: RegionOverlayWindow) {
        for w in windows where w !== keep {
            w.canvasView.selectionPx = nil
            w.canvasView.needsDisplay = true
        }
    }

    func finish(_ result: RegionPickResult?) {
        guard !finished else { return }
        finished = true
        let cb = completion
        completion = nil
        for w in windows {
            w.orderOut(nil)
            w.close()
        }
        windows.removeAll()
        if RegionPickerSession.activeSession === self {
            RegionPickerSession.activeSession = nil
        }
        cb?(result)
    }

    func clampExact(cx: CGFloat, cy: CGFloat, w: Int, h: Int, display: DisplayDescriptor) -> CGRect {
        let cw = min(max(32, w & ~1), display.pixelWidth & ~1)
        let ch = min(max(32, h & ~1), display.pixelHeight & ~1)
        let x = max(0, min(display.pixelWidth - cw, Int((cx - CGFloat(cw) / 2).rounded())))
        let y = max(0, min(display.pixelHeight - ch, Int((cy - CGFloat(ch) / 2).rounded())))
        return CGRect(x: x, y: y, width: cw, height: ch)
    }
}

private final class RegionOverlayWindow: NSWindow {
    let display: DisplayDescriptor
    let canvasView: RegionCanvasView

    init(session: RegionPickerSession, display: DisplayDescriptor, initialSelection: CGRect?) {
        self.display = display
        self.canvasView = RegionCanvasView(session: session, display: display, initialSelection: initialSelection)
        super.init(
            contentRect: display.nsFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.level = .screenSaver
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.sharingType = .none // Never captured!
        self.acceptsMouseMovedEvents = true
        self.contentView = canvasView
        self.canvasView.hostWindow = self
        self.setFrame(display.nsFrame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class RegionCanvasView: NSView {
    private enum DragMode { case none, drawing, moving, resizing }

    unowned let session: RegionPickerSession
    let display: DisplayDescriptor
    weak var hostWindow: RegionOverlayWindow?

    var selectionPx: CGRect? // display-local physical pixels (top-left origin)
    private var hoverPx: CGRect?
    private var cursorPt: NSPoint?
    private var mode: DragMode = .none
    private var startPx: CGPoint = .zero
    private var anchorPx: CGPoint = .zero
    private var startSel: CGRect = .zero
    private var moved = false

    private var toolbarBox: NSView?
    private var optionButtons: [NSButton] = []
    private let actionsContainer = NSView()
    private let confirmButton = NSButton(title: "Record this area", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    override var isFlipped: Bool { true } // Top-left origin matches physical display pixels!
    override var acceptsFirstResponder: Bool { true }

    init(session: RegionPickerSession, display: DisplayDescriptor, initialSelection: CGRect?) {
        self.session = session
        self.display = display
        self.selectionPx = initialSelection
        super.init(frame: CGRect(origin: .zero, size: display.nsFrame.size))
        setupToolbar()
        setupActionButtons()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupToolbar() {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(srgbRed: 0.086, green: 0.094, blue: 0.114, alpha: 0.94).cgColor
        box.layer?.borderColor = FLTheme.nsStroke.cgColor
        box.layer?.borderWidth = 1
        box.layer?.cornerRadius = 12

        let shapeRow = NSStackView()
        shapeRow.orientation = .horizontal
        shapeRow.spacing = 4

        let exactRow = NSStackView()
        exactRow.orientation = .horizontal
        exactRow.spacing = 4

        optionButtons.removeAll()
        for (i, opt) in session.options.enumerated() {
            let fits = !opt.isExact || (opt.exactW <= display.pixelWidth && opt.exactH <= display.pixelHeight)
            let btn = NSButton(title: opt.label, target: self, action: #selector(optionClicked(_:)))
            btn.tag = i
            btn.isBordered = false
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 6
            btn.font = .systemFont(ofSize: 12, weight: .medium)
            btn.isEnabled = fits
            btn.toolTip = fits
                ? (opt.isExact ? "Exactly \(opt.exactW)×\(opt.exactH) pixels (1:1, zero scaling)" : "Lock aspect to \(opt.label)")
                : "\(opt.exactW)×\(opt.exactH) is larger than this display (\(display.pixelWidth)×\(display.pixelHeight))"
            optionButtons.append(btn)
            if opt.isExact { exactRow.addArrangedSubview(btn) } else { shapeRow.addArrangedSubview(btn) }
        }

        let makeRow = { (title: String, stack: NSStackView) -> NSStackView in
            let lbl = NSTextField(labelWithString: title)
            lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
            lbl.textColor = .secondaryLabelColor
            lbl.alignment = .right
            lbl.translatesAutoresizingMaskIntoConstraints = false
            lbl.widthAnchor.constraint(equalToConstant: 74).isActive = true
            let row = NSStackView(views: [lbl, stack])
            row.orientation = .horizontal
            row.spacing = 8
            return row
        }

        let hint = NSTextField(labelWithString: "Drag to select · click a window to snap · drag box to move · Arrows nudge (Shift = 10 px) · Enter confirms · Esc cancels")
        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center

        let vStack = NSStackView(views: [makeRow("Shape", shapeRow), makeRow("Exact pixels", exactRow), hint])
        vStack.orientation = .vertical
        vStack.alignment = .centerX
        vStack.spacing = 7
        vStack.translatesAutoresizingMaskIntoConstraints = false

        box.addSubview(vStack)
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        self.toolbarBox = box
        NSLayoutConstraint.activate([
            vStack.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            vStack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
            vStack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            vStack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            box.centerXAnchor.constraint(equalTo: centerXAnchor),
            box.topAnchor.constraint(equalTo: topAnchor, constant: 20)
        ])
        updateToolbarSelection()
    }

    private func setupActionButtons() {
        actionsContainer.wantsLayer = true
        actionsContainer.layer?.backgroundColor = NSColor(srgbRed: 0.086, green: 0.094, blue: 0.114, alpha: 0.94).cgColor
        actionsContainer.layer?.cornerRadius = 8
        actionsContainer.layer?.borderColor = FLTheme.nsStroke.cgColor
        actionsContainer.layer?.borderWidth = 1

        confirmButton.target = self
        confirmButton.action = #selector(confirmClicked)
        confirmButton.bezelStyle = .rounded
        confirmButton.contentTintColor = .white
        confirmButton.wantsLayer = true
        confirmButton.layer?.backgroundColor = FLTheme.nsAccent.cgColor
        confirmButton.layer?.cornerRadius = 6

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.bezelStyle = .rounded

        let row = NSStackView(views: [confirmButton, cancelButton])
        row.orientation = .horizontal
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        actionsContainer.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: actionsContainer.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: actionsContainer.bottomAnchor, constant: -6),
            row.leadingAnchor.constraint(equalTo: actionsContainer.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: actionsContainer.trailingAnchor, constant: -8)
        ])
        actionsContainer.isHidden = true
        addSubview(actionsContainer)
    }

    func updateToolbarSelection() {
        for (i, btn) in optionButtons.enumerated() {
            let selected = (i == session.selectedOptionIndex)
            btn.layer?.backgroundColor = selected ? FLTheme.nsAccent.cgColor : FLTheme.nsBg2.cgColor
            btn.attributedTitle = NSAttributedString(
                string: "  \(btn.title.trimmingCharacters(in: .whitespaces))  ",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: selected ? .semibold : .medium),
                    .foregroundColor: btn.isEnabled ? (selected ? NSColor.white : NSColor(white: 0.85, alpha: 1)) : NSColor(white: 0.45, alpha: 1)
                ]
            )
        }
    }

    @objc private func optionClicked(_ sender: NSButton) {
        guard let hostWindow else { return }
        session.selectOption(sender.tag, initiator: hostWindow)
    }

    @objc private func confirmClicked() { confirmSelection() }
    @objc private func cancelClicked() { session.finish(nil) }

    // MARK: - Coordinate Conversion

    private func ptToPx(_ pt: NSPoint) -> CGPoint {
        CGPoint(x: pt.x * display.pixelScale, y: pt.y * display.pixelScale)
    }

    private func pxToPt(_ rect: CGRect) -> CGRect {
        let s = display.pixelScale
        return CGRect(x: rect.minX / s, y: rect.minY / s, width: rect.width / s, height: rect.height / s)
    }

    private var exactHere: Bool {
        let opt = session.currentOption
        return opt.isExact && opt.exactW <= display.pixelWidth && opt.exactH <= display.pixelHeight
    }

    private func cornerAt(_ px: CGPoint) -> Int {
        guard let s = selectionPx else { return -1 }
        let r = 14.0 * display.pixelScale
        let corners = [
            CGPoint(x: s.minX, y: s.minY),
            CGPoint(x: s.maxX, y: s.minY),
            CGPoint(x: s.maxX, y: s.maxY),
            CGPoint(x: s.minX, y: s.maxY)
        ]
        for (i, c) in corners.enumerated() {
            if abs(px.x - c.x) <= r && abs(px.y - c.y) <= r { return i }
        }
        return -1
    }

    // MARK: - Mouse & Keyboard

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        cursorPt = pt
        updateHover(px: ptToPx(pt))
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let tb = toolbarBox, tb.frame.contains(pt) { return }
        if !actionsContainer.isHidden, actionsContainer.frame.contains(pt) { return }
        let px = ptToPx(pt)
        if event.clickCount == 2, let s = selectionPx, s.contains(px) {
            confirmSelection()
            return
        }
        if let hostWindow { session.clearSelectionsExcept(hostWindow) }
        startPx = px
        moved = false
        let c = cornerAt(px)
        if c >= 0 && !exactHere, let s = selectionPx {
            mode = .resizing
            switch c {
            case 0: anchorPx = CGPoint(x: s.maxX, y: s.maxY)
            case 1: anchorPx = CGPoint(x: s.minX, y: s.maxY)
            case 2: anchorPx = CGPoint(x: s.minX, y: s.minY)
            default: anchorPx = CGPoint(x: s.maxX, y: s.minY)
            }
        } else if let s = selectionPx, s.contains(px) {
            mode = .moving
            startSel = s
        } else {
            mode = .drawing
            anchorPx = px
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        cursorPt = pt
        let px = ptToPx(pt)
        if !moved && (abs(px.x - startPx.x) > 4 * display.pixelScale || abs(px.y - startPx.y) > 4 * display.pixelScale) {
            moved = true
        }
        guard moved else { return }

        switch mode {
        case .moving:
            let dx = Int((px.x - startPx.x).rounded())
            let dy = Int((px.y - startPx.y).rounded())
            let w = Int(startSel.width), h = Int(startSel.height)
            let x = max(0, min(display.pixelWidth - w, Int(startSel.minX) + dx))
            let y = max(0, min(display.pixelHeight - h, Int(startSel.minY) + dy))
            selectionPx = CGRect(x: x, y: y, width: w, height: h)
        case .drawing where exactHere:
            let opt = session.currentOption
            selectionPx = session.clampExact(cx: px.x, cy: px.y, w: opt.exactW, h: opt.exactH, display: display)
        case .drawing, .resizing:
            selectionPx = rectFrom(anchor: anchorPx, to: px)
        case .none:
            break
        }
        hoverPx = nil
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard mode != .none else { return }
        let m = mode
        mode = .none
        if !moved && m == .drawing {
            let target = hoverPx ?? CGRect(x: 0, y: 0, width: display.pixelWidth, height: display.pixelHeight)
            let opt = session.currentOption
            if exactHere {
                selectionPx = session.clampExact(cx: target.midX, cy: target.midY, w: opt.exactW, h: opt.exactH, display: display)
            } else if let r = opt.ratio {
                var w = target.width
                var h = target.height
                if w / h > r { w = h * r } else { h = w / r }
                selectionPx = session.clampExact(cx: target.midX, cy: target.midY, w: Int(w) & ~1, h: Int(h) & ~1, display: display)
            } else {
                selectionPx = target
            }
        }
        if let s = selectionPx, s.width < 32 || s.height < 32 {
            selectionPx = nil
        }
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Esc
            session.finish(nil)
        case 36, 76: // Return / Enter
            confirmSelection()
        case 123, 124, 125, 126: // Left, Right, Down, Up
            guard let s = selectionPx else { return }
            let step = event.modifierFlags.contains(.shift) ? 10 : 1
            let dx = event.keyCode == 123 ? -step : (event.keyCode == 124 ? step : 0)
            let dy = event.keyCode == 126 ? -step : (event.keyCode == 125 ? step : 0)
            let w = Int(s.width), h = Int(s.height)
            let nx = max(0, min(display.pixelWidth - w, Int(s.minX) + dx))
            let ny = max(0, min(display.pixelHeight - h, Int(s.minY) + dy))
            selectionPx = CGRect(x: nx, y: ny, width: w, height: h)
            needsDisplay = true
        default:
            super.keyDown(with: event)
        }
    }

    private func rectFrom(anchor a: CGPoint, to p: CGPoint) -> CGRect {
        let maxW = p.x >= a.x ? CGFloat(display.pixelWidth) - a.x : a.x
        let maxH = p.y >= a.y ? CGFloat(display.pixelHeight) - a.y : a.y
        var w = min(abs(p.x - a.x), maxW)
        var h = min(abs(p.y - a.y), maxH)
        if let r = session.currentOption.ratio {
            if w / r > h { h = w / r } else { w = h * r }
            if w > maxW { w = maxW; h = w / r }
            if h > maxH { h = maxH; w = h * r }
        }
        let x = p.x >= a.x ? a.x : a.x - w
        let y = p.y >= a.y ? a.y : a.y - h
        return CGRect(x: x.rounded(), y: y.rounded(), width: max(2, CGFloat(Int(w) & ~1)), height: max(2, CGFloat(Int(h) & ~1)))
    }

    private func updateHover(px: CGPoint) {
        hoverPx = nil
        guard selectionPx == nil else { return }
        let gx = display.cgBounds.minX + px.x / display.pixelScale
        let gy = display.cgBounds.minY + px.y / display.pixelScale
        for win in session.topWindows {
            if win.frame.contains(CGPoint(x: gx, y: gy)) {
                let inter = win.frame.intersection(display.cgBounds)
                guard !inter.isNull, inter.width >= 32, inter.height >= 32 else { continue }
                let local = CGRect(
                    x: (inter.minX - display.cgBounds.minX) * display.pixelScale,
                    y: (inter.minY - display.cgBounds.minY) * display.pixelScale,
                    width: inter.width * display.pixelScale,
                    height: inter.height * display.pixelScale
                )
                hoverPx = local
                return
            }
        }
    }

    private func confirmSelection() {
        let sel = selectionPx ?? CGRect(x: 0, y: 0, width: display.pixelWidth, height: display.pixelHeight)
        let w = max(64, Int(sel.width) & ~1)
        let h = max(64, Int(sel.height) & ~1)
        let finalRect = CGRect(x: Int(sel.minX), y: Int(sel.minY), width: w, height: h)
        let opt = session.currentOption
        session.finish(RegionPickResult(
            displayID: display.id,
            physicalRect: finalRect,
            exactSize: opt.exactW == w && opt.exactH == h
        ))
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        // Dim background except inside selection / hovered window
        let overlayPath = NSBezierPath(rect: bounds)
        if let active = selectionPx ?? (mode == .none ? hoverPx : nil) {
            overlayPath.appendRect(pxToPt(active))
            overlayPath.windingRule = .evenOdd
        }
        NSColor(white: 0, alpha: 0.56).setFill()
        overlayPath.fill()

        if let s = selectionPx {
            let ptRect = pxToPt(s)
            let strokePath = NSBezierPath(rect: ptRect.insetBy(dx: -1, dy: -1))
            FLTheme.nsAccent.setStroke()
            strokePath.lineWidth = 2
            strokePath.stroke()

            if !exactHere {
                let corners = [
                    NSPoint(x: ptRect.minX, y: ptRect.minY),
                    NSPoint(x: ptRect.maxX, y: ptRect.minY),
                    NSPoint(x: ptRect.maxX, y: ptRect.maxY),
                    NSPoint(x: ptRect.minX, y: ptRect.maxY)
                ]
                for c in corners {
                    let hRect = NSRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)
                    NSColor.white.setFill()
                    hRect.fill()
                    FLTheme.nsAccent.setStroke()
                    NSBezierPath(rect: hRect).stroke()
                }
            }

            let opt = session.currentOption
            let exactTag = (opt.exactW == Int(s.width) && opt.exactH == Int(s.height)) ? "  ✓ exact" : ""
            drawBadge("\(Int(s.width)) × \(Int(s.height))\(exactTag)   at \(Int(s.minX)), \(Int(s.minY))", near: ptRect)

            // Position action buttons below or inside bottom of selection
            actionsContainer.isHidden = (mode != .none)
            let fit = actionsContainer.fittingSize
            let ax = max(12, min(bounds.width - fit.width - 12, ptRect.maxX - fit.width))
            var ay = ptRect.maxY + 8
            if ay + fit.height > bounds.height - 12 { ay = max(12, ptRect.maxY - fit.height - 8) }
            actionsContainer.frame = NSRect(x: ax, y: ay, width: max(180, fit.width), height: max(36, fit.height))
        } else {
            actionsContainer.isHidden = true
            if let hv = hoverPx, mode == .none {
                let ptRect = pxToPt(hv)
                let dash = NSBezierPath(rect: ptRect)
                dash.setLineDash([6, 4], count: 2, phase: 0)
                dash.lineWidth = 2
                FLTheme.nsGood.setStroke()
                dash.stroke()
                drawBadge("\(Int(hv.width)) × \(Int(hv.height))  · click to snap", near: ptRect)
            }
            if let c = cursorPt {
                let cross = NSBezierPath()
                cross.move(to: NSPoint(x: 0, y: c.y.rounded() + 0.5))
                cross.line(to: NSPoint(x: bounds.width, y: c.y.rounded() + 0.5))
                cross.move(to: NSPoint(x: c.x.rounded() + 0.5, y: 0))
                cross.line(to: NSPoint(x: c.x.rounded() + 0.5, y: bounds.height))
                NSColor(white: 1, alpha: 0.35).setStroke()
                cross.lineWidth = 1
                cross.stroke()
            }
        }
    }

    private func drawBadge(_ text: String, near rect: CGRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        let padX: CGFloat = 8, padY: CGFloat = 4
        let bw = sz.width + padX * 2, bh = sz.height + padY * 2
        let bx = max(8, min(bounds.width - bw - 8, rect.minX))
        var by = rect.minY - bh - 6
        if by < 8 { by = rect.minY + 6 }
        let bRect = CGRect(x: bx, y: by, width: bw, height: bh)
        NSColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 0.90).setFill()
        NSBezierPath(roundedRect: bRect, xRadius: 5, yRadius: 5).fill()
        str.draw(at: NSPoint(x: bRect.minX + padX, y: bRect.minY + padY))
    }
}
