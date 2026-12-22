import AVFoundation
import os

/// Used by one lifecycle queue at a time. The notification observers it installs
/// run on the posting thread and only touch `events` and
/// `configurationChanged`.
final class AVCaptureSessionMicCaptureHandle: MicCaptureHandle, @unchecked Sendable {
    /// Released in `close()` so the session always stops and deallocates on
    /// a lifecycle queue, wherever the handle itself is last released.
    private var session: AVCaptureSession?
    private var output: AVCaptureAudioDataOutput?
    private var delegate: AVCaptureMicSampleBufferDelegate?
    private let device: AVCaptureDevice
    private let followsSystemDefault: Bool
    private let chooseInput: @Sendable () -> MicInputChoice
    private let events: AVCaptureMicSessionEvents
    private let generation: UInt64
    private var observers: [NSObjectProtocol] = []
    private var defaultInputSubscription: DefaultInputChangeForwarder.Subscription?
    private(set) var inputNotice: MicInputNotice?

    init(
        session: AVCaptureSession,
        output: AVCaptureAudioDataOutput,
        delegate: AVCaptureMicSampleBufferDelegate,
        device: AVCaptureDevice,
        followsSystemDefault: Bool,
        chooseInput: @escaping @Sendable () -> MicInputChoice,
        inputNotice: MicInputNotice?,
        events: AVCaptureMicSessionEvents,
        generation: UInt64
    ) {
        self.session = session
        self.output = output
        self.delegate = delegate
        self.device = device
        self.followsSystemDefault = followsSystemDefault
        self.chooseInput = chooseInput
        self.inputNotice = inputNotice
        self.events = events
        self.generation = generation
    }

    /// Session and device notifications are posted on the main thread about
    /// 0.4 s after audio stops. Each one is followed by the service's
    /// debounced restart check on the lifecycle queue.
    func observe(configurationChanged: @escaping @Sendable () -> Void) {
        guard let session else { return }
        let center = NotificationCenter.default
        let events = events
        let generation = generation
        let logger = MicCaptureLog.logger

        observers.append(center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil
        ) { notification in
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
            events.recordRuntimeError(error)
            logger.error("[gen \(generation, privacy: .public)] Capture session runtime error: \(MicCaptureLog.errorSummary(error), privacy: .public)")
            configurationChanged()
        })
        // Carries no reason on macOS; the check sees whether the session
        // still runs.
        observers.append(center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: nil
        ) { _ in
            logger.notice("[gen \(generation, privacy: .public)] Capture session was interrupted")
            configurationChanged()
        })
        // Removed before `close()` stops the session, so this is a session
        // that stopped on its own.
        observers.append(center.addObserver(
            forName: AVCaptureSession.didStopRunningNotification,
            object: session,
            queue: nil
        ) { _ in
            logger.notice("[gen \(generation, privacy: .public)] Capture session stopped running")
            configurationChanged()
        })
        observers.append(center.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: device,
            queue: nil
        ) { _ in
            events.recordDisconnect()
            logger.notice("[gen \(generation, privacy: .public)] Capture device was disconnected")
            configurationChanged()
        })

        guard followsSystemDefault else { return }
        defaultInputSubscription = DefaultInputChangeForwarder.shared.subscribe(generation: generation) {
            configurationChanged()
        }
        // A new default input that AVFoundation did not list yet when
        // capture opened shows up here.
        observers.append(center.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard (notification.object as? AVCaptureDevice)?.hasMediaType(.audio) == true else { return }
            configurationChanged()
        })
    }

    func close() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let defaultInputSubscription {
            DefaultInputChangeForwarder.shared.unsubscribe(defaultInputSubscription)
        }
        defaultInputSubscription = nil
        // A session that hit a runtime error still reports running, so it is
        // stopped either way.
        session?.stopRunning()
        output?.setSampleBufferDelegate(nil, queue: nil)
        session = nil
        output = nil
        delegate = nil
    }

    /// A check that keeps capture also updates `inputNotice`: a headset that
    /// becomes the default input while capture runs is skipped without a
    /// restart, and a deck that moves to or off the headset of the input
    /// changes its notice.
    func needsRestartAfterConfigurationChange() -> Bool {
        guard let session else { return false }
        let state = events.state
        let (status, outcome) = AVCaptureSessionMicBackend.configurationCheck(
            isRunning: session.isRunning,
            hadRuntimeError: state.hadRuntimeError,
            isDeviceConnected: device.isConnected && !state.deviceDisconnected,
            openedDeviceUID: device.uniqueID,
            followsSystemDefault: followsSystemDefault,
            choice: chooseInput()
        )
        let needsRestart = outcome == .restart
        if case .keep(let notice) = outcome {
            inputNotice = notice
        }

        let defaultInput: String
        if let systemDefault = status.systemDefault {
            let current = systemDefault.currentDefaultUID.map { "uidHash=\(AudioDeviceLogDescriptor.shortHash($0))" } ?? "none"
            let unchanged = systemDefault.currentDefaultUID == systemDefault.openedDeviceUID
            defaultInput = unchanged ? "still captured" : "now \(current)"
        } else {
            defaultInput = "not followed"
        }
        MicCaptureLog.logger.notice("[gen \(self.generation, privacy: .public)] configuration check: running \(status.isRunning, privacy: .public), runtime error \(status.hadRuntimeError, privacy: .public), connected \(status.isDeviceConnected, privacy: .public), default input \(defaultInput, privacy: .public) -> \(needsRestart ? "restart" : "keep", privacy: .public)")
        return needsRestart
    }
}
