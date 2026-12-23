import Foundation

/// The sound of a player's file: extracts it, feeds its engine while it is
/// decoded, and holds the engine until playback has moved to its clock
/// (`FFmpegInProcessPlayer.joinSound`) and after.
final class PlayerSound: @unchecked Sendable {
    /// A file's sound while it is decoded, front to back. Its engine gets each part at once.
    final class Feed: @unchecked Sendable {
        /// Decoding runs far ahead of playback, so this much is enough to start with.
        private static let framesToStart = 2 * 44_100

        private let lock = NSLock()
        private var _samples = DeckPCM(mono: [])
        private var peak: Float = 0
        private var hasEnded = false
        private var engine: PCMAudioEngine?
        private let (start, startContinuation) = AsyncStream<Void>.makeStream()

        /// What is there so far.
        var samples: DeckPCM { lock.withLock { _samples } }
        var isDecoding: Bool { lock.withLock { !hasEnded } }
        var duration: Double { Double(samples.count) / 44_100 }
        /// More than an empty audio track.
        var isAudible: Bool { lock.withLock { peak > 1e-6 } }
        /// The peak Normalize goes by.
        var levelPeak: Float { lock.withLock { peak > 1e-6 ? peak : 1 } }

        func add(_ samples: DeckPCM, peak: Float) {
            lock.withLock {
                _samples = samples
                self.peak = peak
                engine?.extendSamples(samples)
            }
            if samples.count >= Self.framesToStart { startContinuation.finish() }
        }

        /// All of it was added, or no more can be.
        func end() {
            lock.withLock { (hasEnded, engine) = (true, nil) }
            startContinuation.finish()
        }

        func waitUntilItCanStart() async {
            for await _ in start {}
        }

        /// `engine` has some of the samples; it gets the rest as they come.
        func attach(_ engine: PCMAudioEngine) {
            lock.withLock {
                engine.extendSamples(_samples)
                if !hasEnded { self.engine = engine }
            }
        }
    }

    /// Protects everything below. Written by load and cleanup off the main
    /// thread, and read each frame by the views' display links and by the
    /// playback threads. No other lock is taken under it: the engines are
    /// always called outside it.
    private let lock = NSLock()
    private var _engine: PCMAudioEngine?
    private var _waitingEngine: PCMAudioEngine?
    /// The extracted sound's key in `AudioUtils`' cache. The extraction sets
    /// it while the video already plays.
    private var audioURL: URL?
    /// What the deck set for its sound, for one that joins later.
    private var settings: (volume: Float, normalize: Bool, masterTempo: Bool)
    private var _isClosed = false

    private let outputDevice: AudioDeviceSelection
    private let normalizeAtStart: Bool
    #if VJDECK_TESTING
    var makeOfflineEngineForTesting: ((DeckPCM) -> PCMAudioEngine)?
    var audioURLForTesting: URL? { lock.withLock { audioURL } }
    #endif

    init(outputDevice: AudioDeviceSelection, normalize: Bool, masterTempo: Bool) {
        self.outputDevice = outputDevice
        normalizeAtStart = normalize
        settings = (1, normalize, masterTempo)
    }

    /// The engine playback runs on.
    var engine: PCMAudioEngine? { lock.withLock { _engine } }
    /// The sound is ready but playback still runs on the video's own clock.
    var waitingEngine: PCMAudioEngine? { lock.withLock { _waitingEngine } }

    /// While true, `hold` takes no engine. Set before the `release` of
    /// a teardown, so that none is left behind it.
    var isClosed: Bool {
        get { lock.withLock { _isClosed } }
        set { lock.withLock { _isClosed = newValue } }
    }

    // MARK: - Loading

    /// Decodes the whole sound. Nil if there is none, or not all of it can be decoded.
    func extract(from url: URL, estimatedDuration: Double?, into feed: Feed) async -> URL? {
        defer { feed.end() }
        // Kept at once, so that `release` drops the samples from the cache
        // even if this load is cancelled now.
        let audioURL = try? await FFmpegDecoder.extractAudio(from: url, estimatedDuration: estimatedDuration, decoded: feed.add)
        lock.withLock { self.audioURL = audioURL }
        return audioURL
    }

    /// `savedPeak`: for a sound still being decoded. Without one it is taken to be at full scale, which
    /// most are, so that Normalize does not make it louder than it will be.
    func give(_ feed: Feed, to engine: PCMAudioEngine?, savedPeak: Float?) -> PCMAudioEngine? {
        #if VJDECK_TESTING
        if let makeOfflineEngineForTesting {
            let engine = makeOfflineEngineForTesting(feed.samples)
            feed.attach(engine)
            return engine
        }
        #endif
        guard let engine else { return nil }
        engine.setSamples(feed.samples, originalPeak: feed.isDecoding ? savedPeak ?? 1 : feed.levelPeak,
                          normalizeAudio: normalizeAtStart)
        feed.attach(engine)
        return engine
    }

    func startEngine() async -> PCMAudioEngine? {
        #if VJDECK_TESTING
        if makeOfflineEngineForTesting != nil { return nil }
        #endif
        let engine = PCMAudioEngine()
        engine.start(on: outputDevice)
        return engine
    }

    /// Keeps `engine` until it joins.
    func hold(_ engine: PCMAudioEngine) {
        lock.withLock { if !_isClosed { _waitingEngine = engine } }
    }

    /// Playback runs on `engine` from now on, unless it was released meanwhile.
    func join(_ engine: PCMAudioEngine) {
        lock.withLock {
            guard _waitingEngine === engine else { return }
            (_engine, _waitingEngine) = (engine, nil)
        }
    }

    /// Drops the engines and the extracted sound.
    func release() {
        let (engines, url) = lock.withLock { () -> ([PCMAudioEngine], URL?) in
            defer { (_engine, _waitingEngine, audioURL) = (nil, nil, nil) }
            return ([_engine, _waitingEngine].compactMap { $0 }, audioURL)
        }
        engines.forEach { $0.cleanup() }
        if let url {
            AudioUtils.clearPCMCache(for: url)
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Settings

    func setVolume(_ volume: Float) {
        lock.withLock { settings.volume = volume }
        engine?.setVolume(volume)
    }

    func setNormalize(_ enabled: Bool) {
        lock.withLock { settings.normalize = enabled }
        engine?.setNormalize(enabled)
    }

    func setMasterTempo(_ enabled: Bool) {
        lock.withLock { settings.masterTempo = enabled }
        engine?.setMasterTempo(enabled)
    }

    /// Gives an engine about to join what was set while it waited.
    func applySettings(to engine: PCMAudioEngine) {
        let settings = lock.withLock { self.settings }
        engine.setVolume(settings.volume)
        engine.setNormalize(settings.normalize)
        engine.setMasterTempo(settings.masterTempo)
    }

    func setOutputDevice(_ deviceID: AudioDeviceID?, onlyIfNeeded: Bool) {
        (engine ?? waitingEngine)?.setOutputDevice(deviceID, onlyIfNeeded: onlyIfNeeded)
    }
}
