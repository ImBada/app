import AVFoundation
import CoreAudio
import CryptoKit

/// Read-only Core Audio device queries. These can block while the HAL is busy,
/// so callers keep them off the main thread.
enum AudioDeviceProperties {
    static func defaultInputDeviceID() -> AudioDeviceID? {
        defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
    }

    static func defaultOutputDeviceID() -> AudioDeviceID? {
        defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    /// The default input device's UID; nil if there is none or it cannot be read.
    static func defaultInputDeviceUID() -> String? {
        defaultInputDeviceID().flatMap { stringProperty(kAudioDevicePropertyDeviceUID, for: $0) }
    }

    /// Every audio device Core Audio currently knows, inputs and outputs alike.
    static func deviceIDs() -> [AudioDeviceID] {
        objectIDs(kAudioHardwarePropertyDevices, of: AudioObjectID(kAudioObjectSystemObject))
    }

    /// The devices Core Audio groups with this one, such as a headset's
    /// input and output; usually includes the device itself.
    static func relatedDeviceIDs(for deviceID: AudioDeviceID) -> [AudioDeviceID] {
        objectIDs(kAudioDevicePropertyRelatedDevices, of: deviceID)
    }

    /// The current ID of the device with this UID; nil if none is connected.
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var qualifier = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)

        // An unknown UID succeeds with kAudioObjectUnknown.
        let status = withUnsafeMutablePointer(to: &qualifier) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                qualifier,
                &size,
                &deviceID
            )
        }
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }

    /// Total channels in the device's input or output streams; nil if unreadable.
    static func channelCount(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> AVAudioChannelCount? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )

        var bufferListSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &bufferListSize) == noErr else {
            return nil
        }
        guard bufferListSize > 0 else { return 0 }

        let rawBufferList = UnsafeMutableRawPointer.allocate(
            byteCount: Int(bufferListSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBufferList.deallocate() }

        let bufferList = rawBufferList.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &bufferListSize, bufferList) == noErr else {
            return nil
        }

        let channelCount = UnsafeMutableAudioBufferListPointer(bufferList).reduce(UInt32(0)) {
            $0 + $1.mNumberChannels
        }
        return AVAudioChannelCount(channelCount)
    }

    static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var sampleRate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &sampleRate)
        return status == noErr && sampleRate.isFinite && sampleRate > 0 ? Double(sampleRate) : nil
    }

    static func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        var transportType = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
        return status == noErr ? transportType : nil
    }

    static func stringProperty(
        _ selector: AudioObjectPropertySelector,
        for deviceID: AudioDeviceID
    ) -> String? {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    /// An AudioObjectID array property; empty if it cannot be read.
    private static func objectIDs(
        _ selector: AudioObjectPropertySelector,
        of object: AudioObjectID
    ) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        var objectIDs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &objectIDs) == noErr else {
            return []
        }
        // The list can shrink between the two calls.
        return Array(objectIDs.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr && deviceID != 0 ? deviceID : nil
    }
}

/// Describes an audio device for logs without identifying its owner. Device
/// names often contain people's names and Bluetooth UIDs contain MAC
/// addresses, so `name` must be logged `.private` and the UID only appears as
/// a keyed hash. `details` holds non-identifying fields for `.public` logging.
struct AudioDeviceLogDescriptor {
    /// Random per process: UID hashes correlate within one session only and
    /// cannot be reversed by enumerating MAC addresses.
    private static let uidHashKey = SymmetricKey(size: .bits256)

    let name: String
    let details: String

    /// Reads the device's properties; call off the main thread.
    init(_ deviceID: AudioDeviceID, defaultInputID: AudioDeviceID?, defaultOutputID: AudioDeviceID?) {
        name = AudioDeviceProperties.stringProperty(kAudioObjectPropertyName, for: deviceID) ?? "?"

        let transport = AudioDeviceProperties.transportType(for: deviceID).map(Self.transportName) ?? "unknown"
        let inputChannels = AudioDeviceProperties.channelCount(for: deviceID, scope: kAudioDevicePropertyScopeInput)
        let outputChannels = AudioDeviceProperties.channelCount(for: deviceID, scope: kAudioDevicePropertyScopeOutput)
        let sampleRate = AudioDeviceProperties.nominalSampleRate(for: deviceID)
        let uidHash = AudioDeviceProperties.stringProperty(kAudioDevicePropertyDeviceUID, for: deviceID)
            .map(Self.shortHash) ?? "none"

        details = [
            "id=\(deviceID)",
            "transport=\(transport)",
            "in=\(inputChannels.map(String.init) ?? "?")ch",
            "out=\(outputChannels.map(String.init) ?? "?")ch",
            "rate=\(sampleRate.map { String(format: "%.0f", $0) } ?? "?")Hz",
            "defaultIn=\(defaultInputID == deviceID)",
            "defaultOut=\(defaultOutputID == deviceID)",
            "uidHash=\(uidHash)"
        ].joined(separator: " ")
    }

    static func transportName(_ transportType: UInt32) -> String {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth: return "Bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "BluetoothLE"
        case kAudioDeviceTransportTypeBuiltIn: return "BuiltIn"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeAutoAggregate: return "AutoAggregate"
        default: return "other(\(fourCharacterCode(transportType)))"
        }
    }

    /// First 8 hex characters of HMAC-SHA256(`value`) under the per-process key.
    static func shortHash(_ value: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: uidHashKey)
            .prefix(4)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func fourCharacterCode(_ value: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else {
            return String(format: "0x%08x", value)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
