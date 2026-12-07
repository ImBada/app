import AVFoundation
import CoreAudio
import QuartzCore
import os

// Auto Sync only needs a stable mono stream for recognition, so this uses
// lightweight linear interpolation instead of AVAudioConverter. It avoids
// device-specific converter setup failures, but is not playback-quality SRC.
private final class MicrophoneSampleRateConverter {
    private static let outputFramePadding: AVAudioFrameCount = 512

    private let sourceStep: Double
    private var nextSourceFramePosition: Double = 0
    private var previousInputSample: Float?
    private var outputSamples: [Float] = []

    init?(inputFormat: AVAudioFormat, targetSampleRate: Double, expectedInputFrameCapacity: AVAudioFrameCount) {
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0,
              targetSampleRate.isFinite, targetSampleRate > 0 else {
            return nil
        }

        self.sourceStep = inputFormat.sampleRate / targetSampleRate
        self.outputSamples.reserveCapacity(Int(Self.outputFrameCapacity(
            forInputFrames: expectedInputFrameCapacity,
            inputSampleRate: inputFormat.sampleRate,
            targetSampleRate: targetSampleRate
        )))
    }

    func convert(_ inputBuffer: AVAudioPCMBuffer, append: (UnsafeBufferPointer<Float>) -> Void) {
        let frameLength = Int(inputBuffer.frameLength)
        guard frameLength > 0, let channelData = inputBuffer.floatChannelData?[0] else { return }

        let inputSamples = UnsafeBufferPointer(start: channelData, count: frameLength)
        outputSamples.removeAll(keepingCapacity: true)

        while nextSourceFramePosition < Double(frameLength) {
            guard let sample = interpolatedSample(at: nextSourceFramePosition, in: inputSamples) else {
                break
            }
            outputSamples.append(sample)
            nextSourceFramePosition += sourceStep
        }

        nextSourceFramePosition -= Double(frameLength)
        previousInputSample = inputSamples[frameLength - 1]

        guard !outputSamples.isEmpty else { return }
        outputSamples.withUnsafeBufferPointer { append($0) }
    }

    private func interpolatedSample(at position: Double, in inputSamples: UnsafeBufferPointer<Float>) -> Float? {
        if position < 0 {
            guard let previousInputSample, let firstSample = inputSamples.first else { return nil }
            let fraction = min(max(position + 1, 0), 1)
            return Self.interpolate(previousInputSample, firstSample, fraction: fraction)
        }

        let lowerIndex = Int(position)
        guard lowerIndex < inputSamples.count else { return nil }

        let fraction = position - Double(lowerIndex)
        if lowerIndex + 1 < inputSamples.count {
            return Self.interpolate(inputSamples[lowerIndex], inputSamples[lowerIndex + 1], fraction: fraction)
        }

        return fraction == 0 ? inputSamples[lowerIndex] : nil
    }

    private static func interpolate(_ lower: Float, _ upper: Float, fraction: Double) -> Float {
        lower + (upper - lower) * Float(fraction)
    }

    private static func outputFrameCapacity(
        forInputFrames inputFrames: AVAudioFrameCount,
        inputSampleRate: Double,
        targetSampleRate: Double
    ) -> AVAudioFrameCount {
        let ratio = targetSampleRate / inputSampleRate
        let convertedFrames = Int(ceil(Double(inputFrames) * ratio))
        return AVAudioFrameCount(max(1, convertedFrames + Int(outputFramePadding)))
    }
}

/// One per capture, used only from that capture's buffer callback, which
/// the backend invokes serially.
private final class MicrophoneCaptureProcessor: @unchecked Sendable {
    private static let sampleRateTolerance: Double = 0.5

    private let targetSampleRate: Double
    private let expectedInputFrameCapacity: AVAudioFrameCount
    private let outputFormat: AVAudioFormat
    private var converter: MicrophoneSampleRateConverter?
    private var converterSampleRate: Double?
    private var loggedSampleRate: Double?
    private var loggedChannelCount: AVAudioChannelCount?

    init(targetSampleRate: Double, expectedInputFrameCapacity: AVAudioFrameCount) {
        self.targetSampleRate = targetSampleRate
        self.expectedInputFrameCapacity = expectedInputFrameCapacity
        self.outputFormat = AVAudioFormat(
            standardFormatWithSampleRate: targetSampleRate,
            channels: 1
        )!
    }

    func process(
        _ buffer: AVAudioPCMBuffer,
        at audioTime: AVAudioTime?,
        deliver: (AVAudioPCMBuffer, AVAudioTime?) -> Void
    ) {
        let format = buffer.format
        guard format.sampleRate.isFinite, format.sampleRate > 0,
              format.channelCount > 0 else {
            return
        }

        if loggedChannelCount != format.channelCount ||
            loggedSampleRate.map({ abs($0 - format.sampleRate) >= Self.sampleRateTolerance }) ?? true {
            loggedChannelCount = format.channelCount
            loggedSampleRate = format.sampleRate
            MicCaptureLog.logger.notice("Capture buffer format: \(format.channelCount, privacy: .public)ch @ \(format.sampleRate, privacy: .public)Hz")
        }

        if abs(format.sampleRate - targetSampleRate) >= 0.5 {
            if converterSampleRate != format.sampleRate {
                converter = MicrophoneSampleRateConverter(
                    inputFormat: format,
                    targetSampleRate: targetSampleRate,
                    expectedInputFrameCapacity: expectedInputFrameCapacity
                )
                converterSampleRate = converter == nil ? nil : format.sampleRate
            }
            converter?.convert(buffer) { [outputFormat] convertedSamples in
                Self.deliverBuffer(
                    samples: convertedSamples,
                    format: outputFormat,
                    audioTime: audioTime.flatMap { Self.convertedAudioTime($0, targetSampleRate: targetSampleRate) },
                    deliver: deliver
                )
            }
            return
        }

        converter = nil
        converterSampleRate = nil
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channelData = buffer.floatChannelData?[0] else { return }
        Self.deliverBuffer(
            samples: UnsafeBufferPointer(start: channelData, count: frameCount),
            format: outputFormat,
            audioTime: audioTime.flatMap { Self.convertedAudioTime($0, targetSampleRate: targetSampleRate) },
            deliver: deliver
        )
    }

