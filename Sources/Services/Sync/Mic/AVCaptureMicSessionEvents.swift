import Foundation

/// What the session reported, shared by the notification observers (main
/// thread), the sample-buffer delegate and the lifecycle queue.
final class AVCaptureMicSessionEvents: @unchecked Sendable {
    struct FirstBuffer {
        let uptime: UInt64
        /// Why the buffer could not be delivered; nil if it was.
        let unusableReason: String?
    }

    struct State {
        /// Increases with every change, for `wait(whileVersionIs:upTo:)`.
        var version: UInt64 = 0
        var firstBuffer: FirstBuffer?
        var hadRuntimeError = false
        var runtimeError: Error?
        var deviceDisconnected = false
    }

    private let condition = NSCondition()
    private var storage = State()

    var state: State {
        condition.lock()
        defer { condition.unlock() }
        return storage
    }

    func recordFirstBuffer(unusableReason: String?) {
        update { $0.firstBuffer = FirstBuffer(uptime: MicCaptureLog.now(), unusableReason: unusableReason) }
    }

    func recordRuntimeError(_ error: Error?) {
        update { state in
            state.hadRuntimeError = true
            if state.runtimeError == nil {
                state.runtimeError = error
            }
        }
    }

    func recordDisconnect() {
        update { $0.deviceDisconnected = true }
    }

    /// Returns after a change, or after `seconds` at the latest.
    func wait(whileVersionIs version: UInt64, upTo seconds: TimeInterval) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        condition.lock()
        while storage.version == version, condition.wait(until: deadline) {}
        condition.unlock()
    }

    private func update(_ change: (inout State) -> Void) {
        condition.lock()
        change(&storage)
        storage.version &+= 1
        condition.broadcast()
        condition.unlock()
    }
}
