import AVFoundation
import CoreAudio
import CoreMedia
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

// MARK: - Device lookup

/// Waits for AVFoundation to list an input that Core Audio has.
/// AVFoundation lists a device some time after Core Audio does, e.g. right
/// after a Bluetooth headset reconnects, and only learns about it while the
/// main run loop runs. Generic over the device so tests can run it on a
/// simulated clock.
struct CaptureDeviceLookup<Device> {
    enum Target {
        /// A device selected in Settings. The wait ends early once Core
        /// Audio no longer has it.
        case selected(uid: String)
        /// The input the system default leads to (see `defaultInputUID`),
        /// which had this UID when the open began. The wait follows it when
        /// it moves.
        case systemDefault(uid: String)
    }

    enum Outcome {
        /// `uid` is the device's; for the system default it can differ from
        /// the target's.
        case found(Device, uid: String)
        /// AVFoundation did not list `uid` by the deadline, though Core Audio
        /// still has it.
        case notListed(uid: String)
        /// Core Audio no longer has the selected device.
        case disconnected
    }

    static var pollInterval: TimeInterval { 0.05 }
    /// How often the wait checks Core Audio for a selected device that
    /// disconnected or a default input that moved.
    static var recheckInterval: TimeInterval { 0.5 }

    /// AVFoundation's connected device with this UID, if it lists one.
    let device: (String) -> Device?
    /// The UID of the input the system default leads to: Core Audio's
    /// default input, or the one MicInputChooser opens in its place.
    let defaultInputUID: () -> String?
    /// Whether Core Audio has a device with this UID.
    let coreAudioHasDevice: (String) -> Bool
    /// In `MicCaptureLog.now()` nanoseconds.
    let now: () -> UInt64
    let sleep: (TimeInterval) -> Void

    func wait(
        for target: Target,
        until deadline: UInt64,
        generation: UInt64,
        isCurrent: () -> Bool
    ) throws -> Outcome {
        let logger = MicCaptureLog.logger
        var uid: String
        let followsDefault: Bool
        switch target {
        case .selected(let selected):
            uid = selected
            followsDefault = false
        case .systemDefault(let initial):
            uid = initial
            followsDefault = true
        }
        let began = now()
        var nextRecheck = began + Self.nanoseconds(Self.recheckInterval)
        var isWaiting = false

        while true {
            guard isCurrent() else { throw CancellationError() }
            if let device = device(uid) {
                if isWaiting {
                    logger.notice("[gen \(generation, privacy: .public)] AVFoundation listed the input after \(Self.milliseconds(now() &- began), format: .fixed(precision: 1), privacy: .public) ms")
                }
                return .found(device, uid: uid)
            }

            let time = now()
            if time >= nextRecheck || time >= deadline {
                nextRecheck = time + Self.nanoseconds(Self.recheckInterval)
                if !followsDefault {
                    guard coreAudioHasDevice(uid) else {
                        logger.error("[gen \(generation, privacy: .public)] The selected input uidHash=\(AudioDeviceLogDescriptor.shortHash(uid), privacy: .public) disconnected after \(Self.milliseconds(time &- began), format: .fixed(precision: 1), privacy: .public) ms, before AVFoundation listed it")
                        return .disconnected
                    }
                } else if let current = defaultInputUID(), current != uid {
                    // Opening the old default could take a Bluetooth headset
                    // into its call profile for nothing.
                    logger.notice("[gen \(generation, privacy: .public)] System default input moved to uidHash=\(AudioDeviceLogDescriptor.shortHash(current), privacy: .public) while waiting; looking it up instead")
                    uid = current
                    continue
                }
            }
            guard time < deadline else {
                logger.notice("[gen \(generation, privacy: .public)] AVFoundation still does not list uidHash=\(AudioDeviceLogDescriptor.shortHash(uid), privacy: .public) after \(Self.milliseconds(time &- began), format: .fixed(precision: 1), privacy: .public) ms")
                return .notListed(uid: uid)
            }
            if !isWaiting {
                isWaiting = true
                logger.notice("[gen \(generation, privacy: .public)] AVFoundation does not list uidHash=\(AudioDeviceLogDescriptor.shortHash(uid), privacy: .public) yet; waiting up to \(Self.milliseconds(deadline - time), format: .fixed(precision: 0), privacy: .public) ms")
            }
            sleep(min(Self.pollInterval, Double(deadline - time) / 1_000_000_000))
        }
    }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        UInt64(seconds * 1_000_000_000)
    }

    private static func milliseconds(_ nanoseconds: UInt64) -> Double {
        Double(nanoseconds) / 1_000_000
    }
}