    private static func deliverBuffer(
        samples: UnsafeBufferPointer<Float>,
        format: AVAudioFormat,
        audioTime: AVAudioTime?,
        deliver: (AVAudioPCMBuffer, AVAudioTime?) -> Void
    ) {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(samples.count)
              ), let destination = buffer.floatChannelData?[0] else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        destination.update(from: samples.baseAddress!, count: samples.count)
        deliver(buffer, audioTime)
    }

    private static func convertedAudioTime(
        _ audioTime: AVAudioTime,
        targetSampleRate: Double
    ) -> AVAudioTime? {
        if audioTime.isHostTimeValid {
            return AVAudioTime(hostTime: audioTime.hostTime)
        }
        guard audioTime.isSampleTimeValid,
              audioTime.sampleRate.isFinite,
              audioTime.sampleRate > 0 else {
            return nil
        }
        let convertedSampleTime = AVAudioFramePosition(
            (Double(audioTime.sampleTime) * targetSampleRate / audioTime.sampleRate).rounded()
        )
        return AVAudioTime(sampleTime: convertedSampleTime, atRate: targetSampleRate)
    }
}

/// Owns the microphone capture lifecycle. Every Core Audio call goes through
/// `backend` on `lifecycleQueue`; `captureLock` guards only state and is never
/// held across Core Audio or a wait, so callers on the main thread (stop,
/// device selection) return immediately even while Core Audio is stalled.
final class MicCaptureService: @unchecked Sendable {
    typealias AudioBufferHandler = (AVAudioPCMBuffer, AVAudioTime?) -> Void
    typealias CaptureFailureHandler = (AudioSyncFailure) -> Void
    typealias InputNoticeHandler = (MicInputNotice?) -> Void

    /// What the Auto Sync watchdog needs to know about capture.
    struct CaptureActivity: Equatable, Sendable {
        /// Audio is expected to pause: a configuration change is waiting for
        /// its restart decision (for at most the start timeout, as errors and
        /// disconnects are posted after audio stopped), or a device or
        /// configuration change stopped capture and the restart has not yet
        /// started capturing, failed, or been stopped.
        var isRestarting: Bool
        /// When the current capture started, in CACurrentMediaTime seconds;
        /// nil while not capturing.
        var captureStartedHostTime: TimeInterval?
    }

    /// The rate Auto Sync analyzes. The device runs at its own rate and the
    /// backend's capture output converts to this one, so the processor's
    /// resampler is only a fallback for an output that ignores the rate.
    static let targetSampleRate: Double = 44100
    /// Room the resampler reserves per buffer; capture buffers hold about
    /// 470 frames.
    private static let expectedBufferFrameCapacity: AVAudioFrameCount = 2048
    private static let configurationCheckDelay: Duration = .milliseconds(150)
    /// Configuration-change restarts allowed per window before capture gives
    /// up, so a device that reconfigures on every start cannot loop forever.
    static let configurationRestartLimit = 3
    static let configurationRestartWindow: TimeInterval = 10

    /// One pending start. Resolved exactly once by whichever path moves the
    /// state out of `.starting(self)`: open success or failure, stop,
    /// timeout, or task cancellation.
    private final class StartAttempt: @unchecked Sendable {
        let generation: UInt64
        let requestedAt: UInt64
        /// Guarded by captureLock.
        var configurationChangedWhileStarting = false
        /// Guarded by captureLock. False until the open leaves the lifecycle
        /// queue's backlog and reaches the backend.
        var openBegan = false
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var result: Result<Void, Error>?

        init(generation: UInt64, requestedAt: UInt64) {
            self.generation = generation
            self.requestedAt = requestedAt
        }

        func resolve(_ result: Result<Void, Error>) {
            lock.lock()
            guard self.result == nil else {
                lock.unlock()
                return
            }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
        }

        /// Call at most once.
        func wait() async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(with: result)
                    return
                }
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    private final class ActiveCapture {
        let generation: UInt64
        let handle: MicCaptureHandle
        let requestedAt: UInt64
        /// CACurrentMediaTime when the start completed.
        let startedHostTime: TimeInterval
        /// Guarded by captureLock.
        var didDeliverFirstBuffer = false

        init(generation: UInt64, handle: MicCaptureHandle, requestedAt: UInt64, startedHostTime: TimeInterval) {
            self.generation = generation
            self.handle = handle
            self.requestedAt = requestedAt
            self.startedHostTime = startedHostTime
        }
    }

    /// An internal restart. It belongs to the capture session that was
    /// current when it stopped the old capture.
    private struct RestartToken {
        let session: UInt64
        let id: UInt64
    }

    private enum StartBeginning {
        case begun(StartAttempt)
        case cancelled
        case alreadyActive
        case sessionEnded
    }

    private enum CaptureState {
        case idle
        case starting(StartAttempt)
        case capturing(ActiveCapture)
    }

    /// What an invalidation left to do outside captureLock.
    private struct Teardown {
        var tasksToCancel: [Task<Void, Never>] = []
        var abandonedAttempt: StartAttempt?
        var closedGeneration: UInt64?
    }

    private enum ConfigurationRestartDecision {
        case notCurrent
        case restart(RestartToken, count: Int)
        /// Stays "restarting" until the failure is reported.
        case budgetExceeded(RestartToken)
    }

    /// A configuration change on the capturing generation that has no
    /// restart decision yet.
    private struct PendingConfigurationCheck {
        let generation: UInt64
        /// CACurrentMediaTime of the first change.
        let since: TimeInterval
    }

