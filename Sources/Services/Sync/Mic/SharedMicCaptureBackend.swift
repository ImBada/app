import AVFoundation
import os

/// Lets every MicCaptureService hear one microphone capture: each deck's Auto Sync has a service of
/// its own, and so have the effects that react to the microphone (#131). The first open of an input
/// opens it, later ones join, and it closes with the last of them, so a service that stops or
/// changes its input leaves the others their audio.
///
/// A capture that needs a restart takes no one new: the services on it are told to check their
/// input and leave it, and the first to open again opens the next capture for all.
final class SharedMicCaptureBackend: MicCaptureBackend, @unchecked Sendable {
    static let shared = SharedMicCaptureBackend(AVCaptureSessionMicBackend())

    /// A capture that sent nothing for this long has stalled without a notification: a service that
    /// opens, such as Auto Sync's restart after its watchdog, gets a new one.
    static let stallTime: TimeInterval = 1
    /// How long an open waits for the input's last capture to close.
    static let closeWait: TimeInterval = 2
    /// With less left before its deadline an open cannot tell why it fails, so it fails with the
    /// reason of the one it waited for.
    static let leastOpenTime = AVCaptureSessionMicBackend.deadlineMargin + AVCaptureSessionMicBackend.minimumFirstBufferWait
    private static let waitStep: TimeInterval = 0.05

    /// One service on a capture, from its open's beginning to its close.
    private final class Listener: Sendable {
        let request: MicCaptureOpenRequest

        init(_ request: MicCaptureOpenRequest) {
            self.request = request
        }
    }

    private final class Capture: @unchecked Sendable {
        enum Phase {
            case opening
            case open(MicCaptureHandle)
            case closing
            /// Closed, or never opened for this reason.
            case ended(Error?)
        }

        /// Guarded by `state`, like the rest but `handleLock`.
        var phase = Phase.opening
        var listeners: [Listener] = []
        /// Not to be joined, and to be left by those on it.
        var isRetired = false
        var notice: MicInputNotice?
        /// When it last sent audio, or opened, in `MicCaptureLog.now()` nanoseconds.
        var lastBufferAt: UInt64 = 0
        /// The input changed and no service has checked it since: one that joins checks too, in case
        /// those told of the change leave before they do.
        var needsCheck = false
        /// Until when others wait for its open or close to end.
        var settlesBy: UInt64
        /// Held over the handle's calls, which services make on queues of their own. They may block
        /// in Core Audio, so nothing else waits for it.
        let handleLock = NSLock()

        init(settlesBy: UInt64) {
            self.settlesBy = settlesBy
        }
    }

    /// A service's hold on the capture.
    private final class Handle: MicCaptureHandle, @unchecked Sendable {
        private let backend: SharedMicCaptureBackend
        private let capture: Capture
        private let listener: Listener

        init(backend: SharedMicCaptureBackend, capture: Capture, listener: Listener) {
            self.backend = backend
            self.capture = capture
            self.listener = listener
        }

        func close() { backend.leave(capture, listener) }
        func needsRestartAfterConfigurationChange() -> Bool { backend.needsRestart(capture, for: listener) }
        var inputNotice: MicInputNotice? { backend.notice(of: capture) }
    }

    private let backend: MicCaptureBackend
    /// Guards what follows and the captures' state; never held across Core Audio or a callback.
    /// Signaled when a capture opened, failed or closed.
    private let state = NSCondition()
    /// The capture to join for each selection.
    private var captures: [AudioDeviceSelection: Capture] = [:]

    init(_ backend: MicCaptureBackend) {
        self.backend = backend
    }

    // MARK: Open

    func open(_ request: MicCaptureOpenRequest) throws -> MicCaptureHandle {
        let listener = Listener(request)
        while true {
            guard request.isCurrent() else { throw CancellationError() }
            let (capture, opens, left) = place(listener)
            left.forEach { $0.request.configurationChanged() }
            if opens {
                try openShared(capture, for: request)
                return Handle(backend: self, capture: capture, listener: listener)
            }
            if try waitUntilOpen(capture, for: listener) {
                MicCaptureLog.logger.notice("[gen \(request.generation, privacy: .public)] Joined the open microphone capture")
                return Handle(backend: self, capture: capture, listener: listener)
            }
        }
    }

    /// Puts the listener on the input's capture, or on a new one it has to open. Also returns the
    /// listeners to tell of a capture that turned out to have stalled.
    private func place(_ listener: Listener) -> (capture: Capture, opens: Bool, left: [Listener]) {
        state.lock()
        defer { state.unlock() }
        let selection = listener.request.selection
        let now = MicCaptureLog.now()
        var left: [Listener] = []
        if let capture = captures[selection] {
            let isUsable: Bool
            if case .open = capture.phase {
                isUsable = Double(now &- min(capture.lastBufferAt, now)) / 1_000_000_000 < Self.stallTime
            } else {
                // One whose open or close is stuck in Core Audio is not waited for any longer.
                isUsable = now < capture.settlesBy
            }
            if isUsable {
                capture.listeners.append(listener)
                return (capture, false, [])
            }
            left = retireLocked(capture)
        }
        let capture = Capture(settlesBy: listener.request.startDeadline)
        capture.listeners = [listener]
        captures[selection] = capture
        return (capture, true, left)
    }

