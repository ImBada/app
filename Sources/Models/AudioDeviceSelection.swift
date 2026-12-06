import CoreAudio
import Foundation
import os

/// A saved audio input or output choice. Devices are identified by their
/// Core Audio UID, which survives reboots and Bluetooth reconnects; the
/// numeric AudioDeviceID does not and is resolved from the UID when the
/// device is used.
enum AudioDeviceSelection: Sendable {
    case systemDefault
    /// `name` is the device's name when it was chosen, for the UI and error
    /// messages while the device is not connected.
    case device(uid: String, name: String)

    var uid: String? {
        guard case .device(let uid, _) = self else { return nil }
        return uid
    }

    var name: String? {
        guard case .device(_, let name) = self else { return nil }
        return name
    }

    /// The same device under the name `devices` lists for it, if that name
    /// is known and differs from the saved one; otherwise nil.
    func renamed(in devices: [AudioDeviceInfo]) -> AudioDeviceSelection? {
        guard case .device(let uid, let name) = self,
              let device = devices.first(where: { $0.uid == uid }),
              device.isNameKnown,
              device.name != name else {
            return nil
        }
        return .device(uid: uid, name: device.name)
    }

    /// The same device as `other` under another name: a refreshed name, not
    /// a new choice.
    func isRename(of other: AudioDeviceSelection) -> Bool {
        self == other && name != other.name
    }
}

/// The stored format, `{"device":{"uid":…,"name":…}}` or
/// `{"systemDefault":{}}`, is what the compiler synthesized when it was
/// introduced. It is spelled out so renaming a case or label cannot silently
/// reset everyone's saved devices; fixture tests pin it. Unknown keys are
/// ignored.
extension AudioDeviceSelection: Codable {
    private enum CodingKeys: String, CodingKey {
        case systemDefault
        case device
    }

    private enum DeviceKeys: String, CodingKey {
        case uid
        case name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.device) {
            let device = try container.nestedContainer(keyedBy: DeviceKeys.self, forKey: .device)
            self = .device(
                uid: try device.decode(String.self, forKey: .uid),
                name: try device.decode(String.self, forKey: .name)
            )
        } else if container.contains(.systemDefault) {
            self = .systemDefault
        } else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "No audio device selection"
            ))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .systemDefault:
            _ = container.nestedContainer(keyedBy: DeviceKeys.self, forKey: .systemDefault)
        case .device(let uid, let name):
            var device = container.nestedContainer(keyedBy: DeviceKeys.self, forKey: .device)
            try device.encode(uid, forKey: .uid)
            try device.encode(name, forKey: .name)
        }
    }
}

/// Two selections are equal when they pick the same device, so a device that
/// was renamed since it was chosen still matches its picker row and does not
/// count as a new choice. The name is display-only.
extension AudioDeviceSelection: Hashable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.uid == rhs.uid
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(uid)
    }
}

/// Persists the input and output device selections.
///
/// Earlier versions saved raw AudioDeviceIDs, which Core Audio reassigns
/// across reboots and Bluetooth reconnects, so a saved number could later
/// point at another device. `migrateLegacyDeviceIDs` converts them once and
/// removes the old keys.
struct AudioDeviceSettingsStore {
    static let inputKey = "audioInputDeviceSelection"
    static let outputKey = "audioOutputDeviceSelection"
    static let legacyInputKey = "selectedInputDeviceID"
    static let legacyOutputKey = "selectedOutputDeviceID"

    private static let logger = Logger(subsystem: "VJDeck", category: "AudioDevices")

    let defaults: UserDefaults

    /// The system default when nothing is saved or the saved value cannot be
    /// read; the latter is logged without the value, which may name a device.
    func selection(forKey key: String) -> AudioDeviceSelection {
        guard let stored = defaults.object(forKey: key) else { return .systemDefault }
        guard let data = stored as? Data,
              let selection = try? JSONDecoder().decode(AudioDeviceSelection.self, from: data) else {
            Self.logger.error("Saved audio device under \(key, privacy: .public) is unreadable; using the system default")
            return .systemDefault
        }
        return selection
    }