    private let backend: MicCaptureBackend
    private let deviceDirectory: AudioDeviceDirectory
    private let inputChooser: MicInputChooser
    private let deckOutputs: DeckOutputSelections
    private var deckOutputsObserver: UInt64 = 0
    private let permissionCheck: @Sendable () async -> Bool
    private let startTimeout: TimeInterval
    private let lifecycleQueue = DispatchQueue(label: "VJDeck.MicCapture.lifecycle", qos: .userInitiated)
    /// Device diagnostics read Core Audio and can stall like any other call,
    /// so they run here, fire-and-forget. Nothing ever waits on this queue.
    private let diagnosticsQueue = DispatchQueue(label: "VJDeck.MicCapture.diagnostics", qos: .utility)
    private var logger: Logger { MicCaptureLog.logger }

    private let handlerLock = NSLock()
    private var audioBufferHandler: AudioBufferHandler?
    private var captureFailureHandler: CaptureFailureHandler?
    private var inputNoticeHandler: InputNoticeHandler?

    private let captureLock = NSLock()
    private var captureState: CaptureState = .idle
    private var captureGeneration: UInt64 = 0
    /// Incremented by every stopCapture(). A restart from an earlier session
    /// neither starts capture nor reports a failure.
    private var captureSession: UInt64 = 0
    /// The restart in progress, if any; see `CaptureActivity.isRestarting`.
    private var pendingRestartID: UInt64?
    private var restartSerial: UInt64 = 0
    /// Resolved to a device ID by each open, on the lifecycle queue, so a
    /// device that reconnected under a new ID is found again on restart.
    private var selectedDeviceStorage: AudioDeviceSelection = .systemDefault
    private var deviceSelectionRestartTask: Task<Void, Never>?
    /// Debounce and restart tasks for configuration changes, by sequence.
    /// Only real stops cancel them; a newer change supersedes an older one
    /// through `configurationChangeSequence` instead.
    private var configurationTasks: [UInt64: Task<Void, Never>] = [:]
    private var configurationChangeSequence: UInt64 = 0
    /// Generation whose restart check is queued or running, if any.
    private var configurationCheckInFlight: UInt64?
    private var configurationRecheckRequested = false
    private var pendingConfigurationCheck: PendingConfigurationCheck?
    /// The change sequence the running check covers. A decision to keep
    /// capture ends the pending check only if no newer change is waiting.
    private var configurationCheckedSequence: UInt64 = 0
    /// Uptime of recent configuration-change restarts in this capture session.
    private var configurationRestartTimes: [UInt64] = []
    /// The input notice last reported in this capture session.
    private var reportedInputNotice: MicInputNotice?

    /// `startTimeout` bounds the time from the open request (after the
    /// permission check) until the backend open completes, including any
    /// wait behind earlier work on the lifecycle queue. `deckOutputs` lists
    /// the outputs the decks play to, so the system default can pass over
    /// the microphone of a headset a deck plays to (see MicInputChooser);
    /// its changes make capture check its input again.
    init(
        backend: MicCaptureBackend = AVCaptureSessionMicBackend(),
        deviceDirectory: AudioDeviceDirectory = .system,
        deckOutputs: DeckOutputSelections = .shared,
        builtInMicrophoneIsOff: @escaping @Sendable () -> Bool = { MicInputChooser.isLidClosed() },
        permissionCheck: @escaping @Sendable () async -> Bool = { await MicCaptureService.checkPermission() },
        startTimeout: TimeInterval = 10
    ) {
        self.backend = backend
        self.deviceDirectory = deviceDirectory
        self.inputChooser = MicInputChooser(
            directory: deviceDirectory,
            deckOutputs: { deckOutputs.selections() },
            builtInMicrophoneIsOff: builtInMicrophoneIsOff
        )
        self.deckOutputs = deckOutputs
        self.permissionCheck = permissionCheck
        self.startTimeout = startTimeout
        deckOutputsObserver = deckOutputs.addObserver { [weak self] in
            self?.deckOutputsChanged()
        }
    }

    deinit {
        deckOutputs.removeObserver(deckOutputsObserver)
        if case .capturing(let active) = captureState {
            let handle = active.handle
            lifecycleQueue.async { handle.close() }
        }
    }

    enum CaptureError: Error, LocalizedError {
        /// There is no default input device.
        case microphoneNotAvailable
        case permissionDenied
        /// The capture session could not be set up with the device.
        case captureSetupFailed(Error)
        /// The capture session reported an error or stopped while starting.
        case captureStartFailed(Error?)
        /// The capture session runs but delivered no audio.
        case noAudioAfterStart(seconds: TimeInterval)
        /// The capture output delivered a format the backend cannot read;
        /// the associated value describes it for the log.
        case unsupportedInputFormat(String)
        case startTimedOut(seconds: TimeInterval)
        /// Timed out before the open could begin: earlier Core Audio work on
        /// the lifecycle queue has not returned.
        case deviceBusy
        /// The microphone chosen in Settings is not connected. Capture never
        /// falls back to another microphone: opening a Bluetooth headset's
        /// microphone switches the headset into its call profile.
        case selectedDeviceNotConnected(name: String)
        /// Core Audio lists the microphone but AVFoundation did not before
        /// the start deadline; nil when the name could not be read.
        case inputNotReady(name: String?)

        /// `errorDescription` without device names, which often contain
        /// people's names, for `.public` logging. System errors are logged
        /// by domain and code, as their descriptions may name the device.
        var logDescription: String {
            switch self {
            case .selectedDeviceNotConnected:
                return "Selected microphone isn't connected"
            case .inputNotReady:
                return "Microphone isn't available yet"
            case .unsupportedInputFormat(let format):
                return "Microphone audio format isn't supported (\(format))"
            case .captureSetupFailed(let error):
                return "Microphone could not be opened (\(MicCaptureLog.errorSummary(error)))"
            case .captureStartFailed(let error?):
                return "Microphone capture failed to start (\(MicCaptureLog.errorSummary(error)))"
            default:
                return errorDescription ?? String(describing: self)
            }
        }

