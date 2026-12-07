import AVFoundation
import Accelerate
import CoreAudio
import os

/// The Core Audio side of one deck's playback: an engine that pulls samples
/// from the render block and plays them on an output device. Any of these
/// calls can block for as long as Core Audio does, so PCMAudioEngine makes
/// them only on its lifecycle queue.
protocol PCMAudioOutput: AnyObject {
    var isRunning: Bool { get }
    /// Connects the source to the output again and starts it. Aggregate and
    /// multi-output devices can change the hardware format, which
    /// invalidates the previous connection.
    func start() throws
    func stop()
    /// Moves the stopped output to `deviceID`; noErr on success.
    func setDevice(_ deviceID: AudioDeviceID) -> OSStatus
    /// Seconds from render to audible on the current output device.
    func deviceLatency() -> Double
    /// Stops the output and detaches the source. Called once, last; the
    /// engine is freed with the output object.
    func tearDown()
}

/// What PCMAudioEngine gives a new output.
struct PCMAudioOutputRequest {
    let format: AVAudioFormat
    let render: AVAudioSourceNodeRenderBlock
    /// Call on any thread when Core Audio changed the output's
    /// configuration. Returns at once; any restart runs on the lifecycle queue.
    let configurationChanged: () -> Void
}

typealias PCMAudioOutputFactory = (PCMAudioOutputRequest) -> PCMAudioOutput

/// The production output: an AVAudioEngine whose source node calls the
/// render block.
final class AVAudioEngineOutput: PCMAudioOutput {
    /// The guarded calls fill in their error whenever they fail.
    private static let unknownFailure = NSError(domain: "com.bada.VJDeck.PCMAudio", code: -1)

    private let engine = AVAudioEngine()
    private let sourceNode: AVAudioSourceNode
    private let format: AVAudioFormat
    private var configurationObserver: NSObjectProtocol?

    init(_ request: PCMAudioOutputRequest) {
        format = request.format
        sourceNode = AVAudioSourceNode(format: request.format, renderBlock: request.render)
        engine.attach(sourceNode)
        // Without a queue the handler runs on the posting thread, which can
        // be Core Audio's own; it only hands the work to the lifecycle queue.
        let configurationChanged = request.configurationChanged
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            configurationChanged()
        }
    }

    deinit {
        removeConfigurationObserver()
    }

    var isRunning: Bool { engine.isRunning }

    func start() throws {
        var error: NSError?
        guard VJDeckConnectToMainMixer(engine, sourceNode, format, &error) else {
            throw error ?? Self.unknownFailure
        }
        guard VJDeckStartAudioEngine(engine, &error) else {
            throw error ?? Self.unknownFailure
        }
    }

    func stop() {
        engine.stop()
    }

    func setDevice(_ deviceID: AudioDeviceID) -> OSStatus {
        guard let audioUnit = engine.outputNode.audioUnit else { return kAudioUnitErr_Uninitialized }
        var id = deviceID
        return AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
    }

    /// Queries the current output device directly. `outputNode.presentationLatency`
    /// often under-reports — this sums device latency, safety offset, I/O buffer,
    /// and stream latency per Apple's CoreAudio guidance.
    func deviceLatency() -> Double {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)

        if let audioUnit = engine.outputNode.audioUnit {
            AudioUnitGetProperty(audioUnit,
                                 kAudioOutputUnitProperty_CurrentDevice,
                                 kAudioUnitScope_Global,
                                 0, &deviceID, &size)
        }

        // Fall back to system default output device when the audio unit
        // hasn't been assigned one yet (common on first engine.start()).
        if deviceID == 0 {
            var defaultAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var defaultSize = UInt32(MemoryLayout<AudioDeviceID>.size)
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                        &defaultAddr, 0, nil, &defaultSize, &deviceID)
        }

        guard deviceID != 0 else { return 0 }

        func queryUInt32(_ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32 {
            var value: UInt32 = 0
            var sz = UInt32(MemoryLayout<UInt32>.size)
            var addr = AudioObjectPropertyAddress(mSelector: selector,
                                                   mScope: scope,
                                                   mElement: kAudioObjectPropertyElementMain)
            AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &sz, &value)
            return value
        }

        let deviceLatency = queryUInt32(kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeOutput)
        let safetyOffset = queryUInt32(kAudioDevicePropertySafetyOffset, scope: kAudioDevicePropertyScopeOutput)
        let bufferFrames = queryUInt32(kAudioDevicePropertyBufferFrameSize)

        // Stream latency — first output stream
        var streamLatency: UInt32 = 0
        var streamsAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                      mScope: kAudioDevicePropertyScopeOutput,
                                                      mElement: kAudioObjectPropertyElementMain)
        var streamsSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &streamsSize) == noErr,
           streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) {
            var streamID: AudioStreamID = 0
            var sz = UInt32(MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(deviceID, &streamsAddr, 0, nil, &sz, &streamID) == noErr {
                var latAddr = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyLatency,
                                                         mScope: kAudioObjectPropertyScopeGlobal,
                                                         mElement: kAudioObjectPropertyElementMain)
                var latSize = UInt32(MemoryLayout<UInt32>.size)
                AudioObjectGetPropertyData(streamID, &latAddr, 0, nil, &latSize, &streamLatency)
            }
        }

        return Self.latencySeconds(
            frames: [deviceLatency, safetyOffset, bufferFrames, streamLatency],
            deviceSampleRate: AudioDeviceProperties.nominalSampleRate(for: deviceID),
            fallbackSampleRate: format.sampleRate
        )
    }

    /// Core Audio counts these latencies in frames of the device's own
    /// sample rate, which can differ from the deck's 44.1 kHz: 48 or 96 kHz
    /// on many interfaces, 16 kHz for a Bluetooth headset in its call
    /// profile (vjdeck/app#18). Without a usable device rate the deck's is
    /// the best guess. Sums as Double, so no reported value can overflow.
    static func latencySeconds(frames: [UInt32], deviceSampleRate: Double?, fallbackSampleRate: Double) -> Double {
        let totalFrames = frames.reduce(0) { $0 + Double($1) }
        guard let deviceSampleRate, deviceSampleRate.isFinite, deviceSampleRate > 0 else {
            return totalFrames / fallbackSampleRate
        }
        return totalFrames / deviceSampleRate
    }

    func tearDown() {
        removeConfigurationObserver()
        engine.stop()
        engine.detach(sourceNode)
    }

    private func removeConfigurationObserver() {
        guard let configurationObserver else { return }
        NotificationCenter.default.removeObserver(configurationObserver)
        self.configurationObserver = nil
    }
}

