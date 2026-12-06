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
}

/// What one microphone open needs from MicCaptureService.
struct MicCaptureOpenRequest {
    let generation: UInt64
    /// The selected device's current ID, resolved from its UID for this
    /// open; nil opens the system default input.
    let deviceID: AudioDeviceID?
    let bufferFrameCapacity: AVAudioFrameCount
    /// False once the service abandoned this start; a slow open should stop early.
    let isCurrent: @Sendable () -> Bool
    /// Receives raw tap buffers on the tap thread.
    let deliverBuffer: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    /// May be called from any thread, also while the open is still running;
    /// must not wait on Core Audio.
    let configurationChanged: @Sendable () -> Void
}

/// One open microphone capture. Passed between threads, but only used on
/// MicCaptureService's lifecycle queue.
protocol MicCaptureHandle: AnyObject, Sendable {
    /// Stops capture and releases the device. Called exactly once.
    func close()
    /// Called after a configuration change notification: whether capture
    /// must be reopened to keep delivering audio.
    func needsRestartAfterConfigurationChange() -> Bool
}

/// Opens microphone captures. `open` is only called on MicCaptureService's
/// lifecycle queue and may block for as long as Core Audio does.
protocol MicCaptureBackend: AnyObject, Sendable {
    func open(_ request: MicCaptureOpenRequest) throws -> MicCaptureHandle
    /// Logs device details for diagnostics. Called on a separate serial
    /// queue that nothing waits on, possibly while an open is running, so a
    /// slow device query never delays capture. `selectedDeviceID` is the
    /// selected device's current ID; nil for the system default or when the
    /// selected device is not connected.
    func logDeviceContext(generation: UInt64, selection: AudioDeviceSelection, selectedDeviceID: AudioDeviceID?)
}

struct MicrophoneInputFormatSnapshot: Equatable {
    private static let sampleRateTolerance: Double = 0.5

    let sampleRate: Double
    let channelCount: AVAudioChannelCount

    init(_ format: AVAudioFormat) {
        sampleRate = format.sampleRate
        channelCount = format.channelCount
    }

    var description: String {
        "\(channelCount)ch @ \(sampleRate)Hz"
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.channelCount == rhs.channelCount &&
            abs(lhs.sampleRate - rhs.sampleRate) < sampleRateTolerance
    }
}

struct MicrophoneTapFormatCandidate {
    enum Source: String {
        case reported = "reported node format"
        case hardware = "device hardware format"
    }

    let source: Source
    let format: AVAudioFormat
}

final class AVAudioEngineMicBackend: MicCaptureBackend {
    private static let tapInstallAttemptCount = 3
    private static let tapInstallRetryDelay: TimeInterval = 0.08

    private var logger: Logger { MicCaptureLog.logger }

    /// Distinct usable tap formats in the order to try them. With no device
    /// selected, AVAudioEngine may run input through a private default-device
    /// aggregate at the output's rate, so the node's reported format wins over
    /// the mic's nominal rate. Right after selecting a device the reported
    /// format can be stale, so the hardware format goes first.
    static func tapFormatCandidates(
        reported: AVAudioFormat?,
        hardware: AVAudioFormat?,
        deviceSelected: Bool
    ) -> [MicrophoneTapFormatCandidate] {
        let ordered: [(MicrophoneTapFormatCandidate.Source, AVAudioFormat?)] = deviceSelected
            ? [(.hardware, hardware), (.reported, reported)]
            : [(.reported, reported), (.hardware, hardware)]

        var candidates: [MicrophoneTapFormatCandidate] = []
        for (source, format) in ordered {
            guard let format, isUsableInputFormat(format) else { continue }
            let snapshot = MicrophoneInputFormatSnapshot(format)
            guard !candidates.contains(where: { MicrophoneInputFormatSnapshot($0.format) == snapshot }) else {
                continue
            }
            candidates.append(MicrophoneTapFormatCandidate(source: source, format: format))
        }
        return candidates
    }

    /// AVAudioEngine stops itself before posting a configuration change, so a
    /// stopped engine always needs a restart. A running engine keeps its tap
    /// while the tap format still matches any usable current input format
    /// (the tap may have been installed with a fallback candidate).
    static func needsRestartAfterConfigurationChange(
        engineRunning: Bool,
        tapFormat: AVAudioFormat,
        currentFormats: [AVAudioFormat?]
    ) -> Bool {
        guard engineRunning else { return true }
        let tap = MicrophoneInputFormatSnapshot(tapFormat)
        let usable = currentFormats.compactMap { $0 }.filter(isUsableInputFormat)
        return !usable.contains { MicrophoneInputFormatSnapshot($0) == tap }
    }

