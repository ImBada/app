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

    /// Hands a device to the audio engine (nil: the system default), which
    /// may skip it when it already plays there if `onlyIfNeeded`.
    typealias ApplyDeviceID = (_ deviceID: AudioDeviceID?, _ onlyIfNeeded: Bool) -> Void

    private let applyDeviceID: ApplyDeviceID
    /// What the engine was last given; nil before the first apply.
    private(set) var appliedTarget: AudioOutputTarget?

    init(applyDeviceID: @escaping ApplyDeviceID) {
        self.applyDeviceID = applyDeviceID
    }

    /// Applies `selection` even if its target is unchanged.
    func apply(_ selection: AudioDeviceSelection, snapshot: AudioDeviceSnapshot?) {
        route(selection, snapshot: snapshot, force: true)
    }

    /// Applies `selection` to a newly created audio engine, which usually
    /// started on it.
    func applyToNewEngine(_ selection: AudioDeviceSelection, snapshot: AudioDeviceSnapshot?) {
        route(selection, snapshot: snapshot, force: true, onlyIfNeeded: true)
    }

    /// Applies `selection` only if its target changed: another device was
    /// chosen, or the chosen device connected, disconnected or got a new ID.
    func update(_ selection: AudioDeviceSelection, snapshot: AudioDeviceSnapshot?) {
        route(selection, snapshot: snapshot, force: false)
    }

    private func route(_ selection: AudioDeviceSelection, snapshot: AudioDeviceSnapshot?, force: Bool,
                       onlyIfNeeded: Bool = false) {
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
        applyDeviceID(target.deviceID, onlyIfNeeded)
    }
}

/// The output each open deck plays to, as selected, readable from any
/// thread. Auto Sync reads it on its capture queue to avoid the microphone
/// of a headset a deck plays to (vjdeck/app#16), and checks its microphone
/// again when observers hear of a change. A deck counts from its creation
/// until it stops, loaded or not: it can load media while Auto Sync listens.
final class DeckOutputSelections: @unchecked Sendable {
    typealias Observer = @Sendable () -> Void

    static let shared = DeckOutputSelections()

    private let lock = NSLock()
    private var selectionsByDeck: [UInt64: AudioDeviceSelection] = [:]
    private var lastID: UInt64 = 0
    private var observers: [UInt64: Observer] = [:]
    private var lastObserverID: UInt64 = 0

    /// Adds a deck; returns its key.
    func add(_ selection: AudioDeviceSelection) -> UInt64 {
        lock.lock()
        lastID &+= 1
        let deck = lastID
        selectionsByDeck[deck] = selection
        lock.unlock()
        notifyObservers()
        return deck
    }

    /// Does nothing for a deck that was removed.
    func update(_ deck: UInt64, to selection: AudioDeviceSelection) {
        lock.lock()
        guard let previous = selectionsByDeck[deck], previous != selection else {
            lock.unlock()
            return
        }
        selectionsByDeck[deck] = selection
        lock.unlock()
        notifyObservers()
    }

    func remove(_ deck: UInt64) {
        lock.lock()
        let removed = selectionsByDeck.removeValue(forKey: deck) != nil
        lock.unlock()
        if removed {
            notifyObservers()
        }
    }

    /// A deck's output device may have changed without a new selection: the
    /// system default output changed, or the selected device connected or
    /// disconnected.
    func routesChanged() {
        notifyObservers()
    }

    /// In the order the decks were added.
    func selections() -> [AudioDeviceSelection] {
        lock.lock()
        defer { lock.unlock() }
        return selectionsByDeck.sorted { $0.key < $1.key }.map(\.value)
    }

    /// `observer` runs on the changing thread, outside the lock, after every
    /// change until it is removed. Returns its key.
    func addObserver(_ observer: @escaping Observer) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        lastObserverID &+= 1
        observers[lastObserverID] = observer
        return lastObserverID
    }

    func removeObserver(_ key: UInt64) {
        lock.lock()
        observers[key] = nil
        lock.unlock()
    }

    private func notifyObservers() {
        lock.lock()
        let current = observers.sorted { $0.key < $1.key }.map(\.value)
        lock.unlock()
        for observer in current {
            observer()
        }
    }
}

/// Routes one deck's audio engine to the deck's own output choice, or to the
/// output chosen in Settings when the deck follows it. Choices apply even
/// when unchanged, so picking the current device again re-applies it; device
/// list changes apply only what they changed.
@MainActor
final class DeckAudioOutputController {
    private let router: AudioOutputRouter
    private let outputs: DeckOutputSelections
    /// This deck's key in `outputs`.
    private let outputKey: UInt64
    private var output: DeckAudioOutput = .appDefault
    private var appDefault: AudioDeviceSelection = .systemDefault
    private var snapshot: AudioDeviceSnapshot?
    private var subscriptions: [AnyCancellable] = []
    private var isObserving = false

    /// Both publishers must send their current value on subscription, as
    /// `@Published` does; those values only initialize the controller. The
    /// deck's selection is kept in `outputs` until `stop()`.
    init(
        deviceSnapshots: AnyPublisher<AudioDeviceSnapshot?, Never>,
        appDefault: AnyPublisher<AudioDeviceSelection, Never>,
        outputs: DeckOutputSelections = .shared,
        applyDeviceID: @escaping AudioOutputRouter.ApplyDeviceID
    ) {
        router = AudioOutputRouter(applyDeviceID: applyDeviceID)
        self.outputs = outputs
        outputKey = outputs.add(.systemDefault)
        deviceSnapshots
            .sink { [weak self] in self?.deviceListChanged($0) }
            .store(in: &subscriptions)
        appDefault
            .sink { [weak self] in self?.appDefaultChanged(to: $0) }
            .store(in: &subscriptions)
        isObserving = true
        outputs.update(outputKey, to: selection)
    }

    deinit {
        outputs.remove(outputKey)
    }

    /// What the engine plays to, before resolving against the device list.
    var selection: AudioDeviceSelection {
        output.selection ?? appDefault
    }

    /// The user chose `output` in the deck's menu.
    func select(_ output: DeckAudioOutput) {
        self.output = output
        outputs.update(outputKey, to: selection)
        router.apply(selection, snapshot: snapshot)
    }

    /// A newly created audio engine needs the device even if unchanged:
    /// the choice can have changed while the engine started on another.
    func engineCreated() {
        router.applyToNewEngine(selection, snapshot: snapshot)
    }

    func stop() {
        subscriptions.removeAll()
        isObserving = false
        outputs.remove(outputKey)
    }

    private func deviceListChanged(_ snapshot: AudioDeviceSnapshot?) {
        let previousDefaultOutput = self.snapshot?.defaultOutputDeviceID
        self.snapshot = snapshot
        guard isObserving else { return }
        let previousTarget = router.appliedTarget
        router.update(selection, snapshot: snapshot)
        if router.appliedTarget != previousTarget || snapshot?.defaultOutputDeviceID != previousDefaultOutput {
            outputs.routesChanged()
        }
    }

    private func appDefaultChanged(to selection: AudioDeviceSelection) {
        let previous = appDefault
        appDefault = selection
        guard isObserving, case .appDefault = output else { return }
        outputs.update(outputKey, to: selection)
        // AppSettings re-sends the device when it saves a refreshed name;
        // that is not a new choice and must not interrupt playback.
        guard !selection.isRename(of: previous) else { return }
        router.apply(selection, snapshot: snapshot)
    }
}