extension CaptureDeviceLookup where Device == AVCaptureDevice {
    /// AVFoundation and Core Audio, on the real clock. A system default
    /// lookup follows `systemDefaultUID`.
    static func system(systemDefaultUID: @escaping () -> String?) -> CaptureDeviceLookup<AVCaptureDevice> {
        CaptureDeviceLookup(
            device: listedDevice(uid:),
            defaultInputUID: systemDefaultUID,
            coreAudioHasDevice: { AudioDeviceProperties.deviceID(forUID: $0) != nil },
            now: { MicCaptureLog.now() },
            sleep: { Thread.sleep(forTimeInterval: $0) }
        )
    }

    /// AVFoundation's connected device with this UID, if it lists one.
    static func listedDevice(uid: String) -> AVCaptureDevice? {
        guard let device = AVCaptureDevice(uniqueID: uid), device.isConnected else { return nil }
        return device
    }
}

// MARK: - Capture handle

/// Confined to the lifecycle queue. The notification observers it installs
/// run on the posting thread and only touch `events` and
/// `configurationChanged`.
private final class AVCaptureSessionMicCaptureHandle: MicCaptureHandle, @unchecked Sendable {
    /// Released in `close()` so the session always stops and deallocates on
    /// the lifecycle queue, wherever the handle itself is last released.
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

// MARK: - Session events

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

// MARK: - Sample buffers

/// Converts and forwards the session's sample buffers. Its state is only
/// used on the sample-buffer queue, which calls it serially.
final class AVCaptureMicSampleBufferDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate,
    @unchecked Sendable {
    private let generation: UInt64
    private let synchronizationClock: () -> CMClock?
    private let events: AVCaptureMicSessionEvents
    private let deliverBuffer: @Sendable (AVAudioPCMBuffer, AVAudioTime?) -> Void
    private let converter = MicCaptureSampleBufferConverter()
    /// The session's synchronization clock, which the timestamps are on.
    /// It exists only once the session runs, so it is read with the first
    /// buffer.
    private var clock: CMClock?
    private var didLogMissingClock = false
    private var didRecordFirstBuffer = false
    private var loggedFormat: MicCaptureSampleBufferConverter.SourceFormat?
    private var loggedFailure: MicCaptureSampleBufferConverter.ConversionError?

    /// `synchronizationClock` reads the session's clock; it must not keep
    /// the session alive.
    init(
        generation: UInt64,
        synchronizationClock: @escaping () -> CMClock?,
        events: AVCaptureMicSessionEvents,
        deliverBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime?) -> Void
    ) {
        self.generation = generation
        self.synchronizationClock = synchronizationClock
        self.events = events
        self.deliverBuffer = deliverBuffer
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        process(sampleBuffer)
    }