    /// What AppSettings starts with: converts any legacy IDs, then loads.
    func loadSelections(
        migratingWith outputDevice: (AudioDeviceID) -> AudioDeviceInfo?
    ) -> (input: AudioDeviceSelection, output: AudioDeviceSelection) {
        migrateLegacyDeviceIDs(outputDevice: outputDevice)
        return (selection(forKey: Self.inputKey), selection(forKey: Self.outputKey))
    }

    func save(_ selection: AudioDeviceSelection, forKey key: String) {
        guard case .device = selection,
              let data = try? JSONEncoder().encode(selection) else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(data, forKey: key)
    }

    /// Converts the saved numeric device IDs, if any; does nothing once the
    /// legacy keys are gone. A legacy key wins over a newer saved selection:
    /// it is only written by an older version run after this one.
    /// - The input ID is dropped: it may already point at another device,
    ///   and opening the wrong microphone (say, a Bluetooth headset's, which
    ///   switches it into its call profile) is worse than the system default.
    /// - The output ID becomes the UID of the output device that has that ID
    ///   now, if any; otherwise the system default.
    /// `outputDevice` must only return devices Core Audio lists (not hidden
    /// ones) and is called at most once, only for a valid saved output ID.
    func migrateLegacyDeviceIDs(outputDevice: (AudioDeviceID) -> AudioDeviceInfo?) {
        if defaults.object(forKey: Self.legacyInputKey) != nil {
            save(.systemDefault, forKey: Self.inputKey)
            defaults.removeObject(forKey: Self.legacyInputKey)
        }

        if defaults.object(forKey: Self.legacyOutputKey) != nil {
            let legacyID = defaults.integer(forKey: Self.legacyOutputKey)
            var migrated = AudioDeviceSelection.systemDefault
            if legacyID > 0, legacyID <= Int(UInt32.max),
               let device = outputDevice(AudioDeviceID(legacyID)), device.hasOutput {
                migrated = device.selection
            }
            save(migrated, forKey: Self.outputKey)
            defaults.removeObject(forKey: Self.legacyOutputKey)
        }
    }
}

/// One row of an audio device picker.
struct AudioDevicePickerOption: Identifiable, Hashable {
    let selection: AudioDeviceSelection
    let title: String

    var id: AudioDeviceSelection { selection }

    static let systemDefault = AudioDevicePickerOption(selection: .systemDefault, title: "System Default")

    /// Rows for the connected `devices`. A selected device that is not
    /// connected keeps a row, "<name> (Not Connected)", so the picker shows
    /// what is actually saved instead of falling back to another row.
    /// `devices` is nil until the device list has loaded; the selected device
    /// then shows under its saved name alone. With `marksBluetooth`, for the
    /// microphone picker, a Bluetooth device's row says that listening with
    /// it lowers its headset's audio quality.
    static func deviceOptions(
        devices: [AudioDeviceInfo]?,
        keeping selected: AudioDeviceSelection,
        marksBluetooth: Bool = false
    ) -> [AudioDevicePickerOption] {
        var options = (devices ?? []).map { device in
            let title = marksBluetooth && device.isBluetooth ? bluetoothInputTitle(device.name) : device.name
            return AudioDevicePickerOption(selection: device.selection, title: title)
        }
        if case .device(let uid, let name) = selected,
           !options.contains(where: { $0.selection.uid == uid }) {
            let title = devices == nil ? name : "\(name) (Not Connected)"
            options.append(AudioDevicePickerOption(selection: selected, title: title))
        }
        return options
    }

    /// "System Default" followed by `deviceOptions`.
    static func options(
        devices: [AudioDeviceInfo]?,
        keeping selected: AudioDeviceSelection,
        marksBluetooth: Bool = false
    ) -> [AudioDevicePickerOption] {
        [systemDefault] + deviceOptions(devices: devices, keeping: selected, marksBluetooth: marksBluetooth)
    }

    /// Opening a Bluetooth headset's microphone switches the headset to its
    /// call profile (vjdeck/app#16).
    static func bluetoothInputTitle(_ name: String) -> String {
        "\(name) (Bluetooth: lowers headset audio quality)"
    }
}