        var errorDescription: String? {
            switch self {
            case .microphoneNotAvailable: return "Microphone not available"
            case .permissionDenied: return "Microphone permission denied"
            case .captureSetupFailed(let error):
                return "Microphone could not be opened: \(error.localizedDescription)"
            case .captureStartFailed(let error):
                return error.map { "Microphone capture failed to start: \($0.localizedDescription)" } ??
                    "Microphone capture failed to start"
            case .noAudioAfterStart(let seconds):
                let unit = seconds == 1 ? "second" : "seconds"
                return "Microphone started but sent no audio within \(String(format: "%g", seconds)) \(unit)"
            case .unsupportedInputFormat:
                // The format details are only logged.
                return "Microphone audio format isn't supported"
            case .startTimedOut(let seconds):
                let unit = seconds == 1 ? "second" : "seconds"
                return "Microphone did not start within \(String(format: "%g", seconds)) \(unit). " +
                    "The audio device may not be responding."
            case .deviceBusy:
                return "Microphone is still busy finishing an earlier start or stop. " +
                    "If this keeps happening, restart VJDeck."
            case .selectedDeviceNotConnected(let name):
                // Shown in a one-line status, so it stays short.
                return "Selected microphone “\(name)” isn't connected"
            case .inputNotReady(let name):
                return name.map { "Microphone “\($0)” isn't available yet" } ?? "Microphone isn't available yet"
            }
        }
    }

    static func checkPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    // MARK: - State (captureLock)

    /// A restart starts only while its session is current, so one that
    /// stopped the old capture just before a stopCapture() cannot start again
    /// before its task is cancelled.
    private func beginStart(restart: RestartToken?) -> StartBeginning {
        captureLock.lock()
        defer { captureLock.unlock() }

        guard !Task.isCancelled else { return .cancelled }
        if let restart, restart.session != captureSession { return .sessionEnded }
        guard case .idle = captureState else { return .alreadyActive }

        captureGeneration &+= 1
        let attempt = StartAttempt(generation: captureGeneration, requestedAt: MicCaptureLog.now())
        captureState = .starting(attempt)
        return .begun(attempt)
    }

    private func isStartCurrent(_ attempt: StartAttempt) -> Bool {
        captureLock.lock()
        defer { captureLock.unlock() }

        guard case .starting(let current) = captureState else { return false }
        return current === attempt
    }

    /// Moves `.starting(attempt)` to idle; false if the attempt is no longer current.
    private func abandonStart(_ attempt: StartAttempt) -> Bool {
        captureLock.lock()
        defer { captureLock.unlock() }

        guard case .starting(let current) = captureState, current === attempt else {
            return false
        }
        captureState = .idle
        return true
    }

    /// Atomically checks the attempt is still current and records the open
    /// capture, so a concurrent stop either sees it (and closes the handle) or
    /// has already invalidated the attempt (and the opener closes it). A
    /// configuration change that arrived while starting gets its check now.
    private func completeStart(
        _ attempt: StartAttempt,
        handle: MicCaptureHandle
    ) -> (completed: Bool, configurationChanged: Bool) {
        captureLock.lock()
        defer { captureLock.unlock() }

        guard case .starting(let current) = captureState, current === attempt else {
            return (false, false)
        }
        captureState = .capturing(ActiveCapture(
            generation: attempt.generation,
            handle: handle,
            requestedAt: attempt.requestedAt,
            startedHostTime: CACurrentMediaTime()
        ))
        // Capturing again ends any restart in progress.
        pendingRestartID = nil
        if attempt.configurationChangedWhileStarting {
            scheduleConfigurationCheckLocked(generation: attempt.generation)
        }
        return (true, attempt.configurationChangedWhileStarting)
    }

    /// captureLock must be held.
    private func capturingLocked(_ generation: UInt64) -> ActiveCapture? {
        guard case .capturing(let active) = captureState, active.generation == generation else {
            return nil
        }
        return active
    }

    private func capturingHandle(_ generation: UInt64) -> MicCaptureHandle? {
        captureLock.lock()
        defer { captureLock.unlock() }
        return capturingLocked(generation)?.handle
    }

    private func currentSelection() -> AudioDeviceSelection {
        captureLock.lock()
        defer { captureLock.unlock() }
        return selectedDeviceStorage
    }

    /// Any thread.
    func captureActivity() -> CaptureActivity {
        captureLock.lock()
        defer { captureLock.unlock() }

        var startedHostTime: TimeInterval?
        var checkPending = false
        if case .capturing(let active) = captureState {
            startedHostTime = active.startedHostTime
            // A check stuck in Core Audio, or changes that keep postponing
            // it, count as restarting only up to the start timeout.
            if let pending = pendingConfigurationCheck, pending.generation == active.generation {
                checkPending = CACurrentMediaTime() - pending.since < startTimeout
            }
        }
        return CaptureActivity(
            isRestarting: pendingRestartID != nil || checkPending,
            captureStartedHostTime: startedHostTime
        )
    }

    /// captureLock must be held, in the same step that stops the old capture.
    private func beginRestartLocked() -> RestartToken {
        restartSerial &+= 1
        pendingRestartID = restartSerial
        return RestartToken(session: captureSession, id: restartSerial)
    }

    /// Called when a restart task ends, after any failure was reported, so
    /// the watchdog never sees a gap between the restart and its failure.
    private func endRestart(_ restart: RestartToken) {
        captureLock.lock()
        if pendingRestartID == restart.id {
            pendingRestartID = nil
        }
        captureLock.unlock()
    }