/// Unified audio engine that plays PCM samples directly via AVAudioSourceNode.
/// Supports forward/reverse playback, variable rate, volume with normalize gain, and scratch.
///
/// Every Core Audio call (creating the output, starting, stopping, switching
/// devices, reading latency, tearing down) goes through `output` on
/// `lifecycleQueue`. The device lookups (`resolve`, `defaultOutputDeviceID`)
/// also run there, through `deviceDirectory`. Callers on the main thread only
/// hand over a request. `lifecycleLock` guards the request bookkeeping; it is
/// never held across Core Audio, and the render thread never takes it.
/// `stateLock` may be taken inside it, never the other way round.
final class PCMAudioEngine {
    private static let logger = Logger(subsystem: "VJDeck", category: "PCMAudio")
    private static let scratchVelocityLifetime: Double = 0.05
    /// Failed restarts are retried this many times.
    private static let restartRetryLimit = 3

    private let makeOutput: PCMAudioOutputFactory
    private let deviceDirectory: AudioDeviceDirectory
    private let restartRetryDelay: TimeInterval
    private let lifecycleQueue = DispatchQueue(label: "VJDeck.PCMAudio.lifecycle", qos: .userInitiated)
    /// Lifecycle queue only. Queued blocks hold self weakly and touch this
    /// only while they hold self, so deinit can take it over.
    private var output: PCMAudioOutput?

    private let lifecycleLock = NSLock()
    /// Bumped by cleanup(). Switches queued and configuration changes posted
    /// for an earlier generation are dropped.
    private var outputGeneration: UInt64 = 0
    /// The newest output device request; an older one still queued is skipped.
    private var latestDeviceRequest: UInt64 = 0
    /// The newest request that reached the lifecycle queue. While it trails
    /// `latestDeviceRequest`, a queued switch will restart the output.
    private var handledDeviceRequest: UInt64 = 0
    /// The generation whose configuration check is queued and has not begun;
    /// changes posted meanwhile share that check.
    private var queuedConfigurationCheck: UInt64?

    // Signalsmith Stretch for master tempo (pitch-preserving rate change).
    // Replaces AVAudioUnitTimePitch which added ~90ms baseline chain latency.
    private var stretchCtx: SignalsmithStretchRef?
    private static let stretchBufferMax = 16384
    private var stretchInputBuffer = [Float](repeating: 0, count: PCMAudioEngine.stretchBufferMax)
    // Signalsmith's own algorithmic output latency in seconds — added to
    // `outputLatency` when MT is on so video sync accounts for the extra delay.
    private var stretchLatencySeconds: Double = 0
    // Cached latency values (in samples) so the render callback can compute
    // `outputSeekLength` in Swift instead of bridging into C++ every time.
    private var stretchInputLatencySamples: Int = 0
    private var stretchOutputLatencySamples: Int = 0
    // Tracks whether last callback used the stretch path; when false→true we
    // prime Signalsmith via `outputSeek` so the first output samples are
    // aligned (no preRoll silence, no click at the rate=1.0 boundary).
    private var wasStretchPath: Bool = false
    // Signalsmith is NOT thread-safe. When `seek`/`load` need to invalidate its
    // internal state they set this flag (under `stateLock`); the render callback
    // performs the actual `reset()` on its own thread. Prevents state corruption
    // that manifested as loud garbage output + decoder crashes.
    private var _pendingStretchReset: Bool = false
    // Fractional input frames owed to the next master-tempo callback. Protected
    // by stateLock alongside _position so a seek cannot keep an old remainder.
    private var _stretchInputRemainder: Double = 0

    // Audio data (swapped under lock)
    private var samples: [Float] = []
    private var sampleCount: Int = 0
    private let sampleRate: Double = 44100

    // Original peak for normalize toggle
    private(set) var originalPeak: Float = 1.0
    /// Written on the lifecycle queue after each start and read by the
    /// playback clock, so it changes only under stateLock.
    private var outputLatency: Double = 0

    // Render state (audio thread access via lock)
    private let stateLock = os_unfair_lock_t.allocate(capacity: 1)
    private var _position: Double = 0
    private var _rate: Double = 1.0
    private var _volume: Float = 1.0
    private var _gain: Float = 1.0      // 1 / originalPeak when normalized, 1.0 when not
    private var _isPlaying: Bool = false
    private var _isLooping: Bool = true
    /// Samples at or after this index render as silence (a playback range's out point).
    private var _playableEndSample: Int = .max
    private var _masterTempo: Bool = false
    private var _playbackRate: Double = 1.0
    private var _isScrubbing: Bool = false
    private var _scratchVelocity: Double = 0  // source samples per output sample (smoothed)
    private var _scratchPrevPos: Double = 0
    private var _scratchPrevTime: Double = 0
    // Wall-clock + sample position captured on play() — used by `currentTime`
    // to freeze the display at play-start during HW buffer priming. Prevents
    // the visible backward drift that would otherwise occur when the getter
    // switches from raw (paused) to `raw - latency` (playing) while no audio
    // is audible yet. The wall-clock stamp is re-anchored to the first render
    // callback after play/seek/endScratch so the freeze window covers exactly
    // from first-render to first-audible (eliminates the brief post-freeze
    // dip caused by render-callback startup delay).
    private var _playStartWallTime: CFTimeInterval = 0
    private var _playStartPos: Double = 0
    private var _needsPlayStartAnchor: Bool = false
    /// The newest device request whose switch has not finished; 0 when none.
    /// The render callback plays silence while it is set.
    private var _pendingDeviceRequest: UInt64 = 0
    // Prevent an in-flight render callback from overwriting a seek/pause/stop
    // position with the stale local position it captured before the jump.
    private var _positionGeneration: UInt64 = 0
    // When true, `currentTime` applies HW+stretch output latency compensation
    // (scaled by `_playbackRate` for forward; reverse skips via its own
    // branch). Set by play()/seek-while-playing/endScratch-while-playing.
    // Cleared by stop()/seek-while-paused/endScratch-while-paused/load() and
    // by pause() after rewinding `_position` to the last-displayed (audible)
    // source position. The pause rewind keeps paused display on the same raw
    // axis the freeze uses, so the next play press has no `rate × latency`
    // forward jump. Also cleared by setRate when exiting reverse.
    private var _latencyDisplay: Bool = false

    /// Tests pass `makeOutput` and `deviceDirectory` to stand in for Core
    /// Audio, and a shorter `restartRetryDelay`.
    init(
        makeOutput: @escaping PCMAudioOutputFactory = { AVAudioEngineOutput($0) },
        deviceDirectory: AudioDeviceDirectory = .system,
        restartRetryDelay: TimeInterval = 0.3
    ) {
        self.makeOutput = makeOutput
        self.deviceDirectory = deviceDirectory
        self.restartRetryDelay = restartRetryDelay
        stateLock.initialize(to: os_unfair_lock())
    }

