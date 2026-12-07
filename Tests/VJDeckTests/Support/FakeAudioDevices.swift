import CoreAudio
import Foundation

/// A device list for AudioDeviceDirectory that never touches Core Audio.
/// Devices can come and go, and come back under a new ID, like a Bluetooth
/// headset that reconnects.
final class FakeAudioDeviceQuery: AudioDeviceQuerying, @unchecked Sendable {
    struct Device {
        var id: AudioDeviceID
        var uid: String
        var name: String
        var inputChannels = 0
        var outputChannels = 0
        /// Answers every per-device query but is not in `deviceIDs()`, like
        /// the hidden devices Core Audio keeps behind aggregate and loopback
        /// drivers.
        var isHidden = false
        var transportType: UInt32?
        var relatedDeviceIDs: [AudioDeviceID] = []
    }

    private static let numberedUIDPrefix = "numbered-device-"

    private let lock = NSLock()
    private let resolvesNumberedUIDs: Bool
    private var devicesStorage: [Device]
    private var removedUIDs: Set<String> = []
    private var defaultInputStorage: AudioDeviceID?
    private var defaultOutputStorage: AudioDeviceID?
    private var lookupsStorage = 0
    private var mainThreadCallsStorage = 0

    /// With `resolvesNumberedUIDs`, a UID from `numberedUID(_:)` that is not
    /// listed resolves to its number until `remove(uid:)`.
    init(
        _ devices: [Device] = [],
        defaultInputDeviceID: AudioDeviceID? = nil,
        defaultOutputDeviceID: AudioDeviceID? = nil,
        resolvesNumberedUIDs: Bool = false
    ) {
        devicesStorage = devices
        defaultInputStorage = defaultInputDeviceID
        defaultOutputStorage = defaultOutputDeviceID
        self.resolvesNumberedUIDs = resolvesNumberedUIDs
    }

    static func numberedUID(_ deviceID: AudioDeviceID) -> String {
        "\(numberedUIDPrefix)\(deviceID)"
    }

    /// Calls made on the main thread, which must stay free of Core Audio.
    var mainThreadCalls: Int { locked { mainThreadCallsStorage } }
    /// `deviceID(forUID:)` calls.
    var lookups: Int { locked { lookupsStorage } }

    /// Connects `device`, replacing any device with the same UID.
    func add(_ device: Device) {
        locked {
            devicesStorage.removeAll { $0.uid == device.uid }
            devicesStorage.append(device)
            removedUIDs.remove(device.uid)
        }
    }

    func remove(uid: String) {
        locked {
            devicesStorage.removeAll { $0.uid == uid }
            removedUIDs.insert(uid)
        }
    }

    func setDefaultInputDeviceID(_ deviceID: AudioDeviceID?) {
        locked { defaultInputStorage = deviceID }
    }

    func setDefaultOutputDeviceID(_ deviceID: AudioDeviceID?) {
        locked { defaultOutputStorage = deviceID }
    }

    // MARK: - AudioDeviceQuerying

    func deviceIDs() -> [AudioDeviceID] {
        recordCall()
        return locked { devicesStorage.filter { !$0.isHidden }.map(\.id) }
    }

    func uid(of deviceID: AudioDeviceID) -> String? {
        recordCall()
        return locked { device(withID: deviceID)?.uid }
    }

    func name(of deviceID: AudioDeviceID) -> String? {
        recordCall()
        return locked { device(withID: deviceID)?.name }
    }

    func channelCount(of deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        recordCall()
        return locked {
            guard let device = device(withID: deviceID) else { return 0 }
            return scope == kAudioDevicePropertyScopeInput ? device.inputChannels : device.outputChannels
        }
    }

    func deviceID(forUID uid: String) -> AudioDeviceID? {
        recordCall()
        return locked {
            lookupsStorage += 1
            if let device = devicesStorage.first(where: { $0.uid == uid }) {
                return device.id
            }
            guard resolvesNumberedUIDs, !removedUIDs.contains(uid),
                  uid.hasPrefix(Self.numberedUIDPrefix) else {
                return nil
            }
            return AudioDeviceID(uid.dropFirst(Self.numberedUIDPrefix.count))
        }
    }

    func defaultInputDeviceID() -> AudioDeviceID? {
        recordCall()
        return locked { defaultInputStorage }
    }

    func defaultOutputDeviceID() -> AudioDeviceID? {
        recordCall()
        return locked { defaultOutputStorage }
    }

    func transportType(of deviceID: AudioDeviceID) -> UInt32? {
        recordCall()
        return locked { device(withID: deviceID)?.transportType }
    }

    func relatedDeviceIDs(of deviceID: AudioDeviceID) -> [AudioDeviceID] {
        recordCall()
        return locked { device(withID: deviceID)?.relatedDeviceIDs ?? [] }
    }

    // MARK: - Private

    /// Lock held.
    private func device(withID deviceID: AudioDeviceID) -> Device? {
        devicesStorage.first { $0.id == deviceID }
    }

    private func recordCall() {
        guard Thread.isMainThread else { return }
        locked { mainThreadCallsStorage += 1 }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

extension AudioDeviceSelection {
    /// A device that FakeAudioDeviceQuery(resolvesNumberedUIDs: true)
    /// resolves to `deviceID`.
    static func numbered(_ deviceID: AudioDeviceID) -> AudioDeviceSelection {
        .device(uid: FakeAudioDeviceQuery.numberedUID(deviceID), name: "Device \(deviceID)")
    }
}

/// UserDefaults that keeps values in memory, so tests leave no preference
/// files behind. Covers the calls AudioDeviceSettingsStore and its tests
/// make; the suite itself is never written.
final class InMemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]

    init() {
        super.init(suiteName: "VJDeckTests.InMemoryDefaults")!
    }

    override func object(forKey defaultName: String) -> Any? {
        values[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        values[defaultName] = value
    }

    override func set(_ value: Int, forKey defaultName: String) {
        values[defaultName] = value
    }

    override func removeObject(forKey defaultName: String) {
        values[defaultName] = nil
    }

    override func data(forKey defaultName: String) -> Data? {
        values[defaultName] as? Data
    }

    override func integer(forKey defaultName: String) -> Int {
        switch values[defaultName] {
        case let value as Int: return value
        case let value as NSNumber: return value.intValue
        case let value as String: return Int(value) ?? 0
        default: return 0
        }
    }
}