    /// Moves the state to idle. An open capture is queued for closing here,
    /// under the lock, so it closes before any later open. captureLock must
    /// be held; pass the result to `finish(_:reason:)` after unlocking.
    private func invalidateLocked(cancellingRestartTasks: Bool) -> Teardown {
        var teardown = Teardown()
        if cancellingRestartTasks {
            teardown.tasksToCancel = Array(configurationTasks.values)
            configurationTasks.removeAll()
            if let task = deviceSelectionRestartTask {
                teardown.tasksToCancel.append(task)
            }
            deviceSelectionRestartTask = nil
        }

        pendingConfigurationCheck = nil
        switch captureState {
        case .idle:
            break
        case .starting(let attempt):
            teardown.abandonedAttempt = attempt
        case .capturing(let active):
            teardown.closedGeneration = active.generation
            let handle = active.handle
            let generation = active.generation
            lifecycleQueue.async { [self] in
                close(handle, generation: generation)
            }
        }
        captureState = .idle
        return teardown
    }

    /// Call without captureLock: task cancellation handlers take it.
    private func finish(_ teardown: Teardown, reason: String) {
        teardown.tasksToCancel.forEach { $0.cancel() }
        if let attempt = teardown.abandonedAttempt {
            logger.notice("[gen \(attempt.generation, privacy: .public)] \(reason, privacy: .public) while starting")
            // A start that was stopped returns without an error.
            attempt.resolve(.success(()))
        }
        if let generation = teardown.closedGeneration {
            logger.notice("[gen \(generation, privacy: .public)] \(reason, privacy: .public)")
        }
    }

    // MARK: - Lifecycle

    /// Sets the input device for the next open. Selections compare by
    /// device UID, so the same device under a new name keeps capture running.
    func selectDevice(_ selection: AudioDeviceSelection) {
        let deviceLabel = Self.deviceLabel(selection)
        captureLock.lock()
        guard selection != selectedDeviceStorage else {
            // Keeps the newest name for the not-connected message.
            selectedDeviceStorage = selection
            captureLock.unlock()
            logger.debug("Input device unchanged (\(deviceLabel, privacy: .public)); keeping capture as is")
            return
        }
        selectedDeviceStorage = selection
        if case .idle = captureState {
            // A restart waiting to begin picks up the new device.
            let restartPending = pendingRestartID != nil
            captureLock.unlock()
            logger.notice("Input device set to \(deviceLabel, privacy: .public); \(restartPending ? "pending restart will use it" : "capture idle", privacy: .public)")
            return
        }

        // If capture is running or starting, invalidate it and restart with
        // the new device. Stopping and storing the restart task in one step
        // means a concurrent stopCapture() either runs first (nothing left to
        // restart) or sees the task and cancels it.
        let teardown = invalidateLocked(cancellingRestartTasks: true)
        let restart = beginRestartLocked()
        deviceSelectionRestartTask = Task { [weak self] in
            await self?.restartAfterDeviceSelection(restart)
        }
        captureLock.unlock()

        logger.notice("Input device set to \(deviceLabel, privacy: .public); restarting capture")
        finish(teardown, reason: "Stopped for input device change")
    }

    private func restartAfterDeviceSelection(_ restart: RestartToken) async {
        defer { endRestart(restart) }
        guard !Task.isCancelled else { return }
        do {
            try await startCapture(restart: restart)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            reportRestartFailure(
                Self.restartFailure("Input-device restart failed", error),
                session: restart.session
            )
        }
    }

    func startContinuousCapture() async throws {
        try await startCapture(restart: nil)
    }

    private func startCapture(restart: RestartToken?) async throws {
        try Task.checkCancellation()
        let attempt: StartAttempt
        switch beginStart(restart: restart) {
        case .begun(let begun):
            attempt = begun
        case .cancelled:
            throw CancellationError()
        case .alreadyActive:
            logger.notice("Start requested while capture is already starting or running; ignored")
            return
        case .sessionEnded:
            logger.notice("Restart skipped; capture was stopped")
            return
        }
        let generation = attempt.generation
        let inputLabel = Self.deviceLabel(currentSelection())
        logger.notice("[gen \(generation, privacy: .public)] Start requested; input \(inputLabel, privacy: .public)")

        guard !Task.isCancelled else {
            _ = abandonStart(attempt)
            throw CancellationError()
        }

        let hasPermission = await permissionCheck()
        logger.notice("[gen \(generation, privacy: .public)] Microphone permission \(hasPermission ? "granted" : "denied", privacy: .public)")

        guard !Task.isCancelled else {
            _ = abandonStart(attempt)
            throw CancellationError()
        }
        guard isStartCurrent(attempt) else { return }
        guard hasPermission else {
            // A start stopped meanwhile returns quietly instead of failing.
            guard abandonStart(attempt) else { return }
            throw CaptureError.permissionDenied
        }

        try await withTaskCancellationHandler {
            try await openCapture(for: attempt)
        } onCancel: {
            self.cancelStart(attempt)
        }
    }

    /// Runs the backend open on the lifecycle queue and waits for it, a stop,
    /// cancellation, or the start timeout, whichever comes first.
    private func openCapture(for attempt: StartAttempt) async throws {
        let timeout = startTimeout
        // DispatchTime counts the same uptime nanoseconds as
        // MicCaptureLog.now(), so the backend sees the timer's deadline.
        let deadline = DispatchTime.now() + timeout
        let timer = DispatchWorkItem { [weak self] in
            self?.timeOutStart(attempt, after: timeout)
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: timer)
        defer { timer.cancel() }

        lifecycleQueue.async { [self] in
            performOpen(for: attempt, deadline: deadline.uptimeNanoseconds)
        }
        logDeviceContext(generation: attempt.generation)
        try await attempt.wait()
    }

    /// Fire-and-forget on the diagnostics queue, which also resolves the
    /// selection on its own so the lifecycle queue never waits for it.
    private func logDeviceContext(generation: UInt64) {
        let selection = currentSelection()
        diagnosticsQueue.async { [backend, deviceDirectory] in
            let deviceID = selection.uid.flatMap(deviceDirectory.deviceID(forUID:))
            backend.logDeviceContext(generation: generation, selection: selection, selectedDeviceID: deviceID)
        }
    }