    deinit {
        // No queued block holds self now, so the output is ours to hand over.
        // Its teardown still runs on the lifecycle queue: deinit can run on
        // any thread, including the main thread, the render thread when a
        // callback held the last reference, the lifecycle queue, and the
        // background thread that runs the player's cleanup.
        if let output {
            lifecycleQueue.async { output.tearDown() }
        }
        // Only the render callback uses Signalsmith concurrently, and it can
        // no longer reach self.
        if let ctx = stretchCtx {
            SignalsmithStretchDestroy(ctx)
        }
        stateLock.deinitialize(count: 1)
        stateLock.deallocate()
    }

    // MARK: - Load

    /// Creates and starts the output on the first load, resolving
    /// `outputDevice` through Core Audio. This waits on the lifecycle queue,
    /// so later switches and restarts queue behind it and the output latency
    /// is known on return: call it off the main thread.
    func load(samples: [Float], originalPeak: Float, normalizeAudio: Bool, outputDevice: AudioDeviceSelection) {
        replaceSamples(samples, originalPeak: originalPeak, normalizeAudio: normalizeAudio)
        lifecycleQueue.sync {
            if output == nil { setUpOutput(outputDevice: outputDevice) }
        }
    }

    private func replaceSamples(_ samples: [Float], originalPeak: Float, normalizeAudio: Bool) {
        var oldSamples: [Float]?

        os_unfair_lock_lock(stateLock)
        oldSamples = self.samples
        self.samples = samples
        self.sampleCount = samples.count
        self.originalPeak = originalPeak
        _position = 0
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        _gain = normalizeAudio && originalPeak > 0 ? 1.0 / originalPeak : 1.0
        _pendingStretchReset = true
        _latencyDisplay = false
        os_unfair_lock_unlock(stateLock)

        _ = oldSamples  // deallocate outside lock
    }

    // MARK: - Output Setup (lifecycle queue)