    /// Converts and delivers one sample buffer, and records the first one
    /// the open waits for.
    func process(_ sampleBuffer: CMSampleBuffer) {
        if clock == nil {
            clock = synchronizationClock()
            if clock == nil, !didLogMissingClock {
                didLogMissingClock = true
                MicCaptureLog.logger.notice("[gen \(self.generation, privacy: .public)] No synchronization clock yet; reading timestamps as host time")
            }
        }

        let result = converter.convert(sampleBuffer)
        if !didRecordFirstBuffer {
            // A format the converter cannot read fails the open; a buffer
            // without samples is skipped and the open waits for the next.
            switch result {
            case .success:
                didRecordFirstBuffer = true
                events.recordFirstBuffer(unusableReason: nil)
            case .failure(let error) where error.isFormatProblem:
                didRecordFirstBuffer = true
                events.recordFirstBuffer(unusableReason: error.description)
            case .failure:
                break
            }
        }

        switch result {
        case .success(let buffer):
            if let format = converter.sourceFormat, format != loggedFormat {
                loggedFormat = format
                MicCaptureLog.logger.notice("[gen \(self.generation, privacy: .public)] Capture format: \(format.description, privacy: .public); \(buffer.frameLength, privacy: .public) frames in this buffer")
            }
            let audioTime = MicCaptureTimestamp.audioTime(
                forPresentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                on: clock
            )
            deliverBuffer(buffer, audioTime)
        case .failure(let error):
            if error != loggedFailure {
                loggedFailure = error
                MicCaptureLog.logger.error("[gen \(self.generation, privacy: .public)] Dropped a sample buffer: \(error.description, privacy: .public)")
            }
        }
    }
}

/// Turns capture sample buffers into mono Float32 buffers that hold
/// channel 0 at the source rate. One per capture, used serially. The output
/// buffer is reused, so each result is only valid until the next call.
final class MicCaptureSampleBufferConverter {
    struct SourceFormat: Equatable, CustomStringConvertible {
        let sampleRate: Double
        let channelCount: UInt32
        let isInterleaved: Bool

        var description: String {
            let layout = channelCount == 1 ? "" : isInterleaved ? " interleaved" : " non-interleaved"
            return "\(channelCount)ch @ \(sampleRate)Hz Float32\(layout)"
        }
    }

    enum ConversionError: Error, Equatable, CustomStringConvertible {
        case noFormatDescription
        case unsupportedFormat(String)
        case noAudioData(OSStatus)

        /// The buffer's format cannot be read, so later buffers cannot be
        /// either; `.noAudioData` concerns this buffer only.
        var isFormatProblem: Bool {
            switch self {
            case .noFormatDescription, .unsupportedFormat: return true
            case .noAudioData: return false
            }
        }

        var description: String {
            switch self {
            case .noFormatDescription: return "no audio format description"
            case .unsupportedFormat(let format): return "unsupported format \(format)"
            case .noAudioData(let status): return "no audio data (OSStatus \(status))"
            }
        }
    }

    /// Enough for any capture buffer seen so far (about 470 frames), so the
    /// output buffer is normally allocated once.
    private static let minimumFrameCapacity: AVAudioFrameCount = 4096

    /// The format of the last buffer converted.
    private(set) var sourceFormat: SourceFormat?
    private var outputBuffer: AVAudioPCMBuffer?
    private var bufferListStorage: UnsafeMutableRawPointer?
    private var bufferListCapacity = 0

    deinit {
        bufferListStorage?.deallocate()
    }

    func convert(_ sampleBuffer: CMSampleBuffer) -> Result<AVAudioPCMBuffer, ConversionError> {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return .failure(.noFormatDescription)
        }
        let asbd = description.pointee
        guard let format = Self.supportedFormat(asbd) else {
            return .failure(.unsupportedFormat(Self.summary(asbd)))
        }

        var bufferListSize = 0
        var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard status == noErr, bufferListSize > 0 else { return .failure(.noAudioData(status)) }