    /// Opens the capture for everyone on it. It goes on while any of them wants it.
    private func openShared(_ capture: Capture, for request: MicCaptureOpenRequest) throws {
        do {
            let handle = try backend.open(MicCaptureOpenRequest(
                generation: request.generation,
                selection: request.selection,
                chooseInput: request.chooseInput,
                startDeadline: request.startDeadline,
                isCurrent: { [self] in listeners(of: capture).contains { $0.request.isCurrent() } },
                deliverBuffer: { [self] buffer, time in
                    for listener in listeners(of: capture, hearing: true) { listener.request.deliverBuffer(buffer, time) }
                },
                configurationChanged: { [self] in
                    state.lock()
                    capture.needsCheck = true
                    let listeners = capture.listeners
                    state.unlock()
                    listeners.forEach { $0.request.configurationChanged() }
                }
            ))
            let notice = handle.inputNotice
            state.lock()
            capture.phase = .open(handle)
            capture.notice = notice
            capture.lastBufferAt = MicCaptureLog.now()
            state.broadcast()
            state.unlock()
        } catch {
            end(capture, error)
            throw error
        }
    }

    /// Whether the capture the listener joined is open; false when it has to be placed again.
    private func waitUntilOpen(_ capture: Capture, for listener: Listener) throws -> Bool {
        while true {
            // Asks the service, so without the lock.
            let isCurrent = listener.request.isCurrent()
            state.lock()
            if isCurrent, case .open = capture.phase, !capture.isRetired {
                let needsCheck = capture.needsCheck
                state.unlock()
                if needsCheck { listener.request.configurationChanged() }
                return true
            }
            let now = MicCaptureLog.now()
            var hasEnded = capture.isRetired || now >= capture.settlesBy
            var failure: Error?
            if case .ended(let error) = capture.phase {
                hasEnded = true
                failure = error is CancellationError ? nil : error
            }
            guard isCurrent, !hasEnded else {
                state.unlock()
                // The last to leave an open capture closes it.
                leave(capture, listener)
                if !isCurrent { throw CancellationError() }
                let deadline = listener.request.startDeadline
                if let failure, deadline < now + UInt64(Self.leastOpenTime * 1_000_000_000) { throw failure }
                return false
            }
            state.wait(until: Date(timeIntervalSinceNow: Self.waitStep))
            state.unlock()
        }
    }

    func logDeviceContext(generation: UInt64, selection: AudioDeviceSelection, selectedDeviceID: AudioDeviceID?) {
        backend.logDeviceContext(generation: generation, selection: selection, selectedDeviceID: selectedDeviceID)
    }

    // MARK: While open

    private func listeners(of capture: Capture, hearing: Bool = false) -> [Listener] {
        state.lock()
        defer { state.unlock() }
        if hearing { capture.lastBufferAt = MicCaptureLog.now() }
        return capture.listeners
    }

    private func notice(of capture: Capture) -> MicInputNotice? {
        state.lock()
        defer { state.unlock() }
        return capture.notice
    }

    private func needsRestart(_ capture: Capture, for listener: Listener) -> Bool {
        capture.handleLock.lock()
        defer { capture.handleLock.unlock() }
        state.lock()
        guard !capture.isRetired, case .open(let handle) = capture.phase else {
            state.unlock()
            return true
        }
        capture.needsCheck = false
        state.unlock()
        let needsRestart = handle.needsRestartAfterConfigurationChange()
        let notice = handle.inputNotice
        state.lock()
        capture.notice = notice
        let left = needsRestart ? retireLocked(capture).filter { $0 !== listener } : []
        state.unlock()
        // One that joined after the change has no check of its own coming.
        left.forEach { $0.request.configurationChanged() }
        return needsRestart
    }

    /// `state` must be held. Returns the listeners, to be told without it.
    private func retireLocked(_ capture: Capture) -> [Listener] {
        guard !capture.isRetired else { return [] }
        capture.isRetired = true
        captures = captures.filter { $0.value !== capture }
        state.broadcast()
        return capture.listeners
    }

    // MARK: Close

    /// The last listener to leave closes the capture. An open of the same input waits for that, as
    /// it did behind the close on a service's own queue.
    private func leave(_ capture: Capture, _ listener: Listener) {
        state.lock()
        capture.listeners.removeAll { $0 === listener }
        guard capture.listeners.isEmpty, case .open(let handle) = capture.phase else {
            state.unlock()
            return
        }
        capture.phase = .closing
        capture.settlesBy = MicCaptureLog.now() + UInt64(Self.closeWait * 1_000_000_000)
        state.unlock()
        capture.handleLock.lock()
        handle.close()
        capture.handleLock.unlock()
        end(capture, nil)
    }

    private func end(_ capture: Capture, _ error: Error?) {
        state.lock()
        capture.phase = .ended(error)
        captures = captures.filter { $0.value !== capture }
        state.broadcast()
        state.unlock()
    }
}
