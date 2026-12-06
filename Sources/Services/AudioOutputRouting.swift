import Combine
import CoreAudio
import Foundation
import os

/// Where a deck's audio engine plays, worked out from its output selection
/// and the connected devices.
enum AudioOutputTarget: Equatable {
    /// The system default was chosen.
    case systemDefault
    /// The chosen device, connected under this ID.
    case device(AudioDeviceID)
    /// The chosen device is not connected, so playback stays on the system
    /// default. Carries that default so a change of default applies again.
    case fallback(defaultOutputDeviceID: AudioDeviceID?)

    /// nil when a device was chosen but the device list has not loaded yet.
    static func resolve(
        _ selection: AudioDeviceSelection,
        in snapshot: AudioDeviceSnapshot?
    ) -> AudioOutputTarget? {
        switch selection {
        case .systemDefault:
            return .systemDefault
        case .device(let uid, _):
            guard let snapshot else { return nil }
            if let device = snapshot.device(uid: uid), device.hasOutput {
                return .device(device.id)
            }
            return .fallback(defaultOutputDeviceID: snapshot.defaultOutputDeviceID)
        }
    }

    /// The device for the audio engine; nil means the system default.
    var deviceID: AudioDeviceID? {
        guard case .device(let deviceID) = self else { return nil }
        return deviceID
    }
}

/// Keeps one deck's audio engine on its selected output device without ever
/// changing the selection: while the device is not connected the deck plays
/// to the system default, and it switches back once the device reconnects.
@MainActor
final class AudioOutputRouter {
    private static let logger = Logger(subsystem: "VJDeck", category: "AudioOutput")

    private let applyDeviceID: (AudioDeviceID?) -> Void
    /// What the engine was last given; nil before the first apply.
    private(set) var appliedTarget: AudioOutputTarget?

    /// `applyDeviceID` hands a device to the audio engine (nil: the system default).
    init(applyDeviceID: @escaping (AudioDeviceID?) -> Void) {
        self.applyDeviceID = applyDeviceID
    }

    /// Applies `selection` even if its target is unchanged, as a newly
    /// created audio engine needs.
    func apply(_ selection: AudioDeviceSelection, snapshot: AudioDeviceSnapshot?) {
        route(selection, snapshot: snapshot, force: true)
    }

    /// Applies `selection` only if its target changed: another device was
    /// chosen, or the chosen device connected, disconnected or got a new ID.
    func update(_ selection: AudioDeviceSelection, snapshot: AudioDeviceSnapshot?) {
        route(selection, snapshot: snapshot, force: false)
    }

    private func route(_ selection: AudioDeviceSelection, snapshot: AudioDeviceSnapshot?, force: Bool) {
        guard let target = AudioOutputTarget.resolve(selection, in: snapshot) else {
            // The engine keeps its device until the device list arrives,
            // which then applies the selection.
            appliedTarget = nil
            return
        }
        guard force || target != appliedTarget else { return }
        appliedTarget = target

        let device = selection.uid.map { "device uidHash=\(AudioDeviceLogDescriptor.shortHash($0))" } ?? "system default"
        switch target {
        case .systemDefault:
            Self.logger.notice("Output: system default")
        case .device(let deviceID):
            Self.logger.notice("Output: \(device, privacy: .public) as device \(deviceID, privacy: .public)")
        case .fallback:
            Self.logger.notice("Output: \(device, privacy: .public) is not connected; playing to the system default")
        }
        applyDeviceID(target.deviceID)
    }
}

/// Routes one deck's audio engine to the deck's own output choice, or to the
/// output chosen in Settings when the deck follows it. Choices apply even
/// when unchanged, so picking the current device again re-applies it; device
/// list changes apply only what they changed.
@MainActor
final class DeckAudioOutputController {
    private let router: AudioOutputRouter
    private var output: DeckAudioOutput = .appDefault
    private var appDefault: AudioDeviceSelection = .systemDefault
    private var snapshot: AudioDeviceSnapshot?
    private var subscriptions: [AnyCancellable] = []
    private var isObserving = false

    /// Both publishers must send their current value on subscription, as
    /// `@Published` does; those values only initialize the controller.
    init(
        deviceSnapshots: AnyPublisher<AudioDeviceSnapshot?, Never>,
        appDefault: AnyPublisher<AudioDeviceSelection, Never>,
        applyDeviceID: @escaping (AudioDeviceID?) -> Void
    ) {
        router = AudioOutputRouter(applyDeviceID: applyDeviceID)
        deviceSnapshots
            .sink { [weak self] in self?.deviceListChanged($0) }
            .store(in: &subscriptions)
        appDefault
            .sink { [weak self] in self?.appDefaultChanged(to: $0) }
            .store(in: &subscriptions)
        isObserving = true
    }

    /// What the engine plays to, before resolving against the device list.
    var selection: AudioDeviceSelection {
        output.selection ?? appDefault
    }

    /// The user chose `output` in the deck's menu.
    func select(_ output: DeckAudioOutput) {
        self.output = output
        router.apply(selection, snapshot: snapshot)
    }

    /// A newly created audio engine needs the device even if unchanged.
    func engineCreated() {
        router.apply(selection, snapshot: snapshot)
    }

    func stop() {
        subscriptions.removeAll()
        isObserving = false
    }

    private func deviceListChanged(_ snapshot: AudioDeviceSnapshot?) {
        self.snapshot = snapshot
        guard isObserving else { return }
        router.update(selection, snapshot: snapshot)
    }

    private func appDefaultChanged(to selection: AudioDeviceSelection) {
        let previous = appDefault
        appDefault = selection
        guard isObserving, case .appDefault = output else { return }
        // AppSettings re-sends the device when it saves a refreshed name;
        // that is not a new choice and must not interrupt playback.
        guard !selection.isRename(of: previous) else { return }
        router.apply(selection, snapshot: snapshot)
    }
}
