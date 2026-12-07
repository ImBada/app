import CoreAudio
import Foundation
import os

/// Tells the captures that follow the system default when Core Audio's
/// default input device changes.
///
/// The Core Audio listener is added once per process and never removed.
/// Swift bridges a closure to a new block each time it is passed, so
/// `AudioObjectRemovePropertyListenerBlock` never matches the block that was
/// added: it returns noErr and the listener stays, with its queue. Captures
/// subscribe and unsubscribe here instead.
final class DefaultInputChangeForwarder: @unchecked Sendable {
    typealias Subscription = UInt64

    /// Listens to Core Audio from its first subscription on.
    static let shared = DefaultInputChangeForwarder(listensToCoreAudio: true)

    private struct Subscriber {
        let generation: UInt64
        let callback: @Sendable () -> Void
    }

    private let listensToCoreAudio: Bool
    private let queue = DispatchQueue(label: "VJDeck.MicCapture.defaultInput", qos: .userInitiated)
    /// Guards `subscribers` and `lastSubscription`, and is held while the
    /// callbacks run.
    private let lock = NSLock()
    private var subscribers: [Subscription: Subscriber] = [:]
    private var lastSubscription: Subscription = 0
    /// Guards `isListening`. Separate from `lock` so a slow Core Audio call
    /// never holds up a change being forwarded.
    private let registrationLock = NSLock()
    private var isListening = false

    /// Without `listensToCoreAudio` only `forward()` calls the subscribers.
    init(listensToCoreAudio: Bool = false) {
        self.listensToCoreAudio = listensToCoreAudio
    }

    var subscriberCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscribers.count
    }

    /// `callback` runs on a private queue, never the main thread. It must
    /// not subscribe or unsubscribe.
    func subscribe(generation: UInt64, _ callback: @escaping @Sendable () -> Void) -> Subscription {
        if listensToCoreAudio {
            startListening(generation: generation)
        }
        lock.lock()
        defer { lock.unlock() }
        lastSubscription &+= 1
        subscribers[lastSubscription] = Subscriber(generation: generation, callback: callback)
        return lastSubscription
    }

    /// No callback of this subscription runs after this returns.
    func unsubscribe(_ subscription: Subscription) {
        lock.lock()
        subscribers[subscription] = nil
        lock.unlock()
    }

    /// Calls every subscriber. The callbacks run under the lock, so
    /// `unsubscribe` waits for one that is running.
    func forward() {
        lock.lock()
        defer { lock.unlock() }
        guard !subscribers.isEmpty else { return }
        let generations = subscribers.values.map(\.generation).sorted()
        MicCaptureLog.logger.notice("Default input device changed; notifying gen \(generations.map(String.init).joined(separator: ", "), privacy: .public)")
        for subscriber in subscribers.values {
            subscriber.callback()
        }
    }

    private func startListening(generation: UInt64) {
        registrationLock.lock()
        defer { registrationLock.unlock() }
        guard !isListening else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue
        ) { [weak self] _, _ in
            self?.forward()
        }
        if status == noErr {
            isListening = true
            MicCaptureLog.logger.notice("[gen \(generation, privacy: .public)] Watching the default input device")
        } else {
            // The next subscription tries again.
            MicCaptureLog.logger.error("[gen \(generation, privacy: .public)] Could not watch the default input device: OSStatus \(status, privacy: .public)")
        }
    }
}
