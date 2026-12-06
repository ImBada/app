import CoreAudio

/// A connected audio device.
struct AudioDeviceInfo: Identifiable, Hashable, Sendable {
    /// Valid only while the device stays connected; Core Audio hands out a
    /// new ID after a reboot or a Bluetooth reconnect.
    let id: AudioDeviceID
    /// Stable across reconnects and reboots.
    let uid: String
    let name: String
    let inputChannelCount: Int
    let outputChannelCount: Int
    /// False when Core Audio gave no name (e.g. while the device is going
    /// away) and `name` is a placeholder; such a name is never saved.
    var isNameKnown = true
    /// Core Audio's transport type; nil when it cannot be read.
    var transportType: UInt32?

    var hasInput: Bool { inputChannelCount > 0 }
    var hasOutput: Bool { outputChannelCount > 0 }
    /// Opening a Bluetooth headset's microphone switches the headset to its
    /// call profile, which lowers its output to call quality.
    var isBluetooth: Bool { Self.isBluetooth(transportType) }

    static func isBluetooth(_ transportType: UInt32?) -> Bool {
        transportType == kAudioDeviceTransportTypeBluetooth || transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    var selection: AudioDeviceSelection {
        .device(uid: uid, name: name)
    }
}

/// The devices connected at one moment.
struct AudioDeviceSnapshot: Equatable, Sendable {
    var devices: [AudioDeviceInfo]
    var defaultOutputDeviceID: AudioDeviceID?

    var inputDevices: [AudioDeviceInfo] { devices.filter(\.hasInput) }
    var outputDevices: [AudioDeviceInfo] { devices.filter(\.hasOutput) }

    func device(uid: String) -> AudioDeviceInfo? {
        devices.first { $0.uid == uid }
    }
}

/// The raw Core Audio reads behind AudioDeviceDirectory, so tests can stand
/// in a fake device list.
protocol AudioDeviceQuerying: Sendable {
    func deviceIDs() -> [AudioDeviceID]
    func uid(of deviceID: AudioDeviceID) -> String?
    func name(of deviceID: AudioDeviceID) -> String?
    /// Zero when the device has no streams in `scope` or cannot be read.
    func channelCount(of deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int
    /// nil when no connected device has `uid`.
    func deviceID(forUID uid: String) -> AudioDeviceID?
    func defaultInputDeviceID() -> AudioDeviceID?
    func defaultOutputDeviceID() -> AudioDeviceID?
    /// nil when it cannot be read.
    func transportType(of deviceID: AudioDeviceID) -> UInt32?
    /// The devices Core Audio groups with this one, such as a headset's
    /// input and output; empty when they cannot be read.
    func relatedDeviceIDs(of deviceID: AudioDeviceID) -> [AudioDeviceID]
}

struct SystemAudioDeviceQuery: AudioDeviceQuerying {
    func deviceIDs() -> [AudioDeviceID] {
        AudioDeviceProperties.deviceIDs()
    }

    func uid(of deviceID: AudioDeviceID) -> String? {
        AudioDeviceProperties.stringProperty(kAudioDevicePropertyDeviceUID, for: deviceID)
    }

    func name(of deviceID: AudioDeviceID) -> String? {
        AudioDeviceProperties.stringProperty(kAudioObjectPropertyName, for: deviceID)
    }

    func channelCount(of deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        Int(AudioDeviceProperties.channelCount(for: deviceID, scope: scope) ?? 0)
    }

    func deviceID(forUID uid: String) -> AudioDeviceID? {
        AudioDeviceProperties.deviceID(forUID: uid)
    }

    func defaultInputDeviceID() -> AudioDeviceID? {
        AudioDeviceProperties.defaultInputDeviceID()
    }

    func defaultOutputDeviceID() -> AudioDeviceID? {
        AudioDeviceProperties.defaultOutputDeviceID()
    }

    func transportType(of deviceID: AudioDeviceID) -> UInt32? {
        AudioDeviceProperties.transportType(for: deviceID)
    }

    func relatedDeviceIDs(of deviceID: AudioDeviceID) -> [AudioDeviceID] {
        AudioDeviceProperties.relatedDeviceIDs(for: deviceID)
    }
}

/// The one place that lists audio devices and maps between their stable
/// UIDs and the AudioDeviceIDs Core Audio reassigns across reboots and
/// Bluetooth reconnects. Every method queries Core Audio, which can block
/// while the HAL is busy, so callers keep it off the main thread.
struct AudioDeviceDirectory: Sendable {
    static let system = AudioDeviceDirectory(query: SystemAudioDeviceQuery())

    let query: any AudioDeviceQuerying

    /// Connected devices with at least one input or output channel. A device
    /// without a UID cannot be saved and is left out.
    func devices() -> [AudioDeviceInfo] {
        query.deviceIDs().compactMap(readDevice)
    }

    func snapshot() -> AudioDeviceSnapshot {
        AudioDeviceSnapshot(
            devices: devices(),
            defaultOutputDeviceID: query.defaultOutputDeviceID()
        )
    }

    /// The current ID of the device with this UID; nil if it is not connected.
    func deviceID(forUID uid: String) -> AudioDeviceID? {
        query.deviceID(forUID: uid)
    }

    /// The listed device that has this ID right now, if any. Core Audio also
    /// answers for hidden devices (loopback mirrors, remote-desktop drivers)
    /// that are not in its device list; those are never returned.
    func device(withID deviceID: AudioDeviceID) -> AudioDeviceInfo? {
        guard query.deviceIDs().contains(deviceID) else { return nil }
        return readDevice(deviceID)
    }

    private func readDevice(_ deviceID: AudioDeviceID) -> AudioDeviceInfo? {
        guard let uid = query.uid(of: deviceID), !uid.isEmpty else { return nil }
        let inputChannels = query.channelCount(of: deviceID, scope: kAudioDevicePropertyScopeInput)
        let outputChannels = query.channelCount(of: deviceID, scope: kAudioDevicePropertyScopeOutput)
        guard inputChannels > 0 || outputChannels > 0 else { return nil }
        let name = query.name(of: deviceID).flatMap { $0.isEmpty ? nil : $0 }
        return AudioDeviceInfo(
            id: deviceID,
            uid: uid,
            name: name ?? "Unknown Device",
            inputChannelCount: inputChannels,
            outputChannelCount: outputChannels,
            isNameKnown: name != nil,
            transportType: query.transportType(of: deviceID)
        )
    }

    /// Where `selection` points right now.
    func resolve(_ selection: AudioDeviceSelection) -> Resolution {
        switch selection {
        case .systemDefault:
            return .systemDefault
        case .device(let uid, _):
            return deviceID(forUID: uid).map(Resolution.device) ?? .notConnected
        }
    }

    enum Resolution: Equatable {
        case systemDefault
        case device(AudioDeviceID)
        /// The selected device is not connected.
        case notConnected
    }
}
