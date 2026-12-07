import AVFoundation
import CoreAudio
import os

/// Captures the microphone with an AVCaptureSession.
///
/// The AVAudioEngine input it replaces shares one AUHAL with the engine's
/// output node: with the system default input the engine ran a private
/// aggregate device that included the default output, which disturbed
/// Bluetooth output (vjdeck/app#11). A capture session runs only the input
/// device. Its internal AUHAL still attaches an IOProc to the default output
/// for 1–2 ms while the session is created, without starting it.
///
/// `startRunning()` and `stopRunning()` block for tens of milliseconds, so
/// sessions are only started, checked and stopped on MicCaptureService's
/// lifecycle queue. Session and device notifications arrive on the main
/// thread; their observers only record what happened and call
/// `configurationChanged`.
final class AVCaptureSessionMicBackend: MicCaptureBackend {
    /// What AVCaptureAudioDataOutput converts to: Float32 at the rate Auto
    /// Sync analyzes, so the service never resamples. There is no channel
    /// count, so the device's channels are kept and channel 0 is used, as
    /// with the engine before; asking for one channel would mix all channels
    /// down at -3 dB each.
    static var audioSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: MicCaptureService.targetSampleRate,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: true,
            AVLinearPCMIsBigEndianKey: false
        ]
    }

    /// The open gives up this long before the service's start deadline, so
    /// the service reports the open's own error, such as no audio after the
    /// start, instead of its generic timeout. It leaves room for closing the
    /// session after giving up: `stopRunning()` takes about 40 ms on a
    /// virtual device and can take longer on a Bluetooth headset.
    static let deadlineMargin: TimeInterval = 1
    /// The least time the open waits for the first buffer on its own. With
    /// less left before it gives up, e.g. after a slow device lookup, the
    /// service's start timeout ends the wait.
    static let minimumFirstBufferWait: TimeInterval = 1
    /// While looking up the system default input, how much time to leave
    /// for starting AVFoundation's default device instead.
    static let fallbackStartReserve: TimeInterval = 2
    /// How long a session that stopped while starting waits for the runtime
    /// error that says why.
    private static let stoppedSessionErrorGrace: TimeInterval = 1
    private static let startCheckInterval: TimeInterval = 0.05

    private var logger: Logger { MicCaptureLog.logger }

    // MARK: - Restart decision

    /// What the restart decision reads after a configuration change.
    struct SessionStatus: Equatable {
        var isRunning: Bool
        /// A runtime error was posted since the open. The session goes on
        /// reporting `isRunning` afterwards but delivers no more audio.
        var hadRuntimeError: Bool
        var isDeviceConnected: Bool
        /// Set when capture follows the system default input.
        var systemDefault: SystemDefaultInput?
    }

    struct SystemDefaultInput: Equatable {
        /// The device the session captures.
        var openedDeviceUID: String
        /// The input the system default leads to now: Core Audio's default
        /// input, or the one MicInputChooser opens in place of a deck's
        /// headset microphone; nil if there is none or it cannot be read.
        var currentDefaultUID: String?
    }

    /// A stopped, failed or disconnected session needs a restart, and so
    /// does a system default capture whose device is no longer the input the
    /// system default leads to. That covers a default input change since the
    /// open and also an open that had to fall back to AVFoundation's default
    /// because it did not list Core Audio's default yet. A default input
    /// that changes to a skipped headset microphone keeps capture.
    static func needsRestart(_ status: SessionStatus) -> Bool {
        guard status.isRunning, !status.hadRuntimeError, status.isDeviceConnected else {
            return true
        }
        if let systemDefault = status.systemDefault {
            return systemDefault.currentDefaultUID != systemDefault.openedDeviceUID
        }
        return false
    }

    enum ConfigurationCheckOutcome: Equatable {
        case restart
        /// Capture keeps its input, which now has this notice.
        case keep(MicInputNotice?)
    }

    /// The configuration check of an open capture. `choice` is what
    /// MicInputChooser picks for the capture's selection now: the input a
    /// system default capture must be on, and the notice for any input that
    /// stays open, since a deck may have moved to or off its headset.
    static func configurationCheck(
        isRunning: Bool,
        hadRuntimeError: Bool,
        isDeviceConnected: Bool,
        openedDeviceUID: String,
        followsSystemDefault: Bool,
        choice: MicInputChoice
    ) -> (status: SessionStatus, outcome: ConfigurationCheckOutcome) {
        let status = SessionStatus(
            isRunning: isRunning,
            hadRuntimeError: hadRuntimeError,
            isDeviceConnected: isDeviceConnected,
            systemDefault: followsSystemDefault
                ? SystemDefaultInput(openedDeviceUID: openedDeviceUID, currentDefaultUID: choice.uid)
                : nil
        )
        return (status, needsRestart(status) ? .restart : .keep(choice.notice))
    }

    /// When an open stops waiting: `deadlineMargin` plus `reserve` before
    /// the start deadline.
    static func giveUpTime(startDeadline: UInt64, reserving reserve: TimeInterval = 0) -> UInt64 {
        let lead = nanoseconds(deadlineMargin + reserve)
        return startDeadline > lead ? startDeadline - lead : 0
    }

    /// When the open stops waiting for the first buffer; nil when less than
    /// `minimumFirstBufferWait` is left, and the service's timeout ends the
    /// wait instead.
    static func firstBufferDeadline(startDeadline: UInt64, startRunningEnded: UInt64) -> UInt64? {
        let giveUp = giveUpTime(startDeadline: startDeadline)
        return giveUp >= startRunningEnded + nanoseconds(minimumFirstBufferWait) ? giveUp : nil
    }

    /// Why a system default capture needs a restart check right after its
    /// observers are in place; the default input listener only reports
    /// changes from then on. UIDs are inputs the system default leads to.
    enum DefaultInputCheckReason: Equatable {
        /// The default input changed since the lookup.
        case changedWhileOpening
        /// The lookup fell back to AVFoundation's default because AVFoundation
        /// did not list the input the system default leads to, and now it
        /// does. This happens once: the restart opens the listed device.
        case nowListed
    }

    static func defaultInputCheckReason(
        lookedUpUID: String?,
        openedUID: String,
        currentUID: String?,
        isListed: (String) -> Bool
    ) -> DefaultInputCheckReason? {
        if currentUID != lookedUpUID {
            return .changedWhileOpening
        }
        if let currentUID, currentUID != openedUID, isListed(currentUID) {
            return .nowListed
        }
        return nil
    }

    // MARK: - Open

    func open(_ request: MicCaptureOpenRequest) throws -> MicCaptureHandle {
        let generation = request.generation
        let choice = try captureDevice(for: request)
        let device = choice.device
        let uidHash = AudioDeviceLogDescriptor.shortHash(device.uniqueID)
        logger.notice("[gen \(generation, privacy: .public)] Opening \(choice.followsSystemDefault ? "system default input" : "selected input", privacy: .public) uidHash=\(uidHash, privacy: .public) (\(device.localizedName, privacy: .private))")
        if let skippedUID = choice.skippedUID {
            logger.notice("[gen \(generation, privacy: .public)] Skipped default input uidHash=\(AudioDeviceLogDescriptor.shortHash(skippedUID), privacy: .public): a deck plays to its headset")
        } else if choice.notice == .headsetMicrophoneInUse {
            logger.notice("[gen \(generation, privacy: .public)] The input belongs to a headset a deck plays to\(choice.followsSystemDefault ? "; no other input can stand in" : "", privacy: .public)")
        }
        guard request.isCurrent() else { throw CancellationError() }

        let setupBegan = MicCaptureLog.now()
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = Self.audioSettings
        do {
            let input = try AVCaptureDeviceInput(device: device)
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            guard session.canAddInput(input) else {
                throw Self.setupError(code: 1, "The capture session cannot use this microphone")
            }
            session.addInput(input)
            guard session.canAddOutput(output) else {
                throw Self.setupError(code: 2, "The capture session cannot deliver audio from this microphone")
            }
            session.addOutput(output)
        } catch {
            logger.error("[gen \(generation, privacy: .public)] Capture setup failed after \(MicCaptureLog.milliseconds(since: setupBegan), format: .fixed(precision: 1), privacy: .public) ms: \(MicCaptureLog.errorSummary(error), privacy: .public) (\(error.localizedDescription, privacy: .private))")
            throw MicCaptureService.CaptureError.captureSetupFailed(error)
        }

        let events = AVCaptureMicSessionEvents()
        let delegate = AVCaptureMicSampleBufferDelegate(
            generation: generation,
            synchronizationClock: { [weak session] in session?.synchronizationClock },
            events: events,
            deliverBuffer: request.deliverBuffer
        )
        output.setSampleBufferDelegate(
            delegate,
            queue: DispatchQueue(label: "VJDeck.MicCapture.sampleBuffers", qos: .userInitiated)
        )

        let handle = AVCaptureSessionMicCaptureHandle(
            session: session,
            output: output,
            delegate: delegate,
            device: device,
            followsSystemDefault: choice.followsSystemDefault,
            chooseInput: request.chooseInput,
            inputNotice: choice.notice,
            events: events,
            generation: generation
        )
        var didOpen = false
        defer {
            if !didOpen {
                handle.close()
            }
        }

        // Registered before start so a failure or change during the start
        // is not missed.
        handle.observe(configurationChanged: request.configurationChanged)
        if choice.followsSystemDefault {
            let currentDefaultUID = request.chooseInput().uid
            let reason = Self.defaultInputCheckReason(
                lookedUpUID: choice.defaultInputUID,
                openedUID: device.uniqueID,
                currentUID: currentDefaultUID,
                isListed: { CaptureDeviceLookup.listedDevice(uid: $0) != nil }
            )
            if let reason {
                let current = currentDefaultUID.map { "uidHash=\(AudioDeviceLogDescriptor.shortHash($0))" } ?? "none"
                let what = reason == .changedWhileOpening ? "changed while opening" : "is listed by AVFoundation now"
                logger.notice("[gen \(generation, privacy: .public)] System default input \(current, privacy: .public) \(what, privacy: .public); checking input")
                request.configurationChanged()
            }
        }
        guard request.isCurrent() else { throw CancellationError() }

        logger.notice("[gen \(generation, privacy: .public)] startRunning begin; setup took \(MicCaptureLog.milliseconds(since: setupBegan), format: .fixed(precision: 1), privacy: .public) ms")
        let startBegan = MicCaptureLog.now()
        session.startRunning()
        let startEnded = MicCaptureLog.now()
        logger.notice("[gen \(generation, privacy: .public)] startRunning end after \(Double(startEnded &- startBegan) / 1_000_000, format: .fixed(precision: 1), privacy: .public) ms; running \(session.isRunning, privacy: .public)")

        try waitForFirstBuffer(
            session: session,
            events: events,
            request: request,
            startBegan: startBegan,
            startEnded: startEnded
        )
        didOpen = true
        return handle
    }

    /// `startRunning()` does not throw: a session that cannot start posts a
    /// runtime error on the main thread instead. So the open succeeds only
    /// once audio arrives, and fails on a runtime error, a session that
    /// stopped, an unreadable format, or no audio by the start deadline.
    /// A Bluetooth headset can take seconds to switch to its microphone, so
    /// the wait uses all the time the service allows.
    private func waitForFirstBuffer(
        session: AVCaptureSession,
        events: AVCaptureMicSessionEvents,
        request: MicCaptureOpenRequest,
        startBegan: UInt64,
        startEnded: UInt64
    ) throws {
        let generation = request.generation
        let deadline = Self.firstBufferDeadline(startDeadline: request.startDeadline, startRunningEnded: startEnded)
            ?? UInt64.max
        var stoppedSince: UInt64?

        while true {
            let state = events.state
            if let firstBuffer = state.firstBuffer {
                let delay = Double(firstBuffer.uptime &- startBegan) / 1_000_000
                if let problem = firstBuffer.unusableReason {
                    logger.error("[gen \(generation, privacy: .public)] First sample buffer \(delay, format: .fixed(precision: 1), privacy: .public) ms after startRunning began is unusable: \(problem, privacy: .public)")
                    throw MicCaptureService.CaptureError.unsupportedInputFormat(problem)
                }
                logger.notice("[gen \(generation, privacy: .public)] First sample buffer \(delay, format: .fixed(precision: 1), privacy: .public) ms after startRunning began")
                return
            }
            if state.hadRuntimeError {
                logger.error("[gen \(generation, privacy: .public)] Capture failed while starting: \(MicCaptureLog.errorSummary(state.runtimeError), privacy: .public)")
                throw MicCaptureService.CaptureError.captureStartFailed(state.runtimeError)
            }
            guard request.isCurrent() else { throw CancellationError() }

            let now = MicCaptureLog.now()
            if !session.isRunning {
                let since = stoppedSince ?? now
                stoppedSince = since
                if now &- since >= Self.nanoseconds(Self.stoppedSessionErrorGrace) {
                    logger.error("[gen \(generation, privacy: .public)] Capture session is not running and reported no error")
                    throw MicCaptureService.CaptureError.captureStartFailed(nil)
                }
            }
            if now >= deadline {
                let sinceReturn = Double(now &- startEnded) / 1_000_000_000
                logger.error("[gen \(generation, privacy: .public)] No sample buffer \(sinceReturn * 1000, format: .fixed(precision: 1), privacy: .public) ms after startRunning returned (\(MicCaptureLog.milliseconds(since: startBegan), format: .fixed(precision: 1), privacy: .public) ms after it began); running \(session.isRunning, privacy: .public)")
                throw MicCaptureService.CaptureError.noAudioAfterStart(seconds: (sinceReturn * 10).rounded() / 10)
            }
            let remaining = Double(deadline - now) / 1_000_000_000
            events.wait(whileVersionIs: state.version, upTo: min(Self.startCheckInterval, remaining))
        }
    }

    private struct DeviceChoice {
        let device: AVCaptureDevice
        let followsSystemDefault: Bool
        /// The input the system default led to when the lookup ended, for
        /// system default captures.
        let defaultInputUID: String?
        /// The default input passed over for a deck's headset.
        var skippedUID: String?
        var notice: MicInputNotice?
    }

    /// A selected device is looked up by its UID, which AVFoundation shares
    /// with Core Audio. The system default is the input MicInputChooser
    /// picks, usually Core Audio's default input, and the device the restart
    /// decision compares against; AVFoundation's own default is the fallback
    /// while AVFoundation does not list that device, unless it is a skipped
    /// headset microphone.
    private func captureDevice(for request: MicCaptureOpenRequest) throws -> DeviceChoice {
        let generation = request.generation
        switch request.selection {
        case .device(let uid, let name):
            // The service found the UID in Core Audio just before. A
            // selected device's lookup never reads the system default.
            let outcome = try CaptureDeviceLookup.system(systemDefaultUID: { nil }).wait(
                for: .selected(uid: uid),
                until: Self.giveUpTime(startDeadline: request.startDeadline),
                generation: generation,
                isCurrent: request.isCurrent
            )
            switch outcome {
            case .found(let device, _):
                return DeviceChoice(
                    device: device,
                    followsSystemDefault: false,
                    defaultInputUID: nil,
                    notice: request.chooseInput().notice
                )
            case .disconnected:
                throw MicCaptureService.CaptureError.selectedDeviceNotConnected(name: name)
            case .notListed:
                logger.error("[gen \(generation, privacy: .public)] AVFoundation did not list the selected input uidHash=\(AudioDeviceLogDescriptor.shortHash(uid), privacy: .public) before the start deadline")
                throw MicCaptureService.CaptureError.inputNotReady(name: name)
            }

        case .systemDefault:
            // The lookup rereads the choice while it waits; this is the last.
            var choice = request.chooseInput()
            let lookup = CaptureDeviceLookup.system(systemDefaultUID: {
                choice = request.chooseInput()
                return choice.uid
            })
            var defaultUID = choice.uid
            if let initialUID = defaultUID {
                let outcome = try lookup.wait(
                    for: .systemDefault(uid: initialUID),
                    until: Self.giveUpTime(startDeadline: request.startDeadline, reserving: Self.fallbackStartReserve),
                    generation: generation,
                    isCurrent: request.isCurrent
                )
                switch outcome {
                case .found(let device, let uid):
                    // A choice that differs from `uid` is caught by the check
                    // after subscribing.
                    let current = choice.uid == uid ? choice : MicInputChoice(uid: uid)
                    return DeviceChoice(
                        device: device,
                        followsSystemDefault: true,
                        defaultInputUID: uid,
                        skippedUID: current.skippedUID,
                        notice: current.notice
                    )
                case .notListed(let uid):
                    defaultUID = uid
                case .disconnected:
                    break
                }
            }
            let systemDefault = defaultUID.map { "uidHash=\(AudioDeviceLogDescriptor.shortHash($0))" } ?? "none"
            let avFoundationDefault = AVCaptureDevice.default(for: .audio)
            guard let device = avFoundationDefault, device.uniqueID != choice.skippedUID else {
                let problem = avFoundationDefault == nil ? "has no default input" : "defaults to the skipped headset microphone"
                logger.error("[gen \(generation, privacy: .public)] AVFoundation \(problem, privacy: .public); the system default input is \(systemDefault, privacy: .public)")
                guard let defaultUID else { throw MicCaptureService.CaptureError.microphoneNotAvailable }
                let name = AudioDeviceProperties.deviceID(forUID: defaultUID).flatMap {
                    AudioDeviceProperties.stringProperty(kAudioObjectPropertyName, for: $0)
                }
                throw MicCaptureService.CaptureError.inputNotReady(name: name)
            }
            logger.notice("[gen \(generation, privacy: .public)] AVFoundation does not list the system default input (\(systemDefault, privacy: .public)); using AVFoundation's default")
            return DeviceChoice(device: device, followsSystemDefault: true, defaultInputUID: defaultUID)
        }
    }

    /// Code 1: the session rejected the input; code 2: it rejected the output.
    private static func setupError(code: Int, _ description: String) -> NSError {
        NSError(
            domain: "VJDeck.MicCapture",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: description]
        )
    }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        UInt64(seconds * 1_000_000_000)
    }

    // MARK: - Diagnostics

    func logDeviceContext(generation: UInt64, selection: AudioDeviceSelection, selectedDeviceID: AudioDeviceID?) {
        let defaultInputID = AudioDeviceProperties.defaultInputDeviceID()
        let defaultOutputID = AudioDeviceProperties.defaultOutputDeviceID()

        func log(_ role: String, _ deviceID: AudioDeviceID?, fallback: String) {
            guard let deviceID else {
                logger.notice("[gen \(generation, privacy: .public)] \(role, privacy: .public): \(fallback, privacy: .public)")
                return
            }
            let descriptor = AudioDeviceLogDescriptor(
                deviceID,
                defaultInputID: defaultInputID,
                defaultOutputID: defaultOutputID
            )
            logger.notice("[gen \(generation, privacy: .public)] \(role, privacy: .public): \(descriptor.name, privacy: .private) [\(descriptor.details, privacy: .public)]")
        }

        let selectedFallback = selection.uid.map {
            "not connected [uidHash=\(AudioDeviceLogDescriptor.shortHash($0))]"
        } ?? "system default"
        log("selected input", selectedDeviceID, fallback: selectedFallback)
        log("default input", defaultInputID, fallback: "none")
        log("default output", defaultOutputID, fallback: "none")
    }
}