    /// Lifecycle queue only. `deadline` is when the start times out.
    private func performOpen(for attempt: StartAttempt, deadline: UInt64) {
        let generation = attempt.generation
        captureLock.lock()
        let isCurrent: Bool
        if case .starting(let current) = captureState, current === attempt {
            isCurrent = true
            attempt.openBegan = true
        } else {
            isCurrent = false
        }
        let selection = selectedDeviceStorage
        captureLock.unlock()

        guard isCurrent else {
            logger.notice("[gen \(generation, privacy: .public)] Skipped open; start is no longer current")
            return
        }

        // Checked here rather than when selected: AudioDeviceIDs change
        // across reboots and Bluetooth reconnects, so every open, including
        // a restart, looks the UID up again. The start timeout covers it.
        // The backend opens the device by its UID; Core Audio answers the
        // common case of a device that is not connected without it.
        switch deviceDirectory.resolve(selection) {
        case .systemDefault:
            break
        case .device(let resolvedID):
            logger.notice("[gen \(generation, privacy: .public)] \(Self.deviceLabel(selection), privacy: .public) is device \(resolvedID, privacy: .public)")
        case .notConnected:
            let error = CaptureError.selectedDeviceNotConnected(name: selection.name ?? "")
            if abandonStart(attempt) {
                logger.error("[gen \(generation, privacy: .public)] Start failed: \(Self.deviceLabel(selection), privacy: .public) (\(selection.name ?? "", privacy: .private)) is not connected")
                attempt.resolve(.failure(error))
            }
            return
        }

        let processor = MicrophoneCaptureProcessor(
            targetSampleRate: Self.targetSampleRate,
            expectedInputFrameCapacity: Self.expectedBufferFrameCapacity
        )
        let request = MicCaptureOpenRequest(
            generation: generation,
            selection: selection,
            chooseInput: { [inputChooser] in inputChooser.choose(selection) },
            startDeadline: deadline,
            isCurrent: { [weak self] in
                self?.isStartCurrent(attempt) ?? false
            },
            deliverBuffer: { [weak self] buffer, audioTime in
                guard let self, self.acceptsBuffer(for: generation) else { return }
                processor.process(buffer, at: audioTime) { convertedBuffer, convertedTime in
                    self.deliverAudioBuffer(convertedBuffer, at: convertedTime)
                }
            },
            configurationChanged: { [weak self] in
                self?.handleConfigurationChange(generation: generation)
            }
        )

        let openBegan = MicCaptureLog.now()
        let handle: MicCaptureHandle
        do {
            handle = try backend.open(request)
        } catch {
            let elapsed = MicCaptureLog.milliseconds(since: openBegan)
            if abandonStart(attempt) {
                logger.error("[gen \(generation, privacy: .public)] Start failed after \(elapsed, format: .fixed(precision: 1), privacy: .public) ms: \(Self.failureDescription(error), privacy: .public)")
                attempt.resolve(.failure(error))
            } else {
                logger.notice("[gen \(generation, privacy: .public)] Abandoned open ended after \(elapsed, format: .fixed(precision: 1), privacy: .public) ms: \(Self.failureDescription(error), privacy: .public)")
            }
            return
        }

        let elapsed = MicCaptureLog.milliseconds(since: openBegan)
        let completion = completeStart(attempt, handle: handle)
        if completion.completed {
            logger.notice("[gen \(generation, privacy: .public)] Capture started; open took \(elapsed, format: .fixed(precision: 1), privacy: .public) ms, \(MicCaptureLog.milliseconds(since: attempt.requestedAt), format: .fixed(precision: 1), privacy: .public) ms since request")
            if completion.configurationChanged {
                logger.notice("[gen \(generation, privacy: .public)] Audio configuration changed while starting; checking input")
            }
            // Before the start returns, so the notice comes first.
            reportInputNotice(handle.inputNotice, generation: generation)
            attempt.resolve(.success(()))
        } else {
            logger.notice("[gen \(generation, privacy: .public)] Open finished after \(elapsed, format: .fixed(precision: 1), privacy: .public) ms but the start was abandoned; closing")
            close(handle, generation: generation)
        }
    }

    /// Lifecycle queue only.
    private func close(_ handle: MicCaptureHandle, generation: UInt64) {
        let began = MicCaptureLog.now()
        handle.close()
        logger.notice("[gen \(generation, privacy: .public)] Capture closed in \(MicCaptureLog.milliseconds(since: began), format: .fixed(precision: 1), privacy: .public) ms")
    }

    private func timeOutStart(_ attempt: StartAttempt, after timeout: TimeInterval) {
        captureLock.lock()
        guard case .starting(let current) = captureState, current === attempt else {
            captureLock.unlock()
            return
        }
        captureState = .idle
        let openBegan = attempt.openBegan
        captureLock.unlock()

        let generation = attempt.generation
        let error: CaptureError
        if openBegan {
            logger.error("[gen \(generation, privacy: .public)] Start timed out after \(timeout, format: .fixed(precision: 1), privacy: .public) s; the open will be closed if it ever returns")
            error = .startTimedOut(seconds: timeout)
        } else {
            logger.error("[gen \(generation, privacy: .public)] Start timed out after \(timeout, format: .fixed(precision: 1), privacy: .public) s before its open began; the lifecycle queue is still busy with earlier Core Audio work")
            error = .deviceBusy
        }
        logDeviceContext(generation: generation)
        attempt.resolve(.failure(error))
    }

    private func cancelStart(_ attempt: StartAttempt) {
        guard abandonStart(attempt) else { return }
        logger.notice("[gen \(attempt.generation, privacy: .public)] Start cancelled")
        attempt.resolve(.failure(CancellationError()))
    }

    func setAudioBufferHandler(_ handler: AudioBufferHandler?) {
        handlerLock.lock()
        audioBufferHandler = handler
        handlerLock.unlock()
    }

