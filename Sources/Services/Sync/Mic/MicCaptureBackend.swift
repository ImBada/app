import AVFoundation
import CoreAudio
import os

enum MicCaptureLog {
    static let logger = Logger(subsystem: "VJDeck", category: "MicCapture")

    static func now() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    static func milliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
    }

    /// Domain and code only, for `.public` logs: a localized description
    /// may name the device.
    static func errorSummary(_ error: Error?) -> String {
        guard let error else { return "no error given" }
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }
}

/// What one microphone open needs from MicCaptureService.
struct MicCaptureOpenRequest {
    let generation: UInt64
    /// The input this open captures, as selected in Settings.
    let selection: AudioDeviceSelection
    /// The input to open for `selection` now; see MicInputChooser. For the
    /// system default this is what the capture follows. Reads Core Audio,
    /// so the backend calls it on its own queues only.
    let chooseInput: @Sendable () -> MicInputChoice
    /// When the service gives up on this start with `startTimedOut`, in
    /// `MicCaptureLog.now()` nanoseconds. An open that cannot succeed should
    /// fail a little earlier with its own error.
    let startDeadline: UInt64
    /// False once the service abandoned this start; a slow open should stop early.
    let isCurrent: @Sendable () -> Bool
    /// Receives mono Float32 buffers, channel 0 of the input, on the
    /// capture's delivery queue, with the host time of their first frame
    /// when known. A buffer is only valid during the call: the backend
    /// reuses it.
    let deliverBuffer: @Sendable (AVAudioPCMBuffer, AVAudioTime?) -> Void
    /// May be called from any thread, also while the open is still running;
    /// must not wait on Core Audio.
    let configurationChanged: @Sendable () -> Void
}

/// One open microphone capture. Passed between threads, but only used on
/// MicCaptureService's lifecycle queue, or by one service's queue at a time
/// when several share it (SharedMicCaptureBackend).
protocol MicCaptureHandle: AnyObject, Sendable {
    /// Stops capture and releases the device. Called exactly once.
    func close()
    /// Called after a configuration change notification: whether capture
    /// must be reopened to keep delivering audio.
    func needsRestartAfterConfigurationChange() -> Bool
    /// What the Auto Sync status says about the microphone. Read after the
    /// open and after each restart check that keeps capture, which may
    /// update it.
    var inputNotice: MicInputNotice? { get }
}

/// Opens microphone captures. `open` is only called on a MicCaptureService's
/// lifecycle queue and may block for as long as Core Audio does. Each service
/// has a queue of its own, so opens may overlap.
protocol MicCaptureBackend: AnyObject, Sendable {
    func open(_ request: MicCaptureOpenRequest) throws -> MicCaptureHandle
    /// Logs device details for diagnostics. Called on a separate serial
    /// queue that nothing waits on, possibly while an open is running, so a
    /// slow device query never delays capture. `selectedDeviceID` is the
    /// selected device's current ID; nil for the system default or when the
    /// selected device is not connected.
    func logDeviceContext(generation: UInt64, selection: AudioDeviceSelection, selectedDeviceID: AudioDeviceID?)
}
