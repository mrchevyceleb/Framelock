import Foundation
import AVFoundation
import CoreAudio

struct AudioInputDevice: Identifiable, Hashable {
    let id: String
    let name: String
    let isDefault: Bool

    var label: String {
        isDefault ? "\(name) (default)" : name
    }
}

enum AudioDeviceCatalog {
    /// Returns the CoreAudio UID of the current system default input device, if any.
    static func defaultInputDeviceUID() -> String? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else {
            return nil
        }

        var uidCF: CFString = "" as CFString
        var uidSize = UInt32(MemoryLayout<CFString>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &uidCF) { ptr in
            AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, ptr)
        }
        guard status == noErr else { return nil }
        return uidCF as String
    }

    /// Enumerates connected microphone input devices without triggering a permission dialog.
    static func microphones() -> [AudioInputDevice] {
        let defaultUID = defaultInputDeviceUID()
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        var devices = discovery.devices.map { dev in
            AudioInputDevice(
                id: dev.uniqueID,
                name: dev.localizedName,
                isDefault: dev.uniqueID == defaultUID
            )
        }
        devices.sort { a, b in
            if a.isDefault != b.isDefault { return a.isDefault }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return devices
    }

    /// Ordered fallback chain matching Framelock v1.1.8:
    /// 1) Saved device ID, 2) Active device with saved name, 3) System default input, 4) Any remaining active mic.
    static func resolveCandidates(
        savedID: String?,
        savedName: String?,
        available: [AudioInputDevice]
    ) -> [AudioInputDevice] {
        var ordered: [AudioInputDevice] = []
        var seen = Set<String>()

        func push(_ dev: AudioInputDevice?) {
            guard let dev, !seen.contains(dev.id) else { return }
            seen.insert(dev.id)
            ordered.append(dev)
        }

        if let savedID, !savedID.isEmpty {
            push(available.first(where: { $0.id == savedID }))
        }
        if let savedName, !savedName.isEmpty {
            push(available.first(where: { $0.name.caseInsensitiveCompare(savedName) == .orderedSame }))
        }
        push(available.first(where: { $0.isDefault }))
        for dev in available {
            push(dev)
        }
        return ordered
    }
}