    func setCaptureFailureHandler(_ handler: CaptureFailureHandler?) {
        handlerLock.lock()
        captureFailureHandler = handler
        handlerLock.unlock()
    }

    /// The handler hears when the notice about the capturing microphone
    /// changes, on the lifecycle queue. A new capture session starts with
    /// no notice.
    func setInputNoticeHandler(_ handler: InputNoticeHandler?) {
        handlerLock.lock()
        inputNoticeHandler = handler
        handlerLock.unlock()
    }

    /// Buffer delivery queue. Drops buffers from captures that were stopped,
    /// replaced, or are still starting.
    private func acceptsBuffer(for generation: UInt64) -> Bool {
        captureLock.lock()
        guard let active = capturingLocked(generation) else {
            captureLock.unlock()
            return false
        }
        let isFirstBuffer = !active.didDeliverFirstBuffer
        active.didDeliverFirstBuffer = true
        captureLock.unlock()

        if isFirstBuffer {
            logger.notice("[gen \(generation, privacy: .public)] First microphone buffer \(MicCaptureLog.milliseconds(since: active.requestedAt), format: .fixed(precision: 1), privacy: .public) ms after start request")
        }
        return true
    }

    private func deliverAudioBuffer(_ buffer: AVAudioPCMBuffer, at audioTime: AVAudioTime?) {
        handlerLock.lock()
        let handler = audioBufferHandler
        handlerLock.unlock()
        handler?(buffer, audioTime)
    }

    /// Restart failures reach the handler only while their session is
    /// current. The handler is read in the same step as the session check,
    /// so a failure from a stopped session never reaches a later session's
    /// handler.
    private func reportRestartFailure(_ failure: AudioSyncFailure, session: UInt64) {
        captureLock.lock()
        let isCurrent = session == captureSession
        handlerLock.lock()
        let handler = isCurrent ? captureFailureHandler : nil
        handlerLock.unlock()
        captureLock.unlock()

        guard isCurrent else {
            logger.notice("Dropped restart failure from a stopped capture session: \(failure.logMessage, privacy: .public)")
            return
        }
        logger.error("\(failure.logMessage, privacy: .public)")
        handler?(failure)
    }

    /// Lifecycle queue. Reports `notice` if `generation` is still capturing
    /// and the notice changed since the last report.
    private func reportInputNotice(_ notice: MicInputNotice?, generation: UInt64) {
        captureLock.lock()
        guard capturingLocked(generation) != nil, notice != reportedInputNotice else {
            captureLock.unlock()
            return
        }
        reportedInputNotice = notice
        handlerLock.lock()
        let handler = inputNoticeHandler
        handlerLock.unlock()
        captureLock.unlock()

        logger.notice("[gen \(generation, privacy: .public)] Input notice: \(notice.map { "\($0)" } ?? "none", privacy: .public)")
        handler?(notice)
    }

    /// Returns immediately; any open capture is closed later on the lifecycle
    /// queue. Ends the capture session, including pending restarts.
    func stopCapture() {
        captureLock.lock()
        let teardown = invalidateLocked(cancellingRestartTasks: true)
        captureSession &+= 1
        pendingRestartID = nil
        configurationRestartTimes.removeAll()
        reportedInputNotice = nil
        captureLock.unlock()
        finish(teardown, reason: "Stop requested")
    }

    // MARK: - Configuration changes

    /// Any thread. Only schedules the debounced check; a change during the
    /// same generation's start is remembered and checked once it completes.
    private func handleConfigurationChange(generation: UInt64, cause: String = "Audio configuration changed") {
        captureLock.lock()
        switch captureState {
        case .capturing(let active) where active.generation == generation:
            scheduleConfigurationCheckLocked(generation: generation)
            captureLock.unlock()
            logger.notice("[gen \(generation, privacy: .public)] \(cause, privacy: .public); checking input")
        case .starting(let attempt) where attempt.generation == generation:
            attempt.configurationChangedWhileStarting = true
            captureLock.unlock()
            logger.notice("[gen \(generation, privacy: .public)] \(cause, privacy: .public) while starting")
        default:
            captureLock.unlock()
        }
    }

    /// Any thread. Where a deck plays decides whether the system default
    /// passes over a headset microphone, and what the input notice says, so
    /// a capture or start checks its input as after a configuration change.
    private func deckOutputsChanged() {
        captureLock.lock()
        let generation: UInt64?
        switch captureState {
        case .capturing(let active):
            generation = active.generation
        case .starting(let attempt):
            generation = attempt.generation
        default:
            generation = nil
        }
        captureLock.unlock()
        guard let generation else { return }
        handleConfigurationChange(generation: generation, cause: "Deck output changed")
    }

    /// captureLock must be held. Older pending checks see a newer sequence
    /// after their delay and return. The first change starts the pending
    /// check that `captureActivity()` reports as restarting.
    private func scheduleConfigurationCheckLocked(generation: UInt64) {
        if pendingConfigurationCheck?.generation != generation {
            pendingConfigurationCheck = PendingConfigurationCheck(generation: generation, since: CACurrentMediaTime())
        }
        configurationChangeSequence &+= 1
        let sequence = configurationChangeSequence
        configurationTasks[sequence] = Task { [weak self] in
            defer { self?.removeConfigurationTask(sequence) }
            do {
                try await Task.sleep(for: Self.configurationCheckDelay)
            } catch {
                return
            }
            await self?.checkConfiguration(generation: generation, sequence: sequence)
        }
    }

    private func removeConfigurationTask(_ sequence: UInt64) {
        captureLock.lock()
        configurationTasks[sequence] = nil
        captureLock.unlock()
    }

    /// Keeps at most one check per generation queued or running; changes
    /// that arrive meanwhile make it check again if it decided to keep capture.
    private func checkConfiguration(generation: UInt64, sequence: UInt64) async {
        guard beginConfigurationCheck(generation: generation, sequence: sequence) else { return }

        var needsRestart: Bool?
        repeat {
            needsRestart = await needsRestartAfterConfigurationChange(generation: generation)
        } while finishConfigurationCheck(generation: generation, needsRestart: needsRestart)

        guard needsRestart == true, !Task.isCancelled else { return }
        await restartAfterConfigurationChange(generation: generation)
    }

