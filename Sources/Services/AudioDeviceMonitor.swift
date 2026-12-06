import CoreAudio
import Foundation
import os

/// Runs `work` after `delay` seconds.
typealias AudioDeviceRefreshScheduler = @Sendable (_ delay: TimeInterval, _ work: DispatchWorkItem) -> Void

/// Keeps the connected audio devices for the UI and output routing. Core
/// Audio is queried on a private queue at launch and whenever the device
/// list or the default output changes, so readers on the main thread never
/// wait on the HAL.
@MainActor
final class AudioDeviceMonitor: ObservableObject {
    static let shared = AudioDeviceMonitor(directory: .system, observesSystemChanges: true)

    /// nil until the first query finishes.
    @Published private(set) var snapshot: AudioDeviceSnapshot?

    private let refresher: AudioDeviceSnapshotRefresher

    /// Without `observesSystemChanges`, only `refresh()` and
    /// `deviceListChanged()` query the devices again. Listeners stay
    /// registered for the life of the process, so only the shared monitor
    /// observes. `scheduleFollowUp` runs the later refreshes after a
    /// device-list change; by default on the query queue.
    init(
        directory: AudioDeviceDirectory,
        observesSystemChanges: Bool,
        scheduleFollowUp: AudioDeviceRefreshScheduler? = nil
    ) {
        refresher = AudioDeviceSnapshotRefresher(directory: directory, scheduleFollowUp: scheduleFollowUp)
        refresher.start(observingSystemChanges: observesSystemChanges) { [weak self] snapshot in
            self?.publish(snapshot)
        }
    }

    /// Queries the devices again off the main thread and publishes the result.
    func refresh() {
        refresher.scheduleRefresh()
    }

    /// What Core Audio's device-list notification does: refreshes now and
    /// again 1 and 3 seconds later.
    func deviceListChanged() {
        refresher.refreshAfterDeviceListChange()
    }

    private func publish(_ snapshot: AudioDeviceSnapshot) {
        guard snapshot != self.snapshot else { return }
        self.snapshot = snapshot
    }
}

/// Runs the monitor's Core Audio queries on one serial queue. A change that
/// arrives while a refresh is still queued shares that refresh.
private final class AudioDeviceSnapshotRefresher: @unchecked Sendable {
    typealias Delivery = @MainActor @Sendable (AudioDeviceSnapshot) -> Void

    /// Seconds after a device-list change to query again. A device can join
    /// the list before its streams or name are ready (Bluetooth headsets
    /// often do), and no further list change says when they are.
    static let followUpDelays: [TimeInterval] = [1, 3]

    private static let logger = Logger(subsystem: "VJDeck", category: "AudioDevices")

    private let directory: AudioDeviceDirectory
    private let queue: DispatchQueue
    private let scheduleFollowUp: AudioDeviceRefreshScheduler
    private let lock = NSLock()
    private var refreshQueued = false
    private var followUps: [DispatchWorkItem] = []
    private var deliver: Delivery?

    init(directory: AudioDeviceDirectory, scheduleFollowUp: AudioDeviceRefreshScheduler?) {
        self.directory = directory
        let queue = DispatchQueue(label: "VJDeck.AudioDeviceMonitor", qos: .userInitiated)
        self.queue = queue
        self.scheduleFollowUp = scheduleFollowUp ?? { delay, work in
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func start(observingSystemChanges: Bool, deliver: @escaping Delivery) {
        lock.lock()
        self.deliver = deliver
        lock.unlock()

        if observingSystemChanges {
            queue.async { [self] in
                addSystemListeners()
            }
        }
        scheduleRefresh()
    }

    func scheduleRefresh() {
        lock.lock()
        guard !refreshQueued else {
            lock.unlock()
            return
        }
        refreshQueued = true
        lock.unlock()

        queue.async { [self] in
            lock.lock()
            // Cleared before querying, so a change during the query refreshes again.
            refreshQueued = false
            let deliver = self.deliver
            lock.unlock()

            let snapshot = directory.snapshot()
            // The main queue keeps the refreshes' order.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    deliver?(snapshot)
                }
            }
        }
    }

    /// Refreshes now and after each of `followUpDelays`. Another change
    /// replaces the pending follow-ups, so a burst of changes queries a few
    /// times after the last one instead of piling up.
    func refreshAfterDeviceListChange() {
        scheduleRefresh()
        let work = Self.followUpDelays.map { _ in
            DispatchWorkItem { [weak self] in self?.scheduleRefresh() }
        }
        lock.lock()
        let replaced = followUps
        followUps = work
        lock.unlock()

        replaced.forEach { $0.cancel() }
        for (delay, item) in zip(Self.followUpDelays, work) {
            scheduleFollowUp(delay, item)
        }
    }

    /// Refresh queue only; listener blocks run there too.
    private func addSystemListeners() {
        let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice]
        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                queue
            ) { [weak self] _, _ in
                if selector == kAudioHardwarePropertyDevices {
                    self?.refreshAfterDeviceListChange()
                } else {
                    self?.scheduleRefresh()
                }
            }
            if status != noErr {
                Self.logger.error("Could not observe audio device changes (selector \(selector, privacy: .public)): OSStatus \(status, privacy: .public)")
            }
        }
    }
}
