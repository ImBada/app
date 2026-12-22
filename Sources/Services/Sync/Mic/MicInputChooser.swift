import CoreAudio
import IOKit

/// What the Auto Sync status says about the microphone it listens with.
enum MicInputNotice: Equatable, Sendable {
    /// System Default is the microphone of a Bluetooth headset a deck plays
    /// to, so another microphone opened in its place.
    case headsetMicrophoneSkipped
    /// The microphone that opened belongs to a Bluetooth headset a deck
    /// plays to, so deck audio on that headset plays at call quality.
    case headsetMicrophoneInUse

    /// One line for the Auto Sync status.
    var message: String {
        switch self {
        case .headsetMicrophoneSkipped:
            return "Skipped the headset microphone to keep deck audio quality"
        case .headsetMicrophoneInUse:
            return "Using the headset microphone: deck audio on it drops to call quality"
        }
    }

    /// The status line's tooltip.
    var detail: String {
        switch self {
        case .headsetMicrophoneSkipped:
            return "System Default is the microphone of a Bluetooth headset a deck plays to. " +
                "Opening it would switch the headset to call quality, so Auto Sync listens with " +
                "another microphone. To use the headset microphone anyway, choose it in Settings > Audio."
        case .headsetMicrophoneInUse:
            return "Listening with a Bluetooth headset's microphone switches the headset to its call " +
                "profile. Deck audio on that headset plays at call quality until VJDeck stops listening."
        }
    }

    /// Deck audio quality drops while this shows.
    var isWarning: Bool { self == .headsetMicrophoneInUse }
}

/// The microphone Auto Sync opens for a selection, by UID.
struct MicInputChoice: Equatable, Sendable {
    /// nil when there is no default input.
    var uid: String?
    /// The default input passed over because a deck plays to its headset.
    var skippedUID: String?
    /// `uid` is the microphone of a Bluetooth headset a deck plays to.
    var isDeckHeadsetMicrophone = false

    var notice: MicInputNotice? {
        if skippedUID != nil { return .headsetMicrophoneSkipped }
        return isDeckHeadsetMicrophone ? .headsetMicrophoneInUse : nil
    }
}

/// Chooses the microphone Auto Sync opens (vjdeck/app#16). Opening a
/// Bluetooth headset's microphone switches the headset to its call profile
/// (HFP): deck audio playing to it drops to call quality, stops for a
/// moment, and recovers only seconds after capture stops. macOS often makes
/// a newly connected headset the default input, so System Default passes
/// over the microphone of a headset a deck plays to and opens the built-in
/// microphone, or another physical non-Bluetooth input, instead. With none,
/// it opens the headset microphone and says so. A microphone chosen in
/// Settings always opens as chosen. The built-in microphone does not stand
/// in while it is off: a MacBook disconnects it while the lid is closed.
struct MicInputChooser: Sendable {
    /// The Core Audio facts that tell a headset's devices apart.
    struct DeviceFacts: Equatable {
        let id: AudioDeviceID
        let uid: String
        let transportType: UInt32?
        let relatedDeviceIDs: [AudioDeviceID]
    }

    let directory: AudioDeviceDirectory
    /// The outputs the decks play to, as selected; any thread.
    let deckOutputs: @Sendable () -> [AudioDeviceSelection]
    /// Whether built-in microphones record silence now; any thread.
    var builtInMicrophoneIsOff: @Sendable () -> Bool = { false }

    /// Reads Core Audio, so callers keep it off the main thread.
    func choose(_ selection: AudioDeviceSelection) -> MicInputChoice {
        let query = directory.query
        switch selection {
        case .device(let uid, _):
            let isHeadset = query.deviceID(forUID: uid).map(isDeckHeadsetMicrophone) ?? false
            return MicInputChoice(uid: uid, isDeckHeadsetMicrophone: isHeadset)

        case .systemDefault:
            guard let defaultID = query.defaultInputDeviceID(),
                  let defaultUID = query.uid(of: defaultID), !defaultUID.isEmpty else {
                return MicInputChoice(uid: nil)
            }
            guard isDeckHeadsetMicrophone(defaultID) else {
                return MicInputChoice(uid: defaultUID)
            }
            guard let substitute = substituteInput(excluding: defaultID) else {
                return MicInputChoice(uid: defaultUID, isDeckHeadsetMicrophone: true)
            }
            return MicInputChoice(uid: substitute.uid, skippedUID: defaultUID)
        }
    }