    static func isUsableInputFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate.isFinite && format.sampleRate > 0 && format.channelCount > 0
    }

    func open(_ request: MicCaptureOpenRequest) throws -> MicCaptureHandle {
        let generation = request.generation
        logger.notice("[gen \(generation, privacy: .public)] Opening input \(request.deviceID.map { "device \($0)" } ?? "system default", privacy: .public)")

        let engine = AVAudioEngine()
        var didInstallTap = false
        var configurationObserver: NSObjectProtocol?
        var openedHandle: MicCaptureHandle?
        defer {
            if openedHandle == nil {
                if let configurationObserver {
                    NotificationCenter.default.removeObserver(configurationObserver)
                }
                Self.teardown(engine, didInstallTap: didInstallTap)
            }
        }

        let inputNode = engine.inputNode
        if let deviceID = request.deviceID {
            try selectDevice(deviceID, on: inputNode, generation: generation)
        }
        guard request.isCurrent() else { throw CancellationError() }

        let tapFormat = try installTap(on: inputNode, request: request)
        didInstallTap = true
        guard request.isCurrent() else { throw CancellationError() }

        // Registered before start so a change during start is not missed.
        // Delivered on the posting thread; the service only schedules a
        // debounced check from it.
        let configurationChanged = request.configurationChanged
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { _ in
            configurationChanged()
        }

        logger.notice("[gen \(generation, privacy: .public)] engine.start begin")
        let startBegan = MicCaptureLog.now()
        // AVAudioEngine raises instead of returning an error when input is
        // unavailable; the wrapper turns that exception into an NSError.
        var startError: NSError?
        guard VJDeckStartAudioEngine(engine, &startError) else {
            let error: Error = startError ?? MicCaptureService.CaptureError.microphoneNotAvailable
            logger.error("[gen \(generation, privacy: .public)] engine.start failed after \(MicCaptureLog.milliseconds(since: startBegan), format: .fixed(precision: 1), privacy: .public) ms: \(String(describing: error), privacy: .public)")
            throw MicCaptureService.CaptureError.engineStartFailed(error)
        }
        logger.notice("[gen \(generation, privacy: .public)] engine.start end after \(MicCaptureLog.milliseconds(since: startBegan), format: .fixed(precision: 1), privacy: .public) ms")

        let handle = AVAudioEngineMicCaptureHandle(
            engine: engine,
            configurationObserver: configurationObserver,
            deviceID: request.deviceID,
            tapFormat: tapFormat,
            generation: generation
        )
        openedHandle = handle
        return handle
    }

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

    static func teardown(_ engine: AVAudioEngine, didInstallTap: Bool) {
        if didInstallTap {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
    }

    private func selectDevice(
        _ deviceID: AudioDeviceID,
        on inputNode: AVAudioInputNode,
        generation: UInt64
    ) throws {
        guard let audioUnit = inputNode.audioUnit else {
            logger.error("[gen \(generation, privacy: .public)] input node has no audio unit")
            throw MicCaptureService.CaptureError.microphoneNotAvailable
        }

        logger.notice("[gen \(generation, privacy: .public)] set input device \(deviceID, privacy: .public) begin")
        let began = MicCaptureLog.now()
        var id = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        let elapsed = MicCaptureLog.milliseconds(since: began)
        guard status == noErr else {
            logger.error("[gen \(generation, privacy: .public)] set input device \(deviceID, privacy: .public) failed after \(elapsed, format: .fixed(precision: 1), privacy: .public) ms: OSStatus \(status, privacy: .public)")
            throw MicCaptureService.CaptureError.deviceNotFound
        }
        logger.notice("[gen \(generation, privacy: .public)] set input device \(deviceID, privacy: .public) end after \(elapsed, format: .fixed(precision: 1), privacy: .public) ms")
    }

    /// Cycles the retries through the candidate formats.
    private func installTap(
        on inputNode: AVAudioInputNode,
        request: MicCaptureOpenRequest
    ) throws -> AVAudioFormat {
        let generation = request.generation
        let attemptCount = Self.tapInstallAttemptCount
        var lastTapInstallError: String?

        for attempt in 0..<attemptCount {
            if attempt > 0 {
                Thread.sleep(forTimeInterval: Self.tapInstallRetryDelay)
            }
            guard request.isCurrent() else { throw CancellationError() }

            let reportedFormat = inputNode.outputFormat(forBus: 0)
            let hardwareFormat = AudioDeviceProperties.hardwareInputFormat(for: request.deviceID)
            let candidates = Self.tapFormatCandidates(
                reported: reportedFormat,
                hardware: hardwareFormat,
                deviceSelected: request.deviceID != nil
            )
            let reportedDescription = MicrophoneInputFormatSnapshot(reportedFormat).description
            let hardwareDescription = hardwareFormat.map { MicrophoneInputFormatSnapshot($0).description } ?? "unavailable"

            guard !candidates.isEmpty else {
                lastTapInstallError = "invalid format \(reportedFormat)"
                logger.error("[gen \(generation, privacy: .public)] install tap attempt \(attempt + 1, privacy: .public)/\(attemptCount, privacy: .public): no usable format (reported \(reportedDescription, privacy: .public), hardware \(hardwareDescription, privacy: .public))")
                continue
            }

            let candidate = candidates[attempt % candidates.count]
            let tapDescription = MicrophoneInputFormatSnapshot(candidate.format).description
            logger.notice("[gen \(generation, privacy: .public)] install tap attempt \(attempt + 1, privacy: .public)/\(attemptCount, privacy: .public) begin: \(tapDescription, privacy: .public) from \(candidate.source.rawValue, privacy: .public) (reported \(reportedDescription, privacy: .public), hardware \(hardwareDescription, privacy: .public))")

            let began = MicCaptureLog.now()
            let deliverBuffer = request.deliverBuffer
            var tapError: NSError?
            let installed = VJDeckInstallAudioTap(
                inputNode,
                0,
                request.bufferFrameCapacity,
                candidate.format,
                { buffer, audioTime in deliverBuffer(buffer, audioTime) },
                &tapError
            )
            let elapsed = MicCaptureLog.milliseconds(since: began)

            if installed {
                logger.notice("[gen \(generation, privacy: .public)] install tap attempt \(attempt + 1, privacy: .public) end after \(elapsed, format: .fixed(precision: 1), privacy: .public) ms: installed with \(tapDescription, privacy: .public)")
                return candidate.format
            }

            let message = tapError?.localizedDescription ?? "unknown installTap failure"
            lastTapInstallError = message
            logger.error("[gen \(generation, privacy: .public)] install tap attempt \(attempt + 1, privacy: .public) failed after \(elapsed, format: .fixed(precision: 1), privacy: .public) ms with \(tapDescription, privacy: .public): \(message, privacy: .public)")
        }

        if let lastTapInstallError, lastTapInstallError.hasPrefix("invalid format ") {
            throw MicCaptureService.CaptureError.invalidInputFormat(lastTapInstallError)
        }
        throw MicCaptureService.CaptureError.tapInstallFailed(lastTapInstallError ?? "unknown installTap failure")
    }
}