    private func setUpOutput(outputDevice: AudioDeviceSelection) {
        // Create Signalsmith Stretch for master tempo processing.
        // `cheaper=true` → ~10-15ms internal latency; only engaged when master tempo ON.
        if stretchCtx == nil {
            stretchCtx = SignalsmithStretchCreate(1, sampleRate, true)
        }
        if let ctx = stretchCtx {
            stretchInputLatencySamples = Int(SignalsmithStretchInputLatency(ctx))
            stretchOutputLatencySamples = Int(SignalsmithStretchOutputLatency(ctx))
            stretchLatencySeconds = Double(stretchOutputLatencySamples) / sampleRate
            warmUpStretch(ctx)
        }

        let generation = lifecycleLock.withLock { outputGeneration }
        let output = makeOutput(PCMAudioOutputRequest(
            format: AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!,
            render: { [weak self] isSilence, _, frameCount, outputData in
                guard let self else {
                    let abl = UnsafeMutableAudioBufferListPointer(outputData)
                    for buf in abl { memset(buf.mData, 0, Int(buf.mDataByteSize)) }
                    isSilence.pointee = true
                    return noErr
                }
                return self.render(isSilence: isSilence, frameCount: frameCount, outputData: outputData)
            },
            configurationChanged: { [weak self] in
                self?.outputConfigurationChanged(generation: generation)
            }
        ))
        self.output = output

        // Apply global default output device before starting (per-deck override applied by PlayerViewModel).
        // A saved device that is not connected starts on the system default
        // and stays saved; PlayerViewModel switches back when it reconnects.
        let outputDeviceID: AudioDeviceID?
        switch deviceDirectory.resolve(outputDevice) {
        case .systemDefault:
            outputDeviceID = nil
        case .device(let deviceID):
            outputDeviceID = deviceID
        case .notConnected:
            outputDeviceID = nil
            Self.logger.notice("Saved output device is not connected; starting on the system default")
        }
        if let deviceID = outputDeviceID {
            let status = output.setDevice(deviceID)
            if status != noErr {
                Self.logger.error("Failed to apply saved output device \(deviceID, privacy: .public): \(status, privacy: .public). Falling back to system default.")
                if let defaultID = deviceDirectory.query.defaultOutputDeviceID() {
                    let fallbackStatus = output.setDevice(defaultID)
                    if fallbackStatus != noErr {
                        Self.logger.error("Failed to apply system default output device \(defaultID, privacy: .public): \(fallbackStatus, privacy: .public)")
                    }
                }
            }
        }

        do {
            try output.start()
            updateOutputLatency(output, reason: "Engine started")
        } catch {
            if let deviceID = outputDeviceID {
                Self.logger.error("Engine start failed for saved output device \(deviceID, privacy: .public): \(String(describing: error), privacy: .public). Falling back to system default.")
                if let defaultID = deviceDirectory.query.defaultOutputDeviceID() {
                    let status = output.setDevice(defaultID)
                    if status == noErr {
                        do {
                            try output.start()
                            updateOutputLatency(output, reason: "Engine started with system default output")
                        } catch {
                            Self.logger.error("Engine start failed after system default fallback: \(String(describing: error), privacy: .public)")
                        }
                    } else {
                        Self.logger.error("Failed to apply system default output device \(defaultID, privacy: .public): \(status, privacy: .public)")
                    }
                }
            } else {
                Self.logger.error("Engine start failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: - Output Device

    /// Switches the output to `deviceID`; nil means the system default.
    /// Takes an ID PlayerViewModel already resolved from the saved UID, and
    /// falls back to the system default if the device is gone. Returns at
    /// once: the switch runs on the lifecycle queue, and a newer request
    /// replaces one that has not begun yet. Once this returns, the deck
    /// renders silence until the newest switch has started the output on
    /// its device (or failed to), so nothing plays on the old device.
    func setOutputDevice(_ deviceID: AudioDeviceID?) {
        let (generation, request) = lifecycleLock.withLock { () -> (UInt64, UInt64) in
            latestDeviceRequest &+= 1
            // Under lifecycleLock, so the pending request always follows the
            // request order. The render thread takes only stateLock.
            os_unfair_lock_lock(stateLock)
            _pendingDeviceRequest = latestDeviceRequest
            os_unfair_lock_unlock(stateLock)
            return (outputGeneration, latestDeviceRequest)
        }
        lifecycleQueue.async { [weak self] in
            self?.switchOutputDevice(to: deviceID, request: request, generation: generation)
        }
    }

    /// Lifecycle queue only. Always ends by starting the output, which is
    /// meant to run for as long as it exists, so a switch also recovers an
    /// output that stopped and could not restart. Every request ends its own
    /// silence on the way out; a newer one keeps the deck silent until it
    /// finishes.
    private func switchOutputDevice(to deviceID: AudioDeviceID?, request: UInt64, generation: UInt64) {
        defer { endDeviceRequest(request) }
        guard beginDeviceRequest(request, generation: generation) else {
            Self.logger.debug("Skipped output device request \(request, privacy: .public); a newer request or a teardown replaced it")
            return
        }
        guard let output else { return }

        if output.isRunning { output.stop() }

        if let targetID = deviceID ?? deviceDirectory.query.defaultOutputDeviceID() {
            let status = output.setDevice(targetID)
            if status != noErr {
                Self.logger.error("Failed to set output device: \(status, privacy: .public)")
                if deviceID != nil, let defaultID = deviceDirectory.query.defaultOutputDeviceID() {
                    let fallbackStatus = output.setDevice(defaultID)
                    if fallbackStatus == noErr {
                        Self.logger.notice("Fell back to system default output device")
                    } else {
                        Self.logger.error("Failed to set system default output device: \(fallbackStatus, privacy: .public)")
                    }
                }
            }
        } else {
            Self.logger.error("Failed to resolve system default output device")
        }

        // A newer request starts the output itself, and a teardown stops it.
        guard isDeviceRequestCurrent(request, generation: generation) else {
            Self.logger.debug("Output device request \(request, privacy: .public) was replaced while switching; leaving the start to the newer request")
            return
        }
        restart(output, generation: generation, reason: "Engine restarted on the selected output device")
    }

    /// Records `request` as handled when it is the newest; false when a newer
    /// request replaced it or a teardown dropped it.
    private func beginDeviceRequest(_ request: UInt64, generation: UInt64) -> Bool {
        lifecycleLock.withLock {
            guard request == latestDeviceRequest else { return false }
            handledDeviceRequest = request
            return generation == outputGeneration
        }
    }

    private func isDeviceRequestCurrent(_ request: UInt64, generation: UInt64) -> Bool {
        lifecycleLock.withLock {
            request == latestDeviceRequest && generation == outputGeneration
        }
    }

    /// Lets the render callback play again, unless a newer request is pending.
    private func endDeviceRequest(_ request: UInt64) {
        os_unfair_lock_lock(stateLock)
        if _pendingDeviceRequest == request {
            _pendingDeviceRequest = 0
        }
        os_unfair_lock_unlock(stateLock)
    }

    // MARK: - Configuration Changes

    /// Any thread. A burst of changes shares one check on the lifecycle queue.
    private func outputConfigurationChanged(generation: UInt64) {
        let shouldQueue = lifecycleLock.withLock { () -> Bool in
            guard generation == outputGeneration, queuedConfigurationCheck != generation else { return false }
            queuedConfigurationCheck = generation
            return true
        }
        guard shouldQueue else { return }
        lifecycleQueue.async { [weak self] in
            self?.restartAfterConfigurationChange(generation: generation)
        }
    }

    /// Lifecycle queue only. AVAudioEngine stops itself when the hardware
    /// format changes; an output that still runs was already restarted (for
    /// example by a device switch) and is left alone.
    private func restartAfterConfigurationChange(generation: UInt64) {
        let isCurrent = lifecycleLock.withLock { () -> Bool in
            if queuedConfigurationCheck == generation {
                queuedConfigurationCheck = nil
            }
            // A queued device switch restarts the output anyway.
            return generation == outputGeneration && handledDeviceRequest == latestDeviceRequest
        }
        guard isCurrent, let output, !output.isRunning else { return }
        restart(output, generation: generation, reason: "Engine restarted after configuration change")
    }

    // MARK: - Lifecycle Helpers (lifecycle queue)

    /// Starts `output`. A device that is still settling (a Bluetooth headset
    /// switching profile) can refuse a start, so a failure is retried up to
    /// `restartRetryLimit` times, `restartRetryDelay` apart.
    private func restart(_ output: PCMAudioOutput, generation: UInt64, reason: String, attempt: Int = 0) {
        let began = DispatchTime.now().uptimeNanoseconds
        do {
            try output.start()
        } catch {
            guard attempt < Self.restartRetryLimit else {
                Self.logger.error("Engine restart failed: \(String(describing: error), privacy: .public). Giving up after \(attempt, privacy: .public) retries")
                return
            }
            Self.logger.error("Engine restart failed: \(String(describing: error), privacy: .public). Retrying in \(self.restartRetryDelay * 1000, format: .fixed(precision: 0), privacy: .public) ms")
            scheduleRestartRetry(output, generation: generation, reason: reason, attempt: attempt + 1)
            return
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- began) / 1_000_000
        let retries = attempt > 0 ? " after \(attempt) retries" : ""
        updateOutputLatency(output, reason: "\(reason) in \(String(format: "%.1f", elapsed)) ms\(retries)")
    }

    /// Runs the retry only while nothing replaced it: the output is still
    /// current and stopped, and no queued device switch will start it.
    private func scheduleRestartRetry(_ output: PCMAudioOutput, generation: UInt64, reason: String, attempt: Int) {
        lifecycleQueue.asyncAfter(deadline: .now() + restartRetryDelay) { [weak self, weak output] in
            guard let self, let output else { return }
            let isCurrent = self.lifecycleLock.withLock {
                generation == self.outputGeneration && self.handledDeviceRequest == self.latestDeviceRequest
            }
            guard isCurrent, self.output === output, !output.isRunning else {
                Self.logger.debug("Skipped engine restart retry \(attempt, privacy: .public); the output was replaced, restarted, or a device switch is queued")
                return
            }
            Self.logger.notice("Retrying engine restart (attempt \(attempt, privacy: .public) of \(Self.restartRetryLimit, privacy: .public))")
            self.restart(output, generation: generation, reason: reason, attempt: attempt)
        }
    }

    /// Measures the output latency, then publishes it in one step so the
    /// playback clock never sees a partial update. The query runs without
    /// stateLock, which the render thread takes.
    private func updateOutputLatency(_ output: PCMAudioOutput, reason: String) {
        let audioHW = output.deviceLatency()
        os_unfair_lock_lock(stateLock)
        outputLatency = audioHW
        os_unfair_lock_unlock(stateLock)
        Self.logger.notice("\(reason, privacy: .public). Audio HW latency: \(audioHW * 1000, format: .fixed(precision: 1), privacy: .public)ms (Signalsmith adds \(self.stretchLatencySeconds * 1000, format: .fixed(precision: 1), privacy: .public)ms when MT on), running: \(output.isRunning, privacy: .public)")
    }

    private func tearDownOutput() {
        guard let output else { return }
        self.output = nil
        output.tearDown()
    }

    /// Force Signalsmith to allocate its internal `std::vector` buffers once
    /// here (on engine setup) so the first real render callback doesn't pay
    /// the allocation cost — which was contributing to HALC IO overruns.
    private func warmUpStretch(_ ctx: SignalsmithStretchRef) {
        let n = 1024
        var dummyOut = [Float](repeating: 0, count: n)
        stretchInputBuffer.withUnsafeBufferPointer { inBuf in
            dummyOut.withUnsafeMutableBufferPointer { outBuf in
                SignalsmithStretchProcessMono(ctx,
                                              inBuf.baseAddress, Int32(n),
                                              outBuf.baseAddress, Int32(n))
            }
        }
        SignalsmithStretchReset(ctx)
    }


    // MARK: - Render (audio thread)

    private func render(isSilence: UnsafeMutablePointer<ObjCBool>, frameCount: AVAudioFrameCount, outputData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let frames = Int(frameCount)
        let abl = UnsafeMutableAudioBufferListPointer(outputData)
        guard let outBuf = abl.first, let outData = outBuf.mData else { return noErr }
        let out = outData.assumingMemoryBound(to: Float.self)

        // Read state under lock
        os_unfair_lock_lock(stateLock)
        // A device switch is pending: play nothing on the old device, and
        // leave the position and the play-start anchor to the first render
        // on the new one.
        if _pendingDeviceRequest != 0 {
            os_unfair_lock_unlock(stateLock)
            isSilence.pointee = true
            memset(outData, 0, frames * MemoryLayout<Float>.size)
            return noErr
        }
        // Re-anchor the freeze timer to the first render after play/seek/endScratch.
        // Setting this in play() alone would start the timer before the render
        // callback actually runs — the gap causes the freeze to expire early and
        // display briefly shows `pos/SR - latency` while `_position` hasn't
        // advanced yet, producing a visible micro-dip.
        if _needsPlayStartAnchor && _isPlaying {
            _playStartWallTime = CACurrentMediaTime()
            _needsPlayStartAnchor = false
        }
        let localSamples = samples   // O(1) ref bump
        // Audio past the out point is never heard, including the output
        // latency before the decode loop resets playback to the in point.
        let localCount = min(sampleCount, _playableEndSample)
        var pos = _position
        let positionGeneration = _positionGeneration
        let rate = _rate
        let vol = _volume * _gain
        let playing = _isPlaying
        let looping = _isLooping
        let scrubbing = _isScrubbing
        let scratchVelocity = _scratchVelocity
        let scratchPrevTime = _scratchPrevTime
        let masterTempo = _masterTempo
        let playbackRate = _playbackRate
        let pendingStretchReset = _pendingStretchReset
        var stretchInputRemainder = _stretchInputRemainder
        if pendingStretchReset { _pendingStretchReset = false }
        os_unfair_lock_unlock(stateLock)

        guard (playing || scrubbing), localCount > 0 else {
            isSilence.pointee = true
            memset(outData, 0, frames * MemoryLayout<Float>.size)
            return noErr
        }

        if scrubbing {
            // Scratch mode: velocity-based cubic Hermite (Catmull-Rom) interpolation.
            // Invalidate stretch prime so exit-of-scrub re-primes from new position.
            wasStretchPath = false
            stretchInputRemainder = 0
            let timeSinceUpdate = CACurrentMediaTime() - scratchPrevTime
            let vel = timeSinceUpdate > Self.scratchVelocityLifetime ? 0.0 : scratchVelocity

            if abs(vel) < 0.005 {
                isSilence.pointee = true
                memset(outData, 0, frames * MemoryLayout<Float>.size)
            } else {
                let lastIdx = localCount - 1
                for i in 0..<frames {
                    // A video-only tail has no samples to scratch. Preserve
                    // its position and output silence until audio is reached.
                    if !looping && pos >= Double(localCount) {
                        out[i] = 0
                        pos = max(0, pos + vel)
                        continue
                    }
                    let idx = Int(pos)
                    let frac = Float(pos - Double(idx))

                    // 4-point cubic Hermite interpolation
                    let i0 = max(0, min(lastIdx, idx - 1))
                    let i1 = max(0, min(lastIdx, idx))
                    let i2 = max(0, min(lastIdx, idx + 1))
                    let i3 = max(0, min(lastIdx, idx + 2))

                    let c1 = (localSamples[i2] - localSamples[i0]) * 0.5
                    let c2 = localSamples[i0] - localSamples[i1] * 2.5 + localSamples[i2] * 2.0 - localSamples[i3] * 0.5
                    let c3 = (localSamples[i3] - localSamples[i0]) * 0.5 + (localSamples[i1] - localSamples[i2]) * 1.5
                    out[i] = (((c3 * frac + c2) * frac + c1) * frac + localSamples[i1]) * vol

                    pos += vel
                    pos = looping ? max(0, min(pos, Double(lastIdx))) : max(0, pos)
                }
            }

        } else if masterTempo && playbackRate > 0, let ctx = stretchCtx {
            // Master tempo path — always routed through Signalsmith when MT is on
            // (no path switching at rate=1.0 boundary). First entry primes via
            // `outputSeek` so initial output is aligned (no preRoll silence).
            let sc = Double(localCount)

            if pendingStretchReset {
                // `outputSeek` (triggered below via wasStretchPath=false) calls
                // reset() internally, so no explicit Reset here.
                wasStretchPath = false
            }

            if !wasStretchPath {
                stretchInputRemainder = 0
                // Same formula as Signalsmith's `outputSeekLength(rate)`, computed
                // in Swift from cached constants to avoid a bridge call per prime.
                let seekLen = stretchInputLatencySamples
                    + Int((playbackRate * Double(stretchOutputLatencySamples)).rounded())
                if seekLen > 0 && seekLen <= Self.stretchBufferMax {
                    stretchInputBuffer.withUnsafeMutableBufferPointer { buf in
                        let inputPtr = buf.baseAddress!
                        let startIdx = Int(pos) - seekLen
                        if startIdx >= 0 && startIdx + seekLen <= localCount {
                            localSamples.withUnsafeBufferPointer { src in
                                _ = memcpy(inputPtr, src.baseAddress! + startIdx,
                                           seekLen * MemoryLayout<Float>.size)
                            }
                        } else {
                            for i in 0..<seekLen {
                                let idx = startIdx + i
                                if idx >= 0, idx < localCount {
                                    inputPtr[i] = localSamples[idx]
                                } else if looping {
                                    let wrapped = ((idx % localCount) + localCount) % localCount
                                    inputPtr[i] = localSamples[wrapped]
                                } else {
                                    inputPtr[i] = 0
                                }
                            }
                        }
                    }
                    stretchInputBuffer.withUnsafeBufferPointer { buf in
                        SignalsmithStretchOutputSeekMono(ctx, buf.baseAddress, Int32(seekLen))
                    }
                }
            }

            let requestedInput = Double(frames) * playbackRate + stretchInputRemainder
            let wholeInput = Int(requestedInput.rounded(.down))
            let inputCount = min(wholeInput, Self.stretchBufferMax)
            stretchInputRemainder = requestedInput - Double(wholeInput)

            stretchInputBuffer.withUnsafeMutableBufferPointer { buf in
                let inputPtr = buf.baseAddress!
                let startIdx = Int(pos)
                if startIdx >= 0 && startIdx + inputCount <= localCount {
                    // Fast path: contiguous in-bounds slice — bulk copy.
                    localSamples.withUnsafeBufferPointer { src in
                        _ = memcpy(inputPtr, src.baseAddress! + startIdx,
                                   inputCount * MemoryLayout<Float>.size)
                    }
                } else {
                    // Slow path: handles loop wrap-around and boundary silence.
                    for i in 0..<inputCount {
                        let idx = startIdx + i
                        if idx >= 0, idx < localCount {
                            inputPtr[i] = localSamples[idx]
                        } else if looping {
                            let wrapped = ((idx % localCount) + localCount) % localCount
                            inputPtr[i] = localSamples[wrapped]
                        } else {
                            inputPtr[i] = 0
                        }
                    }
                }
            }

            stretchInputBuffer.withUnsafeBufferPointer { buf in
                SignalsmithStretchProcessMono(ctx,
                                              buf.baseAddress,
                                              Int32(inputCount),
                                              out,
                                              Int32(frames))
            }

            if vol != 1.0 {
                var v = vol
                vDSP_vsmul(out, 1, &v, out, 1, vDSP_Length(frames))
            }

            pos += Double(inputCount)
            if looping, sc > 0 {
                if pos >= sc { stretchInputRemainder = 0 }
                pos = pos.truncatingRemainder(dividingBy: sc)
                if pos < 0 { pos += sc }
            }
            wasStretchPath = true

        } else {
            // Normal playback (fast path / varispeed, no master-tempo stretch).
            wasStretchPath = false
            stretchInputRemainder = 0
            let sc = Double(localCount)
            let lastIdx = localCount - 1
            if abs(rate - 1.0) < 0.001 && rate > 0 {
                // Exact 1.0x forward — vectorized bulk copy + volume
                let startIdx = Int(pos)
                let endIdx = startIdx + frames
                if startIdx >= 0 && endIdx <= localCount {
                    localSamples.withUnsafeBufferPointer { ptr in
                        var v = vol
                        vDSP_vsmul(ptr.baseAddress! + startIdx, 1, &v, out, 1, vDSP_Length(frames))
                    }
                    pos += Double(frames)
                } else {
                    for i in 0..<frames {
                        let idx = Int(pos)
                        if idx >= 0, idx < localCount {
                            out[i] = localSamples[idx] * vol
                        } else if looping {
                            let wrapped = ((idx % localCount) + localCount) % localCount
                            out[i] = localSamples[wrapped] * vol
                        } else {
                            out[i] = 0
                        }
                        pos += rate
                    }
                }
            } else {
                // Variable rate — vectorized linear interpolation via vDSP
                let endPos = pos + Double(frames) * rate
                let minPos = min(pos, endPos)
                let maxPos = max(pos, endPos)
                if minPos >= 0 && maxPos < Double(localCount - 1) {
                    withUnsafeTemporaryAllocation(of: Float.self, capacity: frames) { posBuffer in
                        let positions = posBuffer.baseAddress!
                        var startPos = Float(pos)
                        var rateF = Float(rate)
                        vDSP_vramp(&startPos, &rateF, positions, 1, vDSP_Length(frames))
                        localSamples.withUnsafeBufferPointer { ptr in
                            vDSP_vlint(ptr.baseAddress!, positions, 1, out, 1, vDSP_Length(frames), vDSP_Length(localCount))
                        }
                        var v = vol
                        vDSP_vsmul(out, 1, &v, out, 1, vDSP_Length(frames))
                    }
                    pos = endPos
                } else {
                    // Edge case: near boundaries, reverse, or looping wrap
                    for i in 0..<frames {
                        let idx = Int(pos)
                        if idx >= 0, idx < localCount {
                            let frac = Float(pos - Double(idx))
                            let i0 = max(0, min(lastIdx, idx - 1))
                            let i1 = max(0, min(lastIdx, idx))
                            let i2 = max(0, min(lastIdx, idx + 1))
                            let i3 = max(0, min(lastIdx, idx + 2))
                            let c1 = (localSamples[i2] - localSamples[i0]) * 0.5
                            let c2 = localSamples[i0] - localSamples[i1] * 2.5 + localSamples[i2] * 2.0 - localSamples[i3] * 0.5
                            let c3 = (localSamples[i3] - localSamples[i0]) * 0.5 + (localSamples[i1] - localSamples[i2]) * 1.5
                            out[i] = (((c3 * frac + c2) * frac + c1) * frac + localSamples[i1]) * vol
                        } else if looping {
                            let wrapped = ((idx % localCount) + localCount) % localCount
                            out[i] = localSamples[wrapped] * vol
                        } else {
                            out[i] = 0
                        }
                        pos += rate
                    }
                }
            }

            // Wrap position for looping
            if looping, sc > 0 {
                pos = pos.truncatingRemainder(dividingBy: sc)
                if pos < 0 { pos += sc }
            }
        }

        os_unfair_lock_lock(stateLock)
        // If scratch ended mid-render, endScratch already snapped _position to
        // _scratchPrevPos — don't clobber it with our locally-advanced value.
        if positionGeneration == _positionGeneration && !(scrubbing && !_isScrubbing) {
            _position = pos
            _stretchInputRemainder = stretchInputRemainder
        }
        os_unfair_lock_unlock(stateLock)

        return noErr
    }

    // MARK: - Playback Control

    func play() {
        os_unfair_lock_lock(stateLock)
        // Flag render to prime Signalsmith; all ctx access stays on the render
        // thread (cross-thread access caused EXC_BAD_ACCESS during scrub).
        _pendingStretchReset = true
        _stretchInputRemainder = 0
        _isPlaying = true
        _playStartWallTime = CACurrentMediaTime()
        _playStartPos = _position
        _latencyDisplay = true
        _needsPlayStartAnchor = true
        os_unfair_lock_unlock(stateLock)
    }

    func pause() {
        os_unfair_lock_lock(stateLock)
        _isPlaying = false
        _stretchInputRemainder = 0
        _positionGeneration &+= 1
        if _latencyDisplay && _playbackRate > 0 {
            // Collapse the latency-compensated display into raw pos: rewind
            // `_position` to the last-displayed source position, then clear
            // `_latencyDisplay`. Keeps the same visible position across pause
            // and eliminates the `rate × latency` forward jump that used to
            // happen at the next play press (when freeze showed raw pos while
            // paused formula was `pos − rate × latency`). Pause during priming
            // freezes at `_playStartPos`; steady state collapses `pos − rate
            // × latency`. HW buffer still plays its pre-pause tail, so rapid
            // pause→play within `latency` can briefly duplicate audio — a
            // rare trade-off accepted for smooth visuals.
            let extra = _masterTempo ? stretchLatencySeconds : 0
            let freezeDuration = outputLatency + extra
            let elapsed = CACurrentMediaTime() - _playStartWallTime
            let displayPos: Double
            // Matches `currentTime`: nothing has rendered since play.
            if _needsPlayStartAnchor || elapsed < freezeDuration {
                displayPos = _playStartPos
            } else {
                displayPos = _position - _playbackRate * freezeDuration * sampleRate
            }
            _position = max(0, displayPos)
            _latencyDisplay = false
        }
        os_unfair_lock_unlock(stateLock)
    }

    func stop() {
        os_unfair_lock_lock(stateLock)
        _isPlaying = false
        _position = 0
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        _pendingStretchReset = true
        _latencyDisplay = false
        os_unfair_lock_unlock(stateLock)
    }

    func seek(to seconds: Double) {
        os_unfair_lock_lock(stateLock)
        if !_isScrubbing {
            // Video can outlast its audio. The render path already outputs
            // silence beyond the samples while advancing this master clock.
            let position = max(0, seconds * sampleRate)
            _position = _isLooping ? min(position, Double(sampleCount)) : position
            _positionGeneration &+= 1
            _stretchInputRemainder = 0
        }
        _pendingStretchReset = true
        if _isPlaying {
            // Re-arm priming freeze so display snaps to the new target
            // instead of showing `target - latency` while the HW buffer
            // still plays out pre-seek audio.
            _playStartWallTime = CACurrentMediaTime()
            _playStartPos = _position
            _latencyDisplay = true
            _needsPlayStartAnchor = true
        } else {
            // Paused seek: show raw target, not `target - latency`.
            _latencyDisplay = false
        }
        os_unfair_lock_unlock(stateLock)
    }

    // MARK: - Properties

    /// Playback position aligned with audible output — single time axis for
    /// waveform, cue markers, video sync, and seek targets.
    /// - Scratching: returns raw drag position so display tracks the finger.
    /// - Reverse playback: returns raw engine pos (skips forward's latency
    ///   formula — `pos − latency` is wrong in reverse and switching signs
    ///   at forward↔reverse transitions produced a 2×latency snap). Pairs
    ///   with `setRate()` clearing `_latencyDisplay` on reverse→forward exit.
    /// - Forward, priming (first `freezeDuration` after play/seek/endScratch):
    ///   freezes at `_playStartPos` so display doesn't dip during HW buffer
    ///   priming while audio is still inaudible.
    /// - Forward, post-priming: `pos − playbackRate × freezeDuration`, which
    ///   equals the audible source position for any forward rate (1.0x gives
    ///   `pos − latency`; 1.2x gives `pos − 1.2 × latency`, etc.). Transition
    ///   from freeze is continuous at any rate because `pos` at priming end
    ///   equals `_playStartPos + rate × freezeDuration × SR`.
    /// - Paused: returns raw `pos`. `pause()` rewinds `_position` to the
    ///   last-displayed (audible) position and clears `_latencyDisplay` so
    ///   paused display and next-play freeze share the same raw axis — zero
    ///   jump at play press.
    var currentTime: Double {
        os_unfair_lock_lock(stateLock)
        if _isScrubbing {
            let pos = _scratchPrevPos
            os_unfair_lock_unlock(stateLock)
            return max(0, pos / sampleRate)
        }
        let pos = _position
        let playing = _isPlaying
        let useLatency = _latencyDisplay
        let reverse = _playbackRate < 0
        let playbackRate = _playbackRate
        let extra = _masterTempo ? stretchLatencySeconds : 0
        let latency = outputLatency
        let playStartWall = _playStartWallTime
        let playStartPos = _playStartPos
        let awaitingFirstRender = _needsPlayStartAnchor
        os_unfair_lock_unlock(stateLock)
        // Reverse playback: use raw engine pos. Forward presentation formula
        // (`pos - latency`) doesn't apply (engine pos is behind audible during
        // reverse), and switching formulas at direction transitions caused
        // a 2×latency snap. Raw pos → display lags audible by `latency`, but
        // no jumps at enter/exit — and reverse exit pairs with the
        // `setRate()` `_latencyDisplay` clear for clean forward handoff.
        if !useLatency || reverse {
            return max(0, pos / sampleRate)
        }
        // Forward: rate-scaled latency. Engine pos advances at `rate × SR` so
        // `pos − rate × latency` is the audible source position for any
        // forward rate (1.0x ≡ `pos − latency`; 1.2x ≡ `pos − 1.2 × latency`,
        // etc.). Eliminates the steady-state drift that `pos − latency`
        // produced at non-unity rates.
        // Until the first render after play/seek/endScratch nothing is
        // audible and the position has not moved, however long the output
        // takes to (re)start, for example during a device switch.
        let freezeDuration = latency + extra
        if playing && (awaitingFirstRender || CACurrentMediaTime() - playStartWall < freezeDuration) {
            return max(0, playStartPos / sampleRate)
        }
        let displayLatency = playbackRate * freezeDuration
        return max(0, pos / sampleRate - displayLatency)
    }


    var isPlaying: Bool {
        os_unfair_lock_lock(stateLock)
        let p = _isPlaying
        os_unfair_lock_unlock(stateLock)
        return p
    }

    var isLooping: Bool {
        get {
            os_unfair_lock_lock(stateLock)
            let l = _isLooping
            os_unfair_lock_unlock(stateLock)
            return l
        }
        set {
            os_unfair_lock_lock(stateLock)
            _isLooping = newValue
            os_unfair_lock_unlock(stateLock)
        }
    }

    /// Limits audible samples to before `seconds`; nil plays to the end of the samples.
    func setPlayableEnd(seconds: Double?) {
        let endSample: Int
        if let seconds, seconds.isFinite {
            endSample = Int((max(0, seconds) * sampleRate).rounded())
        } else {
            endSample = .max
        }
        os_unfair_lock_lock(stateLock)
        _playableEndSample = endSample
        os_unfair_lock_unlock(stateLock)
    }

    func setRate(_ rate: Float) {
        os_unfair_lock_lock(stateLock)
        let wasReverse = _playbackRate < 0
        _playbackRate = Double(rate)
        if _masterTempo && rate > 0 {
            _rate = 1.0
        } else {
            _rate = Double(rate)
        }
        // Exiting reverse → clear latency-display so the forward formula
        // (`pos - latency`) isn't applied to the reverse-residue engine pos.
        // Without this the display would snap backward by `latency` at the
        // moment rate returns to >= 0. Next play()/seek() re-arms as needed.
        if wasReverse && rate >= 0 {
            _latencyDisplay = false
        }
        os_unfair_lock_unlock(stateLock)
        // No Signalsmith reset — it handles rate changes dynamically across calls.
    }

    func setMasterTempo(_ enabled: Bool) {
        os_unfair_lock_lock(stateLock)
        _masterTempo = enabled
        let rate = Float(_playbackRate)
        if enabled && rate > 0 {
            _rate = 1.0
        } else {
            _rate = _playbackRate
        }
        os_unfair_lock_unlock(stateLock)
        // No Signalsmith reset — stale state recovers naturally as samples flow through.
    }

    func setVolume(_ volume: Float) {
        os_unfair_lock_lock(stateLock)
        _volume = max(0, min(1, volume))
        os_unfair_lock_unlock(stateLock)
    }

    func setNormalize(_ enabled: Bool) {
        os_unfair_lock_lock(stateLock)
        _gain = enabled && originalPeak > 0 ? 1.0 / originalPeak : 1.0
        os_unfair_lock_unlock(stateLock)
    }

    // MARK: - Scratch

    func startScratch(initialDisplacementSeconds: Double = 0) {
        os_unfair_lock_lock(stateLock)
        _isScrubbing = true
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        let initialVelocity = initialDisplacementSeconds / Self.scratchVelocityLifetime
        _scratchVelocity = max(-4, min(4, initialVelocity))
        _scratchPrevPos = _position
        _scratchPrevTime = CACurrentMediaTime()
        // Covers the rare case a scrub is short enough to be missed between
        // render callbacks — still forces a re-prime on next stretch entry.
        _pendingStretchReset = true
        os_unfair_lock_unlock(stateLock)
    }

    func updateScratch(seconds: Double) {
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(stateLock)
        let position = max(0, seconds * sampleRate)
        let newPos = _isLooping ? min(position, Double(sampleCount)) : position
        let dt = now - _scratchPrevTime
        if dt > 0.001 {
            let sampleDelta = newPos - _scratchPrevPos
            let rawVelocity = sampleDelta / (dt * sampleRate)
            // Smooth velocity at gesture level to reduce input jitter
            _scratchVelocity = _scratchVelocity * 0.3 + rawVelocity * 0.7
        }
        // Don't jump _position — let render callback advance smoothly via velocity
        _scratchPrevPos = newPos
        _scratchPrevTime = now
        os_unfair_lock_unlock(stateLock)
    }

    func endScratch() {
        os_unfair_lock_lock(stateLock)
        _position = _scratchPrevPos  // snap to last gesture position (eliminate drift)
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        _isScrubbing = false
        _scratchVelocity = 0
        _pendingStretchReset = true  // position jumped — re-prime stretch
        if _isPlaying {
            // Scratch released mid-playback — arm priming freeze so display
            // doesn't dip backward by latency while the HW buffer still plays
            // out scratch audio.
            _playStartWallTime = CACurrentMediaTime()
            _playStartPos = _position
            _latencyDisplay = true
            _needsPlayStartAnchor = true
        } else {
            _latencyDisplay = false
        }
        os_unfair_lock_unlock(stateLock)
    }

    // MARK: - Cleanup

    /// Silences playback and returns at once. The output stops and is
    /// released on the lifecycle queue after any Core Audio call already
    /// running there; switches and restarts still queued are dropped.
    /// Signalsmith stays until deinit, as the render callback can run until
    /// the output stops.
    func cleanup() {
        pause()

        os_unfair_lock_lock(stateLock)
        let oldSamples = samples
        samples = []
        sampleCount = 0
        _position = 0
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        os_unfair_lock_unlock(stateLock)

        lifecycleLock.withLock { outputGeneration &+= 1 }
        // The output renders until it is torn down, and a render running
        // now can still hold the samples. Releasing them after the teardown
        // frees them here rather than on the audio thread.
        lifecycleQueue.async { [weak self] in
            self?.tearDownOutput()
            _ = oldSamples
        }
    }

#if VJDECK_TESTING
    /// Runs the production render callback without starting an audio device.
    /// Shared by focused PCM tests and future player integration tests.
    func prepareOffline(samples: [Float], looping: Bool = false) {
        replaceSamples(samples, originalPeak: 1, normalizeAudio: false)
        isLooping = looping
        if stretchCtx == nil {
            stretchCtx = SignalsmithStretchCreate(1, sampleRate, true)
        }
        if let ctx = stretchCtx {
            stretchInputLatencySamples = Int(SignalsmithStretchInputLatency(ctx))
            stretchOutputLatencySamples = Int(SignalsmithStretchOutputLatency(ctx))
            stretchLatencySeconds = Double(stretchOutputLatencySamples) / sampleRate
            warmUpStretch(ctx)
        }
    }

    /// Waits until the work queued so far on the lifecycle queue finished;
    /// false on timeout.
    func waitForLifecycleQueueForTesting(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        lifecycleQueue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// The output latency the playback clock uses, in seconds.
    var outputLatencyForTesting: Double {
        os_unfair_lock_lock(stateLock)
        let latency = outputLatency
        os_unfair_lock_unlock(stateLock)
        return latency
    }

    var offlinePositionSamples: Double {
        os_unfair_lock_lock(stateLock)
        let position = _position
        os_unfair_lock_unlock(stateLock)
        return position
    }

    func renderOffline(frameCount: Int) -> [Float] {
        var output = [Float](repeating: 0, count: frameCount)
        output.withUnsafeMutableBytes { bytes in
            var buffer = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress
            ))
            var isSilence = ObjCBool(false)
            _ = render(isSilence: &isSilence, frameCount: AVAudioFrameCount(frameCount), outputData: &buffer)
        }
        return output
    }
#endif
}