        let bufferList = reusableBufferList(byteCount: bufferListSize)
        var blockBuffer: CMBlockBuffer?
        status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: bufferList,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return .failure(.noAudioData(status)) }

        // The block buffer owns the samples the list points into.
        return withExtendedLifetime(blockBuffer) {
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            // Channel 0 is the first buffer: on its own when non-interleaved,
            // every `stride`-th sample when interleaved.
            guard let first = buffers.first, let data = first.mData else {
                return .failure(.noAudioData(noErr))
            }
            let stride = format.isInterleaved ? Int(format.channelCount) : 1
            let framesInBuffer = Int(first.mDataByteSize) / (stride * MemoryLayout<Float>.size)
            let frameCount = min(CMSampleBufferGetNumSamples(sampleBuffer), framesInBuffer)
            guard frameCount > 0,
                  let output = reusableOutputBuffer(sampleRate: format.sampleRate, frameCount: AVAudioFrameCount(frameCount)),
                  let destination = output.floatChannelData?[0] else {
                return .failure(.noAudioData(noErr))
            }

            let source = data.assumingMemoryBound(to: Float.self)
            if stride == 1 {
                destination.update(from: source, count: frameCount)
            } else {
                for frame in 0..<frameCount {
                    destination[frame] = source[frame * stride]
                }
            }
            output.frameLength = AVAudioFrameCount(frameCount)
            sourceFormat = format
            return .success(output)
        }
    }

    /// Native-endian, packed linear PCM Float32 only, which is what
    /// `AVCaptureSessionMicBackend.audioSettings` asks for.
    static func supportedFormat(_ asbd: AudioStreamBasicDescription) -> SourceFormat? {
        let flags = asbd.mFormatFlags
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              flags & kAudioFormatFlagIsFloat != 0,
              flags & kAudioFormatFlagIsBigEndian == 0,
              asbd.mBitsPerChannel == 32,
              asbd.mFramesPerPacket == 1,
              asbd.mChannelsPerFrame > 0,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0 else {
            return nil
        }
        let isInterleaved = flags & kAudioFormatFlagIsNonInterleaved == 0
        let samplesPerFrame = isInterleaved ? asbd.mChannelsPerFrame : 1
        guard asbd.mBytesPerFrame == samplesPerFrame * UInt32(MemoryLayout<Float>.size) else { return nil }
        return SourceFormat(
            sampleRate: asbd.mSampleRate,
            channelCount: asbd.mChannelsPerFrame,
            isInterleaved: isInterleaved
        )
    }

    private static func summary(_ asbd: AudioStreamBasicDescription) -> String {
        let id = asbd.mFormatID
        let bytes = [24, 16, 8, 0].map { UInt8((id >> $0) & 0xFF) }
        let formatID = bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
            ? String(decoding: bytes, as: UTF8.self)
            : String(format: "0x%08x", id)
        return "'\(formatID)' \(asbd.mSampleRate)Hz \(asbd.mChannelsPerFrame)ch \(asbd.mBitsPerChannel)bit flags 0x\(String(asbd.mFormatFlags, radix: 16)) \(asbd.mBytesPerFrame) bytes/frame"
    }

    private func reusableBufferList(byteCount: Int) -> UnsafeMutablePointer<AudioBufferList> {
        if byteCount > bufferListCapacity {
            bufferListStorage?.deallocate()
            bufferListStorage = UnsafeMutableRawPointer.allocate(
                byteCount: byteCount,
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            bufferListCapacity = byteCount
        }
        return bufferListStorage!.bindMemory(to: AudioBufferList.self, capacity: 1)
    }

    private func reusableOutputBuffer(sampleRate: Double, frameCount: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let outputBuffer,
           outputBuffer.format.sampleRate == sampleRate,
           outputBuffer.frameCapacity >= frameCount {
            return outputBuffer
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: max(frameCount, Self.minimumFrameCapacity)
              ) else {
            return nil
        }
        outputBuffer = buffer
        return buffer
    }
}

// MARK: - Timestamps

enum MicCaptureTimestamp {
    /// The host time of a capture presentation time. Capture timestamps are
    /// on the session's synchronization clock, an audio device clock that
    /// drifts from host time by the device's clock error (about 4 µs per
    /// second on the built-in microphone), so they are converted through
    /// that clock. Without a clock the time is read as host time directly.
    /// nil for a time that has no host time.
    static func audioTime(forPresentationTime presentationTime: CMTime, on clock: CMClockOrTimebase?) -> AVAudioTime? {
        guard presentationTime.isValid, presentationTime.isNumeric else { return nil }
        let hostTime = clock.map {
            CMSyncConvertTime(presentationTime, from: $0, to: CMClockGetHostTimeClock())
        } ?? presentationTime
        guard hostTime.isValid, hostTime.isNumeric, hostTime.seconds > 0 else { return nil }
        return AVAudioTime(hostTime: CMClockConvertHostTimeToSystemUnits(hostTime))
    }
}

// MARK: - Default input changes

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