/// Confined to the lifecycle queue.
private final class AVAudioEngineMicCaptureHandle: MicCaptureHandle, @unchecked Sendable {
    /// Released in `close()` so the engine always deallocates on the
    /// lifecycle queue, wherever the handle itself is last released.
    private var engine: AVAudioEngine?
    private var configurationObserver: NSObjectProtocol?
    private let deviceID: AudioDeviceID?
    private let tapFormat: AVAudioFormat
    private let generation: UInt64

    init(
        engine: AVAudioEngine,
        configurationObserver: NSObjectProtocol?,
        deviceID: AudioDeviceID?,
        tapFormat: AVAudioFormat,
        generation: UInt64
    ) {
        self.engine = engine
        self.configurationObserver = configurationObserver
        self.deviceID = deviceID
        self.tapFormat = tapFormat
        self.generation = generation
    }

    func close() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        if let engine {
            AVAudioEngineMicBackend.teardown(engine, didInstallTap: true)
        }
        engine = nil
    }

    func needsRestartAfterConfigurationChange() -> Bool {
        guard let engine else { return false }
        let logger = MicCaptureLog.logger
        let isRunning = engine.isRunning
        let nodeInputFormat = engine.inputNode.inputFormat(forBus: 0)
        let hardwareFormat = AudioDeviceProperties.hardwareInputFormat(for: deviceID)
        let needsRestart = AVAudioEngineMicBackend.needsRestartAfterConfigurationChange(
            engineRunning: isRunning,
            tapFormat: tapFormat,
            currentFormats: [nodeInputFormat, hardwareFormat]
        )

        let tapDescription = MicrophoneInputFormatSnapshot(tapFormat).description
        let nodeDescription = MicrophoneInputFormatSnapshot(nodeInputFormat).description
        let hardwareDescription = hardwareFormat.map { MicrophoneInputFormatSnapshot($0).description } ?? "unavailable"
        let hasUsableFormat = AVAudioEngineMicBackend.isUsableInputFormat(nodeInputFormat) ||
            hardwareFormat.map(AVAudioEngineMicBackend.isUsableInputFormat) == true
        if hasUsableFormat {
            logger.notice("[gen \(self.generation, privacy: .public)] configuration check: engine running \(isRunning, privacy: .public), tap \(tapDescription, privacy: .public), node input \(nodeDescription, privacy: .public), hardware \(hardwareDescription, privacy: .public) -> \(needsRestart ? "restart" : "keep", privacy: .public)")
        } else {
            logger.error("[gen \(self.generation, privacy: .public)] configuration check: no usable input format (engine running \(isRunning, privacy: .public), tap \(tapDescription, privacy: .public), node input \(nodeDescription, privacy: .public), hardware \(hardwareDescription, privacy: .public)) -> restart")
        }
        return needsRestart
    }
}