    /// False if a newer change superseded this one, the capture is gone, a
    /// check that began after this change already covers it, or a check for
    /// this generation is already in flight (which then rechecks).
    private func beginConfigurationCheck(generation: UInt64, sequence: UInt64) -> Bool {
        captureLock.lock()
        defer { captureLock.unlock() }

        guard sequence == configurationChangeSequence, capturingLocked(generation) != nil else {
            return false
        }
        // A recheck takes in every change posted before it began, so a
        // debounce that wakes late must not queue yet another Core Audio check.
        guard sequence > configurationCheckedSequence else {
            return false
        }
        guard configurationCheckInFlight != generation else {
            configurationRecheckRequested = true
            return false
        }
        configurationCheckInFlight = generation
        configurationRecheckRequested = false
        configurationCheckedSequence = sequence
        return true
    }

    /// Returns true if the check must run again because more changes arrived
    /// while it decided to keep capture. A restart decision leaves the check
    /// pending until the restart stops the capture.
    private func finishConfigurationCheck(generation: UInt64, needsRestart: Bool?) -> Bool {
        captureLock.lock()
        defer { captureLock.unlock() }

        let recheck = needsRestart == false &&
            configurationRecheckRequested &&
            capturingLocked(generation) != nil
        configurationRecheckRequested = false
        if recheck {
            configurationCheckedSequence = configurationChangeSequence
            return true
        }
        if configurationCheckInFlight == generation {
            configurationCheckInFlight = nil
        }
        if needsRestart == false,
           configurationCheckedSequence == configurationChangeSequence,
           pendingConfigurationCheck?.generation == generation {
            pendingConfigurationCheck = nil
        }
        return false
    }

    /// The handle's check reads Core Audio, so it runs on the lifecycle
    /// queue; nil if the capture was stopped before the check could run. A
    /// check that keeps capture reports the handle's input notice.
    private func needsRestartAfterConfigurationChange(generation: UInt64) async -> Bool? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
            lifecycleQueue.async { [self] in
                guard let handle = capturingHandle(generation) else {
                    continuation.resume(returning: nil)
                    return
                }
                let needsRestart = handle.needsRestartAfterConfigurationChange()
                if !needsRestart {
                    reportInputNotice(handle.inputNotice, generation: generation)
                }
                continuation.resume(returning: needsRestart)
            }
        }
    }

    private func restartAfterConfigurationChange(generation: UInt64) async {
        let limit = Self.configurationRestartLimit
        let window = Int(Self.configurationRestartWindow)
        switch stopForConfigurationRestart(generation: generation) {
        case .notCurrent:
            return
        case .budgetExceeded(let restart):
            defer { endRestart(restart) }
            logger.notice("[gen \(generation, privacy: .public)] Configuration restart budget exceeded; capture stopped")
            reportRestartFailure(
                AudioSyncFailure(
                    "Audio input kept reconfiguring (\(limit) restarts within \(window) seconds); " +
                        "microphone capture stopped"
                ),
                session: restart.session
            )
        case .restart(let restart, let count):
            defer { endRestart(restart) }
            logger.notice("[gen \(generation, privacy: .public)] Restarting capture after configuration change (\(count, privacy: .public)/\(limit, privacy: .public) within \(window, privacy: .public) s)")
            do {
                try await startCapture(restart: restart)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                reportRestartFailure(
                    Self.restartFailure("Restart after input configuration change failed", error),
                    session: restart.session
                )
            }
        }
    }

    /// Checks that `generation` is still capturing and stops it in one step,
    /// without cancelling restart tasks: a newer change or a device selection
    /// can then neither stop a capture this restart started nor leave capture
    /// stopped with nobody restarting it. The session and the restart's
    /// "restarting" state are recorded in the same step, so a stopCapture()
    /// right after it invalidates the restart and the watchdog sees no gap
    /// after the pending check.
    private func stopForConfigurationRestart(generation: UInt64) -> ConfigurationRestartDecision {
        let now = MicCaptureLog.now()
        let window = UInt64(Self.configurationRestartWindow * 1_000_000_000)
        captureLock.lock()
        defer { captureLock.unlock() }

        guard !Task.isCancelled, capturingLocked(generation) != nil else { return .notCurrent }
        configurationRestartTimes.removeAll { now &- $0 >= window }
        _ = invalidateLocked(cancellingRestartTasks: false)
        guard configurationRestartTimes.count < Self.configurationRestartLimit else {
            return .budgetExceeded(beginRestartLocked())
        }
        configurationRestartTimes.append(now)
        return .restart(beginRestartLocked(), count: configurationRestartTimes.count)
    }

    /// For `.public` logs: names the device by a hash of its UID only.
    private static func deviceLabel(_ selection: AudioDeviceSelection) -> String {
        selection.uid.map { "device uidHash=\(AudioDeviceLogDescriptor.shortHash($0))" } ?? "system default"
    }

    /// Without device names, for `.public` logs. Other errors are logged
    /// by domain and code, as their descriptions may name the device.
    private static func failureDescription(_ error: Error) -> String {
        (error as? CaptureError)?.logDescription ?? MicCaptureLog.errorSummary(error)
    }

    /// A restart failure. The one-line status shows the error as a failed
    /// start does, without the restart context, and may name the device;
    /// the log adds the context and leaves names out.
    private static func restartFailure(_ context: String, _ error: Error) -> AudioSyncFailure {
        let logMessage = "\(context): \(failureDescription(error))"
        guard let captureError = error as? CaptureError else {
            return AudioSyncFailure(message: context, logMessage: logMessage)
        }
        return AudioSyncFailure(message: captureError.localizedDescription, logMessage: logMessage)
    }
}