    /// Whether `input` is a Bluetooth microphone of the headset `output`
    /// plays to. Core Audio lists a headset's microphone and speakers as
    /// separate devices that name each other as related devices, and whose
    /// UIDs share the headset's address before the last colon
    /// ("50-1B-6A-3B-4D-71:input", "50-1B-6A-3B-4D-71:output").
    static func isSameHeadset(input: DeviceFacts, output: DeviceFacts) -> Bool {
        guard AudioDeviceInfo.isBluetooth(input.transportType) else { return false }
        if input.id == output.id
            || input.relatedDeviceIDs.contains(output.id)
            || output.relatedDeviceIDs.contains(input.id) {
            return true
        }
        guard let address = headsetAddress(input.uid) else { return false }
        return address == headsetAddress(output.uid)
    }

    /// The UID up to its last colon; nil without one.
    static func headsetAddress(_ uid: String) -> Substring? {
        guard let colon = uid.lastIndex(of: ":"), colon > uid.startIndex else { return nil }
        return uid[..<colon]
    }

    /// Whether an input may stand in for a skipped headset microphone.
    /// Another Bluetooth input would switch its own headset; virtual and
    /// aggregate inputs (loopback, meeting and remote-desktop drivers) are
    /// not microphones, and neither may be an input whose transport is
    /// unknown or cannot be read.
    static func canStandIn(_ transportType: UInt32?) -> Bool {
        switch transportType {
        case nil, kAudioDeviceTransportTypeUnknown,
             kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
             kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate,
             kAudioDeviceTransportTypeAutoAggregate:
            return false
        default:
            return true
        }
    }

    /// Whether this Mac's lid is closed; false on a Mac without one, or if
    /// it cannot be read. A MacBook with Apple silicon or a T2 chip
    /// disconnects its microphone in hardware while the lid is closed.
    static func isLidClosed() -> Bool {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(rootDomain) }
        let state = IORegistryEntryCreateCFProperty(
            rootDomain,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue()
        return (state as? Bool) ?? false
    }

    // MARK: - Core Audio

    private func isDeckHeadsetMicrophone(_ inputID: AudioDeviceID) -> Bool {
        guard let input = facts(inputID), AudioDeviceInfo.isBluetooth(input.transportType) else {
            return false
        }
        return deckOutputIDs().contains { outputID in
            facts(outputID).map { Self.isSameHeadset(input: input, output: $0) } ?? false
        }
    }

    /// Where the decks play now. As in AudioOutputTarget, a selected device
    /// that is not connected plays to the system default.
    private func deckOutputIDs() -> [AudioDeviceID] {
        let query = directory.query
        lazy var defaultOutputID = query.defaultOutputDeviceID()
        var outputIDs: [AudioDeviceID] = []
        for selection in deckOutputs() {
            var outputID: AudioDeviceID?
            if let uid = selection.uid, let deviceID = query.deviceID(forUID: uid),
               query.channelCount(of: deviceID, scope: kAudioDevicePropertyScopeOutput) > 0 {
                outputID = deviceID
            } else {
                outputID = defaultOutputID
            }
            if let outputID, !outputIDs.contains(outputID) {
                outputIDs.append(outputID)
            }
        }
        return outputIDs
    }

    /// The built-in microphone, else the first other input that can stand in.
    private func substituteInput(excluding headsetID: AudioDeviceID) -> AudioDeviceInfo? {
        var candidates = directory.devices().filter {
            $0.hasInput && $0.id != headsetID && Self.canStandIn($0.transportType)
        }
        let isBuiltIn = { (device: AudioDeviceInfo) in device.transportType == kAudioDeviceTransportTypeBuiltIn }
        if candidates.contains(where: isBuiltIn), builtInMicrophoneIsOff() {
            candidates.removeAll(where: isBuiltIn)
        }
        return candidates.first(where: isBuiltIn) ?? candidates.first
    }

    private func facts(_ deviceID: AudioDeviceID) -> DeviceFacts? {
        let query = directory.query
        guard let uid = query.uid(of: deviceID) else { return nil }
        return DeviceFacts(
            id: deviceID,
            uid: uid,
            transportType: query.transportType(of: deviceID),
            relatedDeviceIDs: query.relatedDeviceIDs(of: deviceID)
        )
    }
}
