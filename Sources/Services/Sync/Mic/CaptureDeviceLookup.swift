import AVFoundation
import os

/// Waits for AVFoundation to list an input that Core Audio has.
/// AVFoundation lists a device some time after Core Audio does, e.g. right
/// after a Bluetooth headset reconnects, and only learns about it while the
/// main run loop runs. Generic over the device so tests can run it on a
/// simulated clock.
struct CaptureDeviceLookup<Device> {
    enum Target {
        /// A device selected in Settings. The wait ends early once Core
        /// Audio no longer has it.
        case selected(uid: String)
        /// The input the system default leads to (see `defaultInputUID`),
        /// which had this UID when the open began. The wait follows it when
        /// it moves.
        case systemDefault(uid: String)
    }

    enum Outcome {
        /// `uid` is the device's; for the system default it can differ from
        /// the target's.
        case found(Device, uid: String)
        /// AVFoundation did not list `uid` by the deadline, though Core Audio
        /// still has it.
        case notListed(uid: String)
        /// Core Audio no longer has the selected device.
        case disconnected
    }

    static var pollInterval: TimeInterval { 0.05 }
    /// How often the wait checks Core Audio for a selected device that
    /// disconnected or a default input that moved.
    static var recheckInterval: TimeInterval { 0.5 }

    /// AVFoundation's connected device with this UID, if it lists one.
    let device: (String) -> Device?
    /// The UID of the input the system default leads to: Core Audio's
    /// default input, or the one MicInputChooser opens in its place.
    let defaultInputUID: () -> String?
    /// Whether Core Audio has a device with this UID.
    let coreAudioHasDevice: (String) -> Bool
    /// In `MicCaptureLog.now()` nanoseconds.
    let now: () -> UInt64
    let sleep: (TimeInterval) -> Void

    func wait(
        for target: Target,
        until deadline: UInt64,
        generation: UInt64,
        isCurrent: () -> Bool
    ) throws -> Outcome {
        let logger = MicCaptureLog.logger
        var uid: String
        let followsDefault: Bool
        switch target {
        case .selected(let selected):
            uid = selected
            followsDefault = false
        case .systemDefault(let initial):
            uid = initial
            followsDefault = true
        }
        let began = now()
        var nextRecheck = began + Self.nanoseconds(Self.recheckInterval)
        var isWaiting = false

        while true {
            guard isCurrent() else { throw CancellationError() }
            if let device = device(uid) {
                if isWaiting {
                    logger.notice("[gen \(generation, privacy: .public)] AVFoundation listed the input after \(Self.milliseconds(now() &- began), format: .fixed(precision: 1), privacy: .public) ms")
                }
                return .found(device, uid: uid)
            }

            let time = now()
            if time >= nextRecheck || time >= deadline {
                nextRecheck = time + Self.nanoseconds(Self.recheckInterval)
                if !followsDefault {
                    guard coreAudioHasDevice(uid) else {
                        logger.error("[gen \(generation, privacy: .public)] The selected input uidHash=\(AudioDeviceLogDescriptor.shortHash(uid), privacy: .public) disconnected after \(Self.milliseconds(time &- began), format: .fixed(precision: 1), privacy: .public) ms, before AVFoundation listed it")
                        return .disconnected
                    }
                } else if let current = defaultInputUID(), current != uid {
                    // Opening the old default could take a Bluetooth headset
                    // into its call profile for nothing.
                    logger.notice("[gen \(generation, privacy: .public)] System default input moved to uidHash=\(AudioDeviceLogDescriptor.shortHash(current), privacy: .public) while waiting; looking it up instead")
                    uid = current
                    continue
                }
            }
            guard time < deadline else {
                logger.notice("[gen \(generation, privacy: .public)] AVFoundation still does not list uidHash=\(AudioDeviceLogDescriptor.shortHash(uid), privacy: .public) after \(Self.milliseconds(time &- began), format: .fixed(precision: 1), privacy: .public) ms")
                return .notListed(uid: uid)
            }
            if !isWaiting {
                isWaiting = true
                logger.notice("[gen \(generation, privacy: .public)] AVFoundation does not list uidHash=\(AudioDeviceLogDescriptor.shortHash(uid), privacy: .public) yet; waiting up to \(Self.milliseconds(deadline - time), format: .fixed(precision: 0), privacy: .public) ms")
            }
            sleep(min(Self.pollInterval, Double(deadline - time) / 1_000_000_000))
        }
    }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        UInt64(seconds * 1_000_000_000)
    }

    private static func milliseconds(_ nanoseconds: UInt64) -> Double {
        Double(nanoseconds) / 1_000_000
    }
}

extension CaptureDeviceLookup where Device == AVCaptureDevice {
    /// AVFoundation and Core Audio, on the real clock. A system default
    /// lookup follows `systemDefaultUID`.
    static func system(systemDefaultUID: @escaping () -> String?) -> CaptureDeviceLookup<AVCaptureDevice> {
        CaptureDeviceLookup(
            device: listedDevice(uid:),
            defaultInputUID: systemDefaultUID,
            coreAudioHasDevice: { AudioDeviceProperties.deviceID(forUID: $0) != nil },
            now: { MicCaptureLog.now() },
            sleep: { Thread.sleep(forTimeInterval: $0) }
        )
    }

    /// AVFoundation's connected device with this UID, if it lists one.
    static func listedDevice(uid: String) -> AVCaptureDevice? {
        guard let device = AVCaptureDevice(uniqueID: uid), device.isConnected else { return nil }
        return device
    }
}
