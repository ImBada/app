import AVFoundation
import CoreAudio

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
