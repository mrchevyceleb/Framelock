import Foundation
import Carbon
import AppKit

enum HotkeyAction: UInt32, CaseIterable {
    case toggleRecord = 1
    case togglePause = 2
    case addMarker = 3
    case screenshot = 4
    case toggleMicMute = 5
}

struct ParsedHotkey: Equatable {
    let keyCode: UInt32
    let carbonModifiers: UInt32
    let display: String

    static func parse(_ string: String) -> ParsedHotkey? {
        let parts = string.split(separator: "+").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !parts.isEmpty else { return nil }
        var mods: UInt32 = 0
        var keyToken: String?
        for p in parts {
            switch p.lowercased() {
            case "cmd", "command", "⌘": mods |= UInt32(cmdKey)
            case "ctrl", "control", "⌃": mods |= UInt32(controlKey)
            case "opt", "option", "alt", "⌥": mods |= UInt32(optionKey)
            case "shift", "⇧": mods |= UInt32(shiftKey)
            default: keyToken = p
            }
        }
        guard let token = keyToken, let code = keyCode(for: token) else { return nil }
        return ParsedHotkey(keyCode: code, carbonModifiers: mods, display: string)
    }

    static func format(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> String? {
        guard let name = keyName(for: UInt32(keyCode)) else { return nil }
        var parts: [String] = []
        if flags.contains(.control) { parts.append("Ctrl") }
        if flags.contains(.option) { parts.append("Opt") }
        if flags.contains(.shift) { parts.append("Shift") }
        if flags.contains(.command) { parts.append("Cmd") }
        parts.append(name)
        return parts.joined(separator: "+")
    }

    private static let keyTable: [(String, UInt32)] = [
        ("F1", UInt32(kVK_F1)), ("F2", UInt32(kVK_F2)), ("F3", UInt32(kVK_F3)), ("F4", UInt32(kVK_F4)),
        ("F5", UInt32(kVK_F5)), ("F6", UInt32(kVK_F6)), ("F7", UInt32(kVK_F7)), ("F8", UInt32(kVK_F8)),
        ("F9", UInt32(kVK_F9)), ("F10", UInt32(kVK_F10)), ("F11", UInt32(kVK_F11)), ("F12", UInt32(kVK_F12)),
        ("A", UInt32(kVK_ANSI_A)), ("B", UInt32(kVK_ANSI_B)), ("C", UInt32(kVK_ANSI_C)), ("D", UInt32(kVK_ANSI_D)),
        ("E", UInt32(kVK_ANSI_E)), ("F", UInt32(kVK_ANSI_F)), ("G", UInt32(kVK_ANSI_G)), ("H", UInt32(kVK_ANSI_H)),
        ("I", UInt32(kVK_ANSI_I)), ("J", UInt32(kVK_ANSI_J)), ("K", UInt32(kVK_ANSI_K)), ("L", UInt32(kVK_ANSI_L)),
        ("M", UInt32(kVK_ANSI_M)), ("N", UInt32(kVK_ANSI_N)), ("O", UInt32(kVK_ANSI_O)), ("P", UInt32(kVK_ANSI_P)),
        ("Q", UInt32(kVK_ANSI_Q)), ("R", UInt32(kVK_ANSI_R)), ("S", UInt32(kVK_ANSI_S)), ("T", UInt32(kVK_ANSI_T)),
        ("U", UInt32(kVK_ANSI_U)), ("V", UInt32(kVK_ANSI_V)), ("W", UInt32(kVK_ANSI_W)), ("X", UInt32(kVK_ANSI_X)),
        ("Y", UInt32(kVK_ANSI_Y)), ("Z", UInt32(kVK_ANSI_Z)),
        ("0", UInt32(kVK_ANSI_0)), ("1", UInt32(kVK_ANSI_1)), ("2", UInt32(kVK_ANSI_2)), ("3", UInt32(kVK_ANSI_3)),
        ("4", UInt32(kVK_ANSI_4)), ("5", UInt32(kVK_ANSI_5)), ("6", UInt32(kVK_ANSI_6)), ("7", UInt32(kVK_ANSI_7)),
        ("8", UInt32(kVK_ANSI_8)), ("9", UInt32(kVK_ANSI_9)),
        ("Space", UInt32(kVK_Space))
    ]

    static func keyCode(for token: String) -> UInt32? {
        keyTable.first(where: { $0.0.caseInsensitiveCompare(token) == .orderedSame })?.1
    }

    static func keyName(for code: UInt32) -> String? {
        keyTable.first(where: { $0.1 == code })?.0
    }
}

/// Global system-wide hotkeys using Carbon RegisterEventHotKey.
/// Works across all apps and fullscreen Spaces with ZERO Accessibility / Input Monitoring prompts.
final class HotkeyManager {
    private static let signature: OSType = 0x464C4B31 // 'FLK1'
    private var refs: [HotkeyAction: EventHotKeyRef] = [:]
    private var handlerRef: EventHandlerRef?
    var onAction: ((HotkeyAction) -> Void)?

    init() {
        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData, let event else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, let action = HotkeyAction(rawValue: hotKeyID.id) else {
                    return OSStatus(eventNotHandledErr)
                }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    mgr.onAction?(action)
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &handlerRef
        )
    }

    deinit {
        unregisterAll()
        if let handlerRef {
            RemoveEventHandler(handlerRef)
        }
    }

    func apply(settings: AppSettingsData) {
        unregisterAll()
        register(action: .toggleRecord, binding: settings.hotkeyRecord)
        register(action: .togglePause, binding: settings.hotkeyPause)
        register(action: .addMarker, binding: settings.hotkeyMarker)
        register(action: .screenshot, binding: settings.hotkeyScreenshot)
        register(action: .toggleMicMute, binding: settings.hotkeyMicMute)
    }

    private func register(action: HotkeyAction, binding: String) {
        guard !binding.isEmpty, let parsed = ParsedHotkey.parse(binding) else { return }
        var hotKeyRef: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        let status = RegisterEventHotKey(
            parsed.keyCode,
            parsed.carbonModifiers,
            id,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status == noErr, let hotKeyRef {
            refs[action] = hotKeyRef
        } else {
            Log.warn("Could not register global hotkey \(binding) (status \(status))")
        }
    }

    func unregisterAll() {
        for (_, ref) in refs {
            UnregisterEventHotKey(ref)
        }
        refs.removeAll()
    }
}
