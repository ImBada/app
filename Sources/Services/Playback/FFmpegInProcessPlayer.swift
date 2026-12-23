import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics
import AVFoundation
import AppKit

/// In-process video player using libavcodec directly.
/// Replaces FFmpegPipePlayer — no subprocess, instant seek, frame-accurate PTS.
final class FFmpegInProcessPlayer: @unchecked Sendable {
    private static let noPTS = Int64(bitPattern: UInt64(0x8000000000000000))
    private static let timestampTolerance = 1.0 / Double(AV_TIME_BASE)

    weak var delegate: VideoPlayerServiceDelegate?
    let loadID: Int
    private let settingsSnapshot: AppSettingsSnapshot
    private let outputDevice: AudioDeviceSelection
    private var timelinePreviewCacheBudgetMB: Int

    private var displayLink: AppDisplayLinkDriver?
    private var displayLinkStartPending = false
    private var displayLinkGeneration: UInt64 = 0
    private var preferredDisplayID: CGDirectDisplayID?
    private let displayLinkLock = NSLock()
    // Written by load and cleanup off the main thread, and read each frame by
    // the views' display links and by the playback threads. A leaf lock that
    // covers only the reference: the engine is always called outside it.
    private let pcmAudioLock = NSLock()
    private var _pcmAudio: PCMAudioEngine?
    /// The deck's sound, once playback runs on its clock (`joinSound`).
    var pcmAudio: PCMAudioEngine? { pcmAudioLock.withLock { _pcmAudio } }
    /// The sound is ready but playback still runs on the video's own clock.
    /// Under `pcmAudioLock`.
    private var _waitingAudio: PCMAudioEngine?
    private var waitingAudio: PCMAudioEngine? { pcmAudioLock.withLock { _waitingAudio } }
    /// What the deck set for its sound, for one that joins later. Under `stateLock`.
    private var soundSettings: (volume: Float, normalize: Bool, masterTempo: Bool)
    /// A scratch holds the position. Main thread.
    private var isScratching = false
    /// The frame presented when the deck paused, and the position it paused
    /// at: `play()` holds it (`FrameQueue.hold`). Under `stateLock`.
    private var shownWhilePaused: (frame: DecodedFrame, position: Double, fromAnEarlierPass: Bool)?
    /// The last frame `queuedFrame` took from the cache (`cachedFrame`).
    private let cachedFrameLock = NSLock()
    private var cachedFrameShown: (pts: Double, buffer: CVPixelBuffer)?

    private(set) var state: PlaybackState = .idle {
        didSet { delegate?.playerDidChangeState(state, loadID: loadID) }
    }
    private(set) var duration: CMTime = .zero
    private(set) var currentTime: CMTime = .zero
    private(set) var videoItem: VideoItem?

    private var _isLooping: Bool = true
    var isLooping: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isLooping }
        set {
            stateLock.lock()
            let turnedOn = newValue && !_isLooping
            _isLooping = newValue
            stateLock.unlock()
            syncAudioLoop()
            if turnedOn {
                if Thread.isMainThread {
                    resumeDecodingIfEnded()
                } else {
                    DispatchQueue.main.async { [weak self] in self?.resumeDecodingIfEnded() }
                }
            }
        }
    }

    /// Without looping the decoder ends once playback reaches the end, and the
    /// display link queues a stop. When the main thread was busy until after
    /// that, a loop, out point move or seek handled before the stop keeps the
    /// deck playing with no decoder; nothing else would restart it, so the video
    /// would freeze. Resumes from the current position, or from the in point
    /// once playback is at the end. Main thread.
    private func resumeDecodingIfEnded() {
        guard state == .playing, !isReversing, !isTearingDown, !isDecodeThreadActive else { return }
        if let end = playbackBounds.end, currentPlaybackTime() >= end - Self.timestampTolerance {
            stop()
        } else {
            pause()
        }
        play()
    }

    // libav state
    private var formatCtx: UnsafeMutablePointer<AVFormatContext>?
    private var codecCtx: UnsafeMutablePointer<AVCodecContext>?
    private var swsCtx: UnsafeMutablePointer<SwsContext>?
    private var decoderNeedsDrain = false  // protected by libavLock
    private var videoStreamIdx: Int32 = -1
    private var videoTimeBase: AVRational = AVRational(num: 1, den: 1)
    private var timelineStartSeconds: Double = 0
    private(set) var fpsValue: Double = 30.0

    // Contexts cross queues by ownership transfer, never by concurrent decoding.
    private struct AuxiliaryDecodeContext: @unchecked Sendable {
        let formatCtx: UnsafeMutablePointer<AVFormatContext>
        let codecCtx: UnsafeMutablePointer<AVCodecContext>
        let streamIdx: Int32
        let timeBase: AVRational
    }

    /// The worker transfers ownership here after decoding the paused image.
    /// Play takes the context; cancellation closes it on the refinement queue.
    private struct PreparedScrubPlayback {
        let context: AuxiliaryDecodeContext
        let position: Double
        let preview: CVPixelBuffer
        let frames: [DecodedFrame]
    }

    private var frameWidth: Int32 = 0
    private var frameHeight: Int32 = 0
    private var sourceURL: URL?
    /// The disk it is on. Set before the threads that read it start.
    private var volume: VideoReadPriority.Volume?
    /// The extracted sound's key in `AudioUtils`' cache. Under `pcmAudioLock`:
    /// the extraction sets it while the video already plays.
    private var _audioURL: URL?
    #if VJDECK_TESTING
    var makeOfflineAudioEngineForTesting: ((DeckPCM) -> PCMAudioEngine)?
    /// Holds the load once the sound is ready, before it joins the video.
    var audioReadyGateForTesting: ((URL) async -> Void)?
    /// Holds the load before the deck hears of its sound.
    var soundExtractedGateForTesting: (() async -> Void)?
    private var completedLoopsForTesting = 0
    var completedLoopCountForTesting: Int { stateLock.withLock { completedLoopsForTesting } }
    /// How much of the sound is decoded, in seconds.
    var decodedSoundSecondsForTesting: Double { stateLock.withLock { feedForTesting }?.duration ?? 0 }
    private weak var feedForTesting: SoundFeed?
    var audioURLForTesting: URL? { pcmAudioLock.withLock { _audioURL } }
    var waitingAudioForTesting: PCMAudioEngine? { waitingAudio }
    private var workerThreadStartsForTesting = 0
    var workerThreadStartCountForTesting: Int { stateLock.withLock { workerThreadStartsForTesting } }
    var isDecodeThreadActiveForTesting: Bool { isDecodeThreadActive }
    #endif
    private let scrubRefinementQueue = DispatchQueue(label: "com.bada.VJDeck.scrub-refinement", qos: .userInitiated)

    // Pixel buffer pool
    private var pixelBufferPool: CVPixelBufferPool?

    // Keyframe index for seeking + reverse playback
    private var keyframePTS: [Double] = []  // sorted ascending
    private let keyframeIndexLock = NSLock()
    private var keyframeIndexTask: Task<Void, Never>?
    private var keyframeIndexGeneration = 0

    // Reverse playback
    private var reverseFrameQueue = FrameQueue(capacity: 60)
    private(set) var isReversing: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isReversing }
        set { stateLock.lock(); _isReversing = newValue; stateLock.unlock() }
    }
    private var reverseCurrentPTS: Double {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _reverseCurrentPTS }
        set { stateLock.lock(); _reverseCurrentPTS = newValue; stateLock.unlock() }
    }
    var currentRate: Float {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _currentRate }
        set { stateLock.lock(); _currentRate = newValue; stateLock.unlock() }
    }

    // Frame queue + decode thread (resized on video load based on memory budget)
    private let frameQueue = FrameQueue(capacity: 30)
    private let recentFrameCache = RecentFrameCache(capacity: 30)
    let bidirectionalCache = BidirectionalFrameCache()
    private let timelinePreviewCache = TimelinePreviewFrameCache()
    private var decodeThread: Thread?
    private var _decodeShouldStop = false
    private var decodeStoppedSemaphore: DispatchSemaphore?

    /// Protects codecCtx/formatCtx access between decode thread and main thread
    private let libavLock = NSRecursiveLock()

    /// Protects shared playback state accessed from display link, decode, and main threads
    private let stateLock = NSLock()
    // Serializes EOF resets with the clock/audio update that begins a playing seek.
    private let playbackSeekLock = NSLock()

    /// Serializes decode thread start/stop so each thread generation is joined once.
    private let decodeLifecycleLock = NSLock()
    private let timelinePreviewLifecycleLock = NSLock()
    /// Set by cleanup() before joining worker threads so a concurrent caller
    /// (UI scrub/pause/reverse on the main thread) cannot restart a worker
    /// whose libav contexts are about to be freed. Guarded by stateLock.
    private var _isTearingDown = false
    private var isTearingDown: Bool { stateLock.withLock { _isTearingDown } }
    private var timelinePreviewThread: Thread?
    private var timelinePreviewStoppedSemaphore: DispatchSemaphore?
    private var timelinePreviewInterval: Double = 0.2
    private var timelinePreviewWidth = 0
    private var timelinePreviewHeight = 0
    private static let threadStopTimeout: DispatchTimeInterval = .milliseconds(500)
    private static let cleanupThreadStopTimeout: DispatchTimeInterval = .seconds(2)
    private static let decodePrerollTolerance = 0.05

    // Playback clock (access via stateLock)
    private var _startTime: CFTimeInterval = 0
    private var _pausedTime: CFTimeInterval = 0
    private var _seekOffset: Double = 0
    /// When the clock last jumped, whether a loop's restart jumped it, and
    /// the clock of the loop pass such a restart ended (`restartClock`).
    private var _clockJumpedAt: CFTimeInterval = 0
    private var _clockJumpRestartedLoop = false
    private var _passBeforeJump: WallClock.Pass?
    private var _isSeekPreviewing = false
    private var _pendingDecodeSeekTarget: Double?
    private var _decodeSeekGeneration: UInt64 = 0
    private var _scrubRefinementGeneration: UInt64 = 0
    private var preparedScrubPlayback: PreparedScrubPlayback?  // protected by stateLock
    private var _timelinePreviewShouldStop = false
    private var _timelinePreviewGeneration = 0
    private var _isReversing = false
    private var _reverseCurrentPTS: Double = 0
    private var _currentRate: Float = 1.0
    private var _playbackRange: PlaybackRange?
    private var _playbackBounds = PlaybackBounds()
    private let playbackBoundsUpdateLock = NSLock()

    // Thread-safe accessors
    private var decodeShouldStop: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _decodeShouldStop }
        set { stateLock.lock(); _decodeShouldStop = newValue; stateLock.unlock() }
    }
    private var startTime: CFTimeInterval {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _startTime }
        set { stateLock.lock(); _startTime = newValue; stateLock.unlock() }
    }
    private var pausedTime: CFTimeInterval {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _pausedTime }
        set { stateLock.lock(); _pausedTime = newValue; stateLock.unlock() }
    }
    private var seekOffset: Double {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _seekOffset }
        set { stateLock.lock(); _seekOffset = newValue; stateLock.unlock() }
    }
    /// Starts the clock at `offset` now, and at `rate` if given, in one write.
    /// The display link and the outputs read the clock on their own threads:
    /// between separate writes they would take the new offset with the old
    /// start time, a time anywhere in the clip.
    ///
    /// A rate change carries the time on (`continuing`). Anything else (load,
    /// play, stop, a seek, a loop's restart) jumps it, and a view drawing for
    /// before the jump (a negative fine offset) is not given a time carried
    /// back from the new start (`WallClock`). `endsPassOf`: the jump is a
    /// loop's restart, and such a time is in the pass it ended, of that loop
    /// (its range then: an edit after the restart applies to the new pass).
    private func restartClock(at offset: Double, rate: Float? = nil, continuing: Bool = false,
                              endsPassOf loop: (start: Double, end: Double?)? = nil) {
        let now = CACurrentMediaTime()
        stateLock.lock()
        if !continuing {
            _passBeforeJump = loop.map {
                WallClock.Pass(offset: _seekOffset, start: _startTime, rate: Double(_currentRate),
                               jumpedAt: _clockJumpedAt, restartedLoop: _clockJumpRestartedLoop,
                               loopStart: $0.start, loopEnd: $0.end)
            }
            _clockJumpedAt = now
            _clockJumpRestartedLoop = loop != nil
        }
        _seekOffset = offset
        _pausedTime = 0
        _startTime = now
        if let rate { _currentRate = rate }
        stateLock.unlock()
    }
    /// Moves the clock without starting it over: a scrub or a scratch, which
    /// ends with a seek. Paused, it stands there; else it goes on from there.
    private func moveClock(to offset: Double) {
        stateLock.withLock {
            _seekOffset = offset
            _pausedTime = 0
            _startTime = CACurrentMediaTime()
        }
    }
    private var isSeekPreviewing: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isSeekPreviewing }
        set { stateLock.lock(); _isSeekPreviewing = newValue; stateLock.unlock() }
    }

    /// Thread-safe copy of seekOffset for decode thread to read
    private var _decodeSkipPTS: Double = 0
    private var decodeSkipPTS: Double {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _decodeSkipPTS }
        set { stateLock.lock(); _decodeSkipPTS = newValue; stateLock.unlock() }
    }


    /// `outputDevice` is where the deck plays to; nil follows Settings.
    init(loadID: Int, settingsSnapshot: AppSettingsSnapshot, outputDevice: AudioDeviceSelection? = nil) {
        self.loadID = loadID
        self.settingsSnapshot = settingsSnapshot
        self.outputDevice = outputDevice ?? settingsSnapshot.selectedOutputDevice
        soundSettings = (1, settingsSnapshot.normalizeAudio, settingsSnapshot.masterTempo)
        self.timelinePreviewCacheBudgetMB = Self.clampedTimelinePreviewCacheBudgetMB(settingsSnapshot.timelinePreviewCacheMB)
    }

    func setFrameCacheBudget(_ budgetMB: Int) {
        applyCacheBudget(budgetMB: budgetMB)
    }

    func setTimelinePreviewCacheBudget(_ budgetMB: Int) {
        let clampedBudgetMB = Self.clampedTimelinePreviewCacheBudgetMB(budgetMB)
        guard clampedBudgetMB != timelinePreviewCacheBudgetMB else { return }
        timelinePreviewCacheBudgetMB = clampedBudgetMB
        if let durationSec = boundedDurationSeconds {
            configureTimelinePreviewCache(durationSec: durationSec)
        }
        if let sourceURL {
            startTimelinePreviewThread(url: sourceURL)
        }
    }

    private func applyCacheBudget(budgetMB: Int) {
        let w = Int(frameWidth), h = Int(frameHeight)
        guard w > 0 && h > 0 else { return }

        let totalFrames = framesToFitBudget(budgetMB: budgetMB, width: w, height: h)
        let forwardFrames = max(4, min(12, totalFrames / 4))
        let backwardFrames = max(4, totalFrames / 2)
        frameQueue.resize(capacity: forwardFrames)
        recentFrameCache.resize(capacity: backwardFrames)

        let nv12BytesPerFrame = w * h * 3 / 2
        let biCacheBudget = max(budgetMB - 20, 10) * 1024 * 1024
        let biCacheFrames = biCacheBudget / max(1, nv12BytesPerFrame)
        bidirectionalCache.resize(byteBudget: biCacheBudget)
        print("[FFmpegLib] Cache: \(budgetMB)MB → \(forwardFrames) fwd(BGRA) + \(biCacheFrames) bidir frames (\(w)x\(h))")
    }

    private func configureTimelinePreviewCache(durationSec: Double) {
        let srcW = Int(frameWidth)
        let srcH = Int(frameHeight)
        guard srcW > 0, srcH > 0, durationSec.isFinite, durationSec > 0 else { return }

        let previewW = Self.evenDimension(srcW)
        let previewH = Self.evenDimension(srcH)
        timelinePreviewWidth = previewW
        timelinePreviewHeight = previewH

        let budgetMB = Self.clampedTimelinePreviewCacheBudgetMB(timelinePreviewCacheBudgetMB)
        let byteBudget = budgetMB * 1024 * 1024
        timelinePreviewCache.resize(byteBudget: byteBudget)

        let previewFrameBytes = Self.estimatedTimelinePreviewFrameBytes(width: previewW, height: previewH)
        let frameCapacity = max(1, byteBudget / previewFrameBytes)
        let capacityFPS = Double(frameCapacity) / durationSec
        let targetFPS = min(12.0, max(0.25, capacityFPS))
        timelinePreviewInterval = 1.0 / targetFPS

        #if DEBUG
        print("[FFmpegLib] Timeline preview cache: \(budgetMB)MB -> ~\(frameCapacity) full-res frames @ \(String(format: "%.2f", targetFPS))fps (\(previewW)x\(previewH))")
        #endif
    }

    private static func evenDimension(_ value: Int) -> Int {
        return max(2, value - (value % 2))
    }

    private static func estimatedTimelinePreviewFrameBytes(width: Int, height: Int) -> Int {
        // Timeline preview mostly caches VideoToolbox biplanar frames. Use a
        // conservative 10-bit/stride estimate so FPS planning matches real memory
        // pressure better than the compact 8-bit NV12 fallback size.
        return max(1, width * height * 3)
    }

    private static func clampedTimelinePreviewCacheBudgetMB(_ budgetMB: Int) -> Int {
        return max(500, min(4000, budgetMB))
    }

    deinit {
        cleanup()
    }

    func cleanup() {
        stateLock.lock()
        _isTearingDown = true
        stateLock.unlock()
        cancelScrubRefinement()
        cancelKeyframeIndexing()
        stopDisplayLink()
        pcmAudio?.stop()
        let decodeStopped = stopDecodeThread(timeout: Self.cleanupThreadStopTimeout)
        let preDecodeStopped = stopPreDecodeThread(timeout: Self.cleanupThreadStopTimeout)
        let timelinePreviewStopped = stopTimelinePreviewThread(timeout: Self.cleanupThreadStopTimeout)
        frameQueue.flush()
        recentFrameCache.flush()
        bidirectionalCache.flush()
        // The next file's frames have the same times.
        cachedFrameLock.withLock { cachedFrameShown = nil }
        timelinePreviewCache.flush()
        if preDecodeStopped {
            closePreDecodeContext()
        } else {
            print("[FFmpegLib] Cleanup: pre-decode thread did not stop in time; leaving its context attached to avoid use-after-free")
        }
        if !timelinePreviewStopped {
            print("[FFmpegLib] Cleanup: timeline preview thread did not stop in time; ignoring stale preview generation")
        }
        if decodeStopped {
            finishDecodeCleanup()
        } else {
            print("[FFmpegLib] Cleanup: decode thread did not stop in time; leaving libav/audio resources attached to avoid use-after-free")
        }
    }

    private func finishDecodeCleanup() {
        closeLibav()
        pixelBufferPool = nil
        cleanupAudioResources()
    }

    private func cleanupAudioResources() {
        let (engines, url) = pcmAudioLock.withLock { () -> ([PCMAudioEngine], URL?) in
            defer { (_pcmAudio, _waitingAudio, _audioURL) = (nil, nil, nil) }
            return ([_pcmAudio, _waitingAudio].compactMap { $0 }, _audioURL)
        }
        engines.forEach { $0.cleanup() }
        if let url {
            AudioUtils.clearPCMCache(for: url)
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Load

    /// Opens the file. The video can be played as soon as its first frame is
    /// decoded: `videoReady` is called, then the delegate's
    /// `playerDidLoadVideo`. The sound joins it once some of it is decoded,
    /// playing or not (`joinSound`); decoding the rest takes longer the longer
    /// the file is. Returns once all of it is, or known to be missing.
    /// `saved`: reads what is kept for the file, while the file opens; it
    /// shows the start of the range kept there first.
    func loadVideo(url: URL, displayTitle: String? = nil, saved: @escaping @Sendable () -> SavedMedia? = { nil },
                   videoReady: () -> Void = {}) async throws {
        async let kept = saved()
        cleanup()
        stateLock.lock()
        _isTearingDown = false
        stateLock.unlock()
        state = .loading
        sourceURL = url
        volume = VideoReadPriority.volume(of: url)

        do {
            try openLibav(url: url)
        } catch {
            closeLibav()  // Clean up any partially-allocated C resources
            throw error
        }

        let (estimatedDuration, hasSoundTrack) = libavLock.withLock {
            (formatCtx.flatMap { Self.formatDurationSeconds($0.pointee.duration) },
             formatCtx.map { av_find_best_stream($0, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0) >= 0 } ?? false)
        }
        let feed = SoundFeed()
        #if VJDECK_TESTING
        stateLock.withLock { feedForTesting = feed }
        #endif
        if !hasSoundTrack { feed.end() }
        // A load that ends early cancels these and waits for them.
        async let soundURL = hasSoundTrack ? await extractSound(from: url, estimatedDuration: estimatedDuration, into: feed) : nil
        async let startedEngine = hasSoundTrack ? await startEngine() : nil

        // Only a file that does not say how long it is waits for its sound here.
        var durationSec = videoDurationSeconds()
        if durationSec == nil {
            let soundDuration = await soundURL == nil ? nil : feed.duration
            durationSec = Self.validDurationSeconds(soundDuration) ?? otherStreamDurationSeconds()
            try Task.checkCancellation()
        }
        self.duration = CMTimeMakeWithSeconds(durationSec ?? 0, preferredTimescale: 600)
        updatePlaybackBounds()
        // What lies before the in point was cut off: it must not flash up.
        let saved = await kept
        let firstFrame = decodeFirstFrame(at: (saved?.playbackRange?.start ?? 0) * (durationSec ?? 0))
        try Task.checkCancellation()

        let naturalSize = CGSize(width: Int(frameWidth), height: Int(frameHeight))
        let item = VideoItem(
            url: url,
            title: displayTitle,
            duration: duration,
            naturalSize: naturalSize,
            hasSound: hasSoundTrack
        )
        self.videoItem = item

        // Resize caches based on memory budget and actual frame size
        applyCacheBudget(budgetMB: settingsSnapshot.frameCacheMB)
        configureTimelinePreviewCache(durationSec: durationSec ?? 0)

        restartClock(at: 0)
        decodeSkipPTS = 0
        currentTime = .zero

        state = .paused
        videoReady()
        delegate?.playerDidLoadVideo(item, firstFrame: firstFrame, saved: saved, loadID: loadID)
        startKeyframeIndexing(url: url)
        startTimelinePreviewThread(url: url)
        async let scrubbingReady: Void = preparePreDecoding(url: url)

        // A long file's sound starts with the part that is decoded.
        await feed.waitUntilItCanStart()
        var engine = await startedEngine
        let startsEarly = feed.isDecoding
        if startsEarly {
            try Task.checkCancellation()
            engine = give(feed, to: engine, savedPeak: saved?.soundPeak)
            if let engine { await startSound(engine) }
        }

        let audioURL = await soundURL
        await scrubbingReady
        #if VJDECK_TESTING
        await soundExtractedGateForTesting?()
        #endif
        try Task.checkCancellation()
        delegate?.playerDidPrepareSound(audioURL, hasSound: audioURL == nil ? startsEarly : feed.isAudible, loadID: loadID)
        guard let audioURL else {
            // What was decoded before it failed plays on.
            if !startsEarly { engine?.cleanup() }
            return
        }
        if startsEarly {
            engine?.setOriginalPeak(feed.levelPeak)
        } else {
            engine = give(feed, to: engine, savedPeak: nil)
            #if VJDECK_TESTING
            if let audioReadyGateForTesting {
                pcmAudioLock.withLock { _waitingAudio = engine }
                await audioReadyGateForTesting(audioURL)
                try Task.checkCancellation()
            }
            #endif
            if let engine { await startSound(engine) }
        }
        if feed.levelPeak != saved?.soundPeak { WaveformCache.saveSoundPeak(feed.levelPeak, for: url) }
    }

    // MARK: - Sound

    /// A sound decoded this far ahead of where it plays can wait for the video.
    private static let soundAheadSeconds = 5.0

    /// For each part, of 0.7 seconds in stereo. A video the disk is too slow for stays short of frames, and the
    /// sound has to get to its end all the same.
    #if VJDECK_TESTING
    var longestSoundWait = 0.25
    #else
    private let longestSoundWait = 0.25
    #endif

    /// A file's sound while it is decoded, front to back. Its engine gets each part at once.
    private final class SoundFeed: @unchecked Sendable {
        /// Decoding runs far ahead of playback, so this much is enough to start with.
        private static let framesToStart = 2 * 44_100

        private let lock = NSLock()
        private var _samples = DeckPCM(mono: [])
        private var peak: Float = 0
        private var hasEnded = false
        private var _isCancelled = false
        private var engine: PCMAudioEngine?
        private let (start, startContinuation) = AsyncStream<Void>.makeStream()

        /// What is there so far.
        var samples: DeckPCM { lock.withLock { _samples } }
        var isDecoding: Bool { lock.withLock { !hasEnded } }
        /// The load was dropped: nothing is to wait any more.
        var isCancelled: Bool { lock.withLock { _isCancelled } }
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

        func cancel() { lock.withLock { _isCancelled = true } }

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

    /// Decodes the whole sound. Nil if there is none, or not all of it can be decoded.
    private func extractSound(from url: URL, estimatedDuration: Double?, into feed: SoundFeed) async -> URL? {
        defer { feed.end() }
        // Kept at once, so that cleanup() drops the samples from the cache
        // even if this load is cancelled now.
        // A file that does not say how long it is opens only with all of its sound.
        let canWait = estimatedDuration != nil
        let audioURL = await withTaskCancellationHandler {
            try? await FFmpegDecoder.extractAudio(from: url, estimatedDuration: estimatedDuration) { samples, peak in
                feed.add(samples, peak: peak)
                if canWait { self.letVideoReadFirst(feed) }
            }
        } onCancel: {
            feed.cancel()
        }
        pcmAudioLock.withLock { _audioURL = audioURL }
        return audioURL
    }

    /// Holds the decoder up while a playing video is short of frames for the disk both are on, as long
    /// as this sound is well ahead of where it plays. ffmpeg stops reading once its output is not taken.
    private func letVideoReadFirst(_ feed: SoundFeed) {
        let end = CACurrentMediaTime() + longestSoundWait
        while VideoReadPriority.isVideoShort(on: volume), CACurrentMediaTime() < end, !feed.isCancelled, !isTearingDown,
              feed.duration - currentPlaybackTime() > Self.soundAheadSeconds {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// `savedPeak`: for a sound still being decoded. Without one it is taken to be at full scale, which
    /// most are, so that Normalize does not make it louder than it will be.
    private func give(_ feed: SoundFeed, to engine: PCMAudioEngine?, savedPeak: Float?) -> PCMAudioEngine? {
        #if VJDECK_TESTING
        if let makeOfflineAudioEngineForTesting {
            let engine = makeOfflineAudioEngineForTesting(feed.samples)
            feed.attach(engine)
            return engine
        }
        #endif
        guard let engine else { return nil }
        engine.setSamples(feed.samples, originalPeak: feed.isDecoding ? savedPeak ?? 1 : feed.levelPeak,
                          normalizeAudio: settingsSnapshot.normalizeAudio)
        feed.attach(engine)
        return engine
    }

    private func startSound(_ engine: PCMAudioEngine) async {
        // cleanup() marks the teardown first, and then drops what is here.
        pcmAudioLock.withLock { if !isTearingDown { _waitingAudio = engine } }
        await MainActor.run {
            guard !Task.isCancelled else { return }
            delegate?.playerWillStartSound(loadID: loadID)
            joinSound(engine)
        }
    }

    private func startEngine() async -> PCMAudioEngine? {
        #if VJDECK_TESTING
        if makeOfflineAudioEngineForTesting != nil { return nil }
        #endif
        let engine = PCMAudioEngine()
        engine.start(on: outputDevice)
        return engine
    }

    /// Moves playback from the video's own clock to the sound's, which then
    /// leads as it does for a file whose sound was there from the start. A
    /// playing video goes on unchanged and the sound comes in where it is.
    /// Waits while something else holds the position, and for an output that
    /// has not started: the video plays on without it. Main thread, where all
    /// that controls playback runs.
    private func joinSound(_ audio: PCMAudioEngine, isRetry: Bool = false) {
        guard !isTearingDown, waitingAudio === audio else { return }
        guard audio.canJoin, !isReversing, !isScratching, !isSeekPreviewing else {
            let retry: @Sendable () -> Void = { [weak self, weak audio] in
                guard let self, let audio else { return }
                self.joinSound(audio, isRetry: true)
            }
            if !audio.canJoin, !isRetry {
                // The deck's output was just asked for, usually the one it has.
                audio.afterOutputRequests { DispatchQueue.main.async(execute: retry) }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + (audio.canJoin ? 0.02 : 0.05), execute: retry)
            }
            return
        }
        // The decoder restarts a loop, and its clock, under this lock.
        playbackSeekLock.lock()
        defer { playbackSeekLock.unlock() }
        playbackBoundsUpdateLock.withLock {
            let (settings, rate) = stateLock.withLock { (soundSettings, _currentRate) }
            audio.setVolume(settings.volume)
            audio.setNormalize(settings.normalize)
            audio.setMasterTempo(settings.masterTempo)
            audio.setRate(rate)
            applyBounds(playbackBounds, to: audio)
            let clock = wallClock
            if clock.isPlaying {
                audio.join(at: clock.offset, time: clock.start, notBefore: clock.jumpedAt)
            } else {
                let position = clock.time(at: 0)
                audio.seek(to: position)
                // Resuming still holds the frame shown while paused.
                stateLock.withLock {
                    if shownWhilePaused?.position == position { shownWhilePaused?.position = audio.currentTime }
                }
            }
            pcmAudioLock.withLock {
                guard _waitingAudio === audio else { return }
                (_pcmAudio, _waitingAudio) = (audio, nil)
            }
        }
    }

    func setOutputDevice(_ deviceID: AudioDeviceID?, onlyIfNeeded: Bool) {
        (pcmAudio ?? waitingAudio)?.setOutputDevice(deviceID, onlyIfNeeded: onlyIfNeeded)
    }

    /// The file's first frame, or the one a paused seek to `seconds` shows,
    /// from the main decoder: opening the file again for it would take as long
    /// as opening it did. Nothing else uses the decoder yet, and whatever does
    /// later seeks first.
    private func decodeFirstFrame(at seconds: Double) -> CVPixelBuffer? {
        libavLock.lock()
        defer { libavLock.unlock() }
        guard let formatCtx, let codecCtx else { return nil }
        seekLibav(to: seconds)

        var pkt: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        var frm: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frm)
        }
        guard let packet = pkt, let frame = frm else { return nil }

        for _ in 0..<500 {
            guard !Task.isCancelled, av_read_frame(formatCtx, packet) >= 0 else { break }
            defer { av_packet_unref(packet) }
            guard packet.pointee.stream_index == videoStreamIdx else { continue }
            avcodec_send_packet(codecCtx, packet)
            while avcodec_receive_frame(codecCtx, frame) >= 0 {
                defer { av_frame_unref(frame) }
                if let pixelBuffer = firstFrameToPixelBuffer(frame) { return pixelBuffer }
            }
        }
        print("[FFmpegLib] decodeFirstFrame: failed to decode any frame")
        return nil
    }

    // MARK: - Playback Control

    func play() {
        guard !isTearingDown else { return }
        guard state == .paused || state == .stopped else { return }
        guard !isDecodeThreadActive else {
            print("[FFmpegLib] Play skipped: previous decode thread is still stopping")
            return
        }
        // Capture the paused clock before audio can advance. Reuse the decoder
        // that produced the scrub image instead of decoding its GOP a second time.
        let pausedPosition = currentPlaybackTime()
        let playbackPosition = playbackStartPosition(from: pausedPosition)
        let paused = stateLock.withLock { () -> (frame: DecodedFrame, position: Double, fromAnEarlierPass: Bool)? in
            defer { shownWhilePaused = nil }
            return state == .paused ? shownWhilePaused : nil
        }
        let prepared = takePreparedScrubPlayback(at: playbackPosition)
        cancelScrubRefinement()
        if playbackPosition != pausedPosition {
            pcmAudio?.seek(to: playbackPosition)
            currentTime = CMTimeMakeWithSeconds(playbackPosition, preferredTimescale: 600)
            delegate?.playerDidUpdateTime(currentTime, loadID: loadID)
            outputCachedFrame(near: playbackPosition, at: currentTime)
        }
        // The paused position is captured above; audio must not wait for video setup.
        pcmAudio?.play()
        stopPreDecodeThread()
        frameQueue.flush()
        if let prepared {
            adoptPreparedScrubPlayback(prepared)
            decodeSkipPTS = playbackPosition
        } else {
            seekLibav(to: playbackPosition)
            let primedUntil = isReversing ? nil : primeFrameQueueFromCache(startingAt: playbackPosition)
            setDecodeSkipPTS(target: playbackPosition, primedUntil: primedUntil)
        }
        // Views drawing for when their frames reach the screen showed the
        // frame due that much after the paused position, where the queue
        // starts again: they hold that frame until its time, rather than step
        // back to it. Not after anything moved the position, nor when that
        // frame is from the pass before it.
        if prepared == nil, !isReversing, let paused, paused.position == pausedPosition,
           playbackPosition == pausedPosition, paused.frame.pts > playbackPosition + FrameQueue.dueTolerance,
           paused.frame.pts - playbackPosition <= PresentationLatency.longestLead,
           !paused.fromAnEarlierPass {
            frameQueue.hold(paused.frame)
        }
        restartClock(at: playbackPosition)
        isSeekPreviewing = false
        state = .playing
        startDecodeThread()
        startDisplayLink()
    }

    func pause() {
        guard state == .playing else { return }
        pausedTime = (CACurrentMediaTime() - startTime) * Double(currentRate)
        state = .paused
        isSeekPreviewing = false
        pcmAudio?.pause()
        stopDisplayLink()
        // Stopping the decoder empties the queue.
        let shown = frameQueue.lastTaken
        let position = currentPlaybackTime()
        // A pause within the waveform's lead (or a vsync) before a loop's wrap
        // keeps its place in the next pass; the display link's frame is from
        // this one.
        let fromAnEarlierPass = pcmAudio?.pausedInALaterLoopPass ?? false
        stateLock.withLock { shownWhilePaused = shown.map { ($0, position, fromAnEarlierPass) } }
        if stopDecodeThread() {
            ensurePreDecodeRunning()
        }
    }

    func togglePlayPause() {
        if state == .playing { pause() } else { play() }
    }

    func stop() {
        cancelScrubRefinement()
        // Stopping returns to the in point so the next play starts the section.
        let start = playbackBounds.start
        restartClock(at: start)
        isSeekPreviewing = false
        state = .stopped
        pcmAudio?.stop()
        if start > 0 { pcmAudio?.seek(to: start) }
        stopDisplayLink()
        let decodeStopped = stopDecodeThread()
        frameQueue.flush()
        recentFrameCache.flush()
        if decodeStopped {
            ensurePreDecodeRunning()
        }
        currentTime = CMTimeMakeWithSeconds(start, preferredTimescale: 600)
        delegate?.playerDidUpdateTime(currentTime, loadID: loadID)
    }

    @discardableResult
    func seek(to time: CMTime) -> Bool {
        return seek(toSeconds: CMTimeGetSeconds(time))
    }

    @discardableResult
    func seek(toNormalized position: Double) -> Bool {
        guard let durationSec = boundedDurationSeconds else {
            return seek(toSeconds: 0)
        }
        return seek(toSeconds: position * durationSec)
    }

    // MARK: - Scratch Seek

    /// Fast scratch seek — shows cached frames only (no decode blocking).
    /// Call finalizeScratchPosition() when scratch ends to decode the exact frame.
    func scratchSeek(toSeconds seconds: Double) {
        guard !isTearingDown else { return }
        cancelScrubRefinement()
        ensurePreDecodeRunning()
        let target = clampedPlaybackSeconds(seconds)
        moveClock(to: target)
        currentTime = CMTimeMakeWithSeconds(target, preferredTimescale: 600)
        delegate?.playerDidUpdateTime(currentTime, loadID: loadID)
        outputCachedFrame(near: target, at: currentTime)
    }

    /// Called when scratch ends — full seek to sync all state (startTime, decodeSkipPTS, etc.)
    func finalizeScratchPosition() {
        guard !isTearingDown else { return }
        guard seek(toSeconds: seekOffset) else { return }
        guard !isDecodeThreadActive else { return }

        // If seek didn't produce a visible frame (VP9 edge case after reverse),
        // briefly play to capture one frame then stop.
        if !lastSeekProducedFrame {
            frameQueue.flush()
            seekLibav(to: seekOffset)
            decodeSkipPTS = seekOffset
            startDecodeThread()
            startDisplayLink()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.state != .playing else { return }
                _ = self.stopDecodeThread()
                self.stopDisplayLink()
            }
        }
    }

    @discardableResult
    private func seek(toSeconds seconds: Double) -> Bool {
        guard !isTearingDown else { return false }
        cancelScrubRefinement()
        let target = clampedPlaybackSeconds(seconds)
        let wasPlaying = state == .playing
        if wasPlaying && !isReversing {
            return seekWhilePlaying(to: target)
        }

        if wasPlaying {
            guard stopDecodeThread() else {
                isSeekPreviewing = false
                return false
            }
            stopDisplayLink()
        } else {
            isSeekPreviewing = false
            guard !isDecodeThreadActive else {
                print("[FFmpegLib] Seek skipped: previous decode thread is still stopping")
                return false
            }
        }

        restartClock(at: target)
        decodeSkipPTS = target

        currentTime = CMTimeMakeWithSeconds(seekOffset, preferredTimescale: 600)
        delegate?.playerDidUpdateTime(currentTime, loadID: loadID)
        pcmAudio?.seek(to: seekOffset)

        lastSeekProducedFrame = false
        if !wasPlaying {
            // DESIGN: Paused scrubbing intentionally favors immediate, approximate feedback.
            // Keep the requested playback time, but show the nearest pre-cached sample
            // (earlier or later within tolerance); on a miss, show the first decoded frame.
            // This is not a frame-accuracy bug. Do not add exact-frame/interval checks
            // or decode up to the target in this path. Only mini-bar release may request
            // separate background refinement of the image, without delaying this seek.
            lastSeekProducedFrame = outputCachedFrame(near: seekOffset, at: currentTime)
            if lastSeekProducedFrame {
                frameQueue.flush()
                seekLibav(to: seekOffset)
                return true
            }
        } else {
            bidirectionalCache.updatePosition(seekOffset)
        }

        frameQueue.flush()
        seekLibav(to: seekOffset)

        if wasPlaying {
            let primedUntil = primeFrameQueueFromCache(startingAt: seekOffset)
            setDecodeSkipPTS(target: seekOffset, primedUntil: primedUntil)
            isSeekPreviewing = false
            pcmAudio?.play()
            startDecodeThread()
            startDisplayLink()
        } else {
            // Paused/stopped: decode one frame to show preview at seek position
            decodeAndShowOneFrame()
        }
        return true
    }

    @discardableResult
    private func seekWhilePlaying(to target: Double) -> Bool {
        playbackSeekLock.lock()
        invalidateDecodeSeekForPreview()
        restartClock(at: target)
        decodeSkipPTS = target
        pcmAudio?.seek(to: target)
        playbackSeekLock.unlock()

        currentTime = CMTimeMakeWithSeconds(target, preferredTimescale: 600)
        delegate?.playerDidUpdateTime(currentTime, loadID: loadID)

        lastSeekProducedFrame = outputCachedFrame(near: target, at: currentTime)

        if isDecodeThreadActive {
            requestDecodeThreadSeek(to: target)
            pcmAudio?.play()
            startDisplayLink()
            return true
        }

        frameQueue.flush()
        seekLibav(to: target)
        let primedUntil = primeFrameQueueFromCache(startingAt: target)
        setDecodeSkipPTS(target: target, primedUntil: primedUntil)
        isSeekPreviewing = false
        pcmAudio?.play()
        startDecodeThread()
        startDisplayLink()
        return true
    }

    /// Fast paused-scrub fallback: show the first decodable frame after the keyframe seek.
    /// Intentionally approximate; do not decode forward to the exact requested time.
    private var lastSeekProducedFrame = false

    private func decodeAndShowOneFrame() {
        lastSeekProducedFrame = false
        libavLock.lock()
        defer { libavLock.unlock() }

        var pkt: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        var frm: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frm)
        }
        guard let packet = pkt, let frame = frm,
              formatCtx != nil, codecCtx != nil else { return }

        // Read packets until we decode a video frame
        // Some codecs (VP9) need multiple packets before producing a frame
        for _ in 0..<500 {
            let readRet = av_read_frame(formatCtx, packet)
            if readRet < 0 { break }

            if packet.pointee.stream_index != videoStreamIdx {
                av_packet_unref(packet)
                continue
            }

            avcodec_send_packet(codecCtx, packet)
            av_packet_unref(packet)

            // Drain all available frames from decoder
            while true {
                let recvRet = avcodec_receive_frame(codecCtx, frame)
                if recvRet < 0 { break }

                if let pb = frameToPixelBuffer(frame) {
                    let time = currentTime
                    #if DEBUG
                    delegate?.playerDidOutputPixelBuffer(pb, at: time, source: .seekDecode, loadID: loadID)
                    #else
                    delegate?.playerDidOutputPixelBuffer(pb, at: time, loadID: loadID)
                    #endif
                    lastSeekProducedFrame = true
                    av_frame_unref(frame)
                    // Re-seek so next play() starts from the right position
                    seekLibav(to: seekOffset)
                    return
                }
                av_frame_unref(frame)
            }
        }
    }

    func setRate(_ rate: Float) {
        guard !isTearingDown else { return }
        // A paused rate change moves nothing, so the image being decoded still fits.
        if state == .playing || isReversing || rate < 0 {
            cancelScrubRefinement()
        }
        let pos = currentPlaybackTime()

        if rate < 0 && !isReversing {
            // Entering reverse mode — mute audio (reverse audio not supported)
            ensurePreDecodeRunning()
            guard stopDecodeThread() else { return }
            frameQueue.flush()
            reverseFrameQueue.flush()
            restartClock(at: pos, rate: rate)
            isReversing = true
            reverseCurrentPTS = pos
            pcmAudio?.seek(to: pos)
            pcmAudio?.setRate(rate)
            pcmAudio?.play()

            startDecodeThread()
            startDisplayLink()
        } else if rate >= 0 && isReversing {
            // Exiting reverse mode — resync audio to current visual position
            guard stopDecodeThread() else { return }
            isReversing = false
            reverseFrameQueue.flush()
            let currentPos = reverseCurrentPTS
            restartClock(at: currentPos, rate: rate)

            frameQueue.flush()
            seekLibav(to: currentPos)
            pcmAudio?.seek(to: currentPos)
            pcmAudio?.setRate(rate)

            if rate > 0 {
                pcmAudio?.play()
                startDecodeThread()
            }
        } else {
            restartClock(at: pos, rate: rate, continuing: true)

            pcmAudio?.setRate(rate)
        }
    }

    func setVolume(_ volume: Float) {
        let volume = max(0, min(1, volume))
        stateLock.withLock { soundSettings.volume = volume }
        pcmAudio?.setVolume(volume)
    }

    func setNormalize(_ enabled: Bool) {
        stateLock.withLock { soundSettings.normalize = enabled }
        pcmAudio?.setNormalize(enabled)
    }

    func setMasterTempo(_ enabled: Bool) {
        stateLock.withLock { soundSettings.masterTempo = enabled }
        pcmAudio?.setMasterTempo(enabled)
    }

    /// Pre-seek demuxer for next play() — avoids delay after reverse scrub
    func prepareForPlayback() {
        guard !isTearingDown else { return }
        cancelScrubRefinement()
        guard !isDecodeThreadActive else {
            print("[FFmpegLib] Prepare skipped: previous decode thread is still stopping")
            return
        }
        let pos = clampedPlaybackSeconds(currentPlaybackTime())
        restartClock(at: pos)
        decodeSkipPTS = pos
        seekLibav(to: pos)
    }

    func beginPreviewSeek() {
        guard !isTearingDown else { return }
        cancelScrubRefinement()
        playbackSeekLock.lock()
        defer { playbackSeekLock.unlock() }
        guard state == .playing else { return }
        invalidateDecodeSeekForPreview()
        frameQueue.flush()
    }

    func updatePreviewSeek(toSeconds seconds: Double) {
        guard !isTearingDown else { return }
        cancelScrubRefinement()
        let target = clampedPlaybackSeconds(seconds)
        playbackSeekLock.lock()
        if state == .playing {
            invalidateDecodeSeekForPreview()
            frameQueue.flush()
        }
        moveClock(to: target)
        pcmAudio?.seek(to: target)
        playbackSeekLock.unlock()

        currentTime = CMTimeMakeWithSeconds(target, preferredTimescale: 600)
        delegate?.playerDidUpdateTime(currentTime, loadID: loadID)
        outputCachedFrame(near: target, at: currentTime)
    }

    @discardableResult
    func endPreviewSeek(toSeconds seconds: Double) -> Bool {
        return seek(toSeconds: seconds)
    }

    @discardableResult
    func commitPreviewSeek() -> Bool {
        guard isSeekPreviewing else { return true }
        return seek(toSeconds: seekOffset)
    }

    /// Refines the paused image and retains its decoder for a prompt play start.
    /// Dragging keeps immediate cached feedback; preparation never changes its position.
    @MainActor
    func refinePausedScrubFrame(toSeconds seconds: Double) {
        guard !isTearingDown else { return }
        guard state == .paused || state == .stopped, !isReversing, let url = sourceURL else { return }
        let target = clampedPlaybackSeconds(seconds)
        guard abs(currentPlaybackTime() - target) <= Self.timestampTolerance else { return }
        let generation = cancelScrubRefinement()
        let startSeconds = timelineStartSeconds
        scrubRefinementQueue.async { [weak self] in
            guard let self, self.isScrubRefinementCurrent(generation),
                  let prepared = self.decodeScrubRefinement(url: url, target: target,
                                                        startSeconds: startSeconds, generation: generation) else { return }
            let frame = prepared.preview
            guard self.storePreparedScrubPlayback(prepared, generation: generation) else {
                Self.closeAuxiliaryDecodeContext(prepared.context)
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isScrubRefinementCurrent(generation),
                      self.state == .paused || self.state == .stopped, !self.isReversing,
                      abs(self.currentPlaybackTime() - target) <= Self.timestampTolerance else { return }
                let time = CMTimeMakeWithSeconds(target, preferredTimescale: 600)
                #if DEBUG
                self.delegate?.playerDidOutputPixelBuffer(frame, at: time, source: .seekDecode, loadID: self.loadID)
                #else
                self.delegate?.playerDidOutputPixelBuffer(frame, at: time, loadID: self.loadID)
                #endif
            }
        }
    }

    @discardableResult
    private func cancelScrubRefinement() -> UInt64 {
        stateLock.lock()
        _scrubRefinementGeneration &+= 1
        let generation = _scrubRefinementGeneration
        let discarded = preparedScrubPlayback
        preparedScrubPlayback = nil
        stateLock.unlock()
        if let discarded { discardPreparedScrubPlayback(discarded) }
        return generation
    }

    private func isScrubRefinementCurrent(_ generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _scrubRefinementGeneration == generation
    }

    private func storePreparedScrubPlayback(_ prepared: PreparedScrubPlayback, generation: UInt64) -> Bool {
        stateLock.lock()
        guard _scrubRefinementGeneration == generation else { stateLock.unlock(); return false }
        let discarded = preparedScrubPlayback
        preparedScrubPlayback = prepared
        stateLock.unlock()
        if let discarded { discardPreparedScrubPlayback(discarded) }
        return true
    }

    private func takePreparedScrubPlayback(at position: Double) -> PreparedScrubPlayback? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let prepared = preparedScrubPlayback, !_isReversing,
              abs(prepared.position - position) <= Self.timestampTolerance,
              CVPixelBufferGetWidth(prepared.preview) == Int(frameWidth),
              CVPixelBufferGetHeight(prepared.preview) == Int(frameHeight) else { return nil }
        preparedScrubPlayback = nil
        return prepared
    }

    private func discardPreparedScrubPlayback(_ prepared: PreparedScrubPlayback) {
        let context = prepared.context
        // No self capture: this is also reached from deinit/cleanup.
        scrubRefinementQueue.async { Self.closeAuxiliaryDecodeContext(context) }
    }

    private func adoptPreparedScrubPlayback(_ prepared: PreparedScrubPlayback) {
        libavLock.lock()
        let previous = formatCtx.flatMap { format in
            codecCtx.map { AuxiliaryDecodeContext(formatCtx: format, codecCtx: $0,
                                                  streamIdx: videoStreamIdx, timeBase: videoTimeBase) }
        }
        formatCtx = prepared.context.formatCtx
        codecCtx = prepared.context.codecCtx
        videoStreamIdx = prepared.context.streamIdx
        videoTimeBase = prepared.context.timeBase
        // Refinement may have returned before draining the current packet.
        // Consume its remaining output before sending another packet.
        decoderNeedsDrain = true
        libavLock.unlock()
        for frame in prepared.frames { frameQueue.enqueue(frame) }
        if let previous { scrubRefinementQueue.async { Self.closeAuxiliaryDecodeContext(previous) } }
    }

    private func decodeScrubRefinement(url: URL, target: Double, startSeconds: Double, generation: UInt64) -> PreparedScrubPlayback? {
        let deadline = CACurrentMediaTime() + 5
        guard let context = openAuxiliaryDecodeContext(url: url) else { return nil }
        var transferredContext = false
        defer { if !transferredContext { Self.closeAuxiliaryDecodeContext(context) } }
        guard isScrubRefinementCurrent(generation) else { return nil }
        let timestamp = Int64((target + startSeconds) * Double(AV_TIME_BASE))
        guard av_seek_frame(context.formatCtx, -1, timestamp, AVSEEK_FLAG_BACKWARD) >= 0 else { return nil }
        avcodec_flush_buffers(context.codecCtx)

        var pkt = av_packet_alloc()
        var frm = av_frame_alloc()
        var previous = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frm)
            av_frame_free(&previous)
        }
        guard let packet = pkt, let frame = frm, let previousFrame = previous else { return nil }

        func prepare(_ selected: UnsafeMutablePointer<AVFrame>, following: UnsafeMutablePointer<AVFrame>? = nil) -> PreparedScrubPlayback? {
            func snapshot(_ source: UnsafeMutablePointer<AVFrame>) -> DecodedFrame? {
                let rawPTS = source.pointee.pts != Self.noPTS ? source.pointee.pts : source.pointee.best_effort_timestamp
                guard rawPTS != Self.noPTS, let pixelBuffer = firstFrameToPixelBuffer(source) else { return nil }
                let pts = Self.correctedTimestamp(Double(rawPTS) * av_q2d(context.timeBase) - startSeconds)
                return DecodedFrame(pixelBuffer: pixelBuffer, pts: pts)
            }
            guard let selectedFrame = snapshot(selected) else { return nil }
            var frames = [selectedFrame]
            if let following {
                guard let nextFrame = snapshot(following) else { return nil }
                frames.append(nextFrame)
            }
            transferredContext = true
            return PreparedScrubPlayback(context: context, position: target,
                                         preview: selectedFrame.pixelBuffer, frames: frames)
        }
        while CACurrentMediaTime() < deadline && isScrubRefinementCurrent(generation) {
            let readResult = av_read_frame(context.formatCtx, packet)
            if readResult < 0 {
                avcodec_send_packet(context.codecCtx, nil)
            } else if packet.pointee.stream_index != context.streamIdx {
                av_packet_unref(packet)
                continue
            } else {
                avcodec_send_packet(context.codecCtx, packet)
                av_packet_unref(packet)
            }
            while CACurrentMediaTime() < deadline && isScrubRefinementCurrent(generation) {
                guard avcodec_receive_frame(context.codecCtx, frame) >= 0 else { break }
                let rawPTS = frame.pointee.pts != Self.noPTS ? frame.pointee.pts : frame.pointee.best_effort_timestamp
                guard rawPTS != Self.noPTS else { av_frame_unref(frame); continue }
                let pts = Self.correctedTimestamp(Double(rawPTS) * av_q2d(context.timeBase) - startSeconds)
                if pts >= target - Self.timestampTolerance {
                    if pts > target + Self.timestampTolerance {
                        // Some demuxers land after the target. Keep the cached
                        // preview if its presentation interval cannot be established.
                        guard previousFrame.pointee.width > 0 else { return nil }
                        return prepare(previousFrame, following: frame)
                    } else {
                        return prepare(frame)
                    }
                }
                av_frame_unref(previousFrame)
                av_frame_ref(previousFrame, frame)
                av_frame_unref(frame)
            }
            if readResult < 0 {
                return previousFrame.pointee.width > 0 && CACurrentMediaTime() < deadline && isScrubRefinementCurrent(generation)
                    ? prepare(previousFrame) : nil
            }
        }
        return nil
    }

    @discardableResult
    private func outputCachedFrame(near target: Double, at time: CMTime) -> Bool {
        bidirectionalCache.updatePosition(target)

        if let pb = bidirectionalCache.pixelBuffer(nearPTS: target) {
            #if DEBUG
            delegate?.playerDidOutputPixelBuffer(pb, at: time, source: .bidirectionalCache, loadID: loadID)
            #else
            delegate?.playerDidOutputPixelBuffer(pb, at: time, loadID: loadID)
            #endif
            return true
        }

        if let cached = recentFrameCache.frame(nearPTS: target) {
            #if DEBUG
            delegate?.playerDidOutputPixelBuffer(cached.pixelBuffer, at: time, source: .recentCache, loadID: loadID)
            #else
            delegate?.playerDidOutputPixelBuffer(cached.pixelBuffer, at: time, loadID: loadID)
            #endif
            return true
        }

        #if DEBUG
        if let hit = timelinePreviewCache.pixelBufferHit(nearPTS: target, tolerance: timelinePreviewLookupTolerance) {
            delegate?.playerDidOutputPixelBuffer(
                hit.pixelBuffer,
                at: time,
                source: .timelinePreviewCache(index: hit.index, count: hit.count),
                loadID: loadID
            )
            return true
        }
        #else
        if let pb = timelinePreviewCache.pixelBuffer(nearPTS: target, tolerance: timelinePreviewLookupTolerance) {
            delegate?.playerDidOutputPixelBuffer(pb, at: time, loadID: loadID)
            return true
        }
        #endif

        return false
    }

    @discardableResult
    private func primeFrameQueueFromCache(startingAt target: Double) -> Double? {
        let frameDuration = 1.0 / max(1.0, fpsValue)
        // Nothing from the out point on, which the decoder never queues either.
        let rangeEnd = playbackBounds.earlyEnd.map { $0 - Self.timestampTolerance } ?? .infinity
        let endPTS = min(target + frameDuration * Double(max(2, frameQueue.capacity)), rangeEnd)
        let maxPrimedFrames = max(2, frameQueue.capacity / 2)
        let cachedFrames = bidirectionalCache.decodedFramesInRange(
            from: target,
            to: endPTS,
            maxCount: maxPrimedFrames
        )

        let maxInitialGap = max(frameDuration * 1.5, 0.05)
        let maxContiguousGap = max(frameDuration * 1.75, 0.05)
        var previousPTS: Double?
        var lastPrimedPTS: Double?

        for frame in cachedFrames {
            if previousPTS == nil {
                guard frame.pts <= target + maxInitialGap else { break }
            } else if let previousPTS, frame.pts - previousPTS > maxContiguousGap {
                break
            }

            guard frameQueue.enqueue(frame) else { break }
            previousPTS = frame.pts
            lastPrimedPTS = frame.pts
        }

        return lastPrimedPTS
    }

    private func setDecodeSkipPTS(target: Double, primedUntil: Double?) {
        guard let primedUntil else {
            decodeSkipPTS = target
            return
        }
        decodeSkipPTS = max(target, primedUntil + Self.decodePrerollTolerance)
    }

    @discardableResult
    private func outputBidirectionalPlaybackFallback(near target: Double, at time: CMTime) -> Bool {
        guard let pb = bidirectionalCache.pixelBuffer(nearPTS: target, tolerance: playbackCacheLookupTolerance) else {
            return false
        }

        #if DEBUG
        delegate?.playerDidOutputPixelBuffer(pb, at: time, source: .bidirectionalCacheQueue, loadID: loadID)
        #else
        delegate?.playerDidOutputPixelBuffer(pb, at: time, loadID: loadID)
        #endif
        bidirectionalCache.updatePosition(target)
        return true
    }

    /// The position the scratch starts from, in seconds; nil without audio.
    @discardableResult
    func startScratch(initialDisplacementSeconds: Double = 0) -> Double? {
        isScratching = true
        return pcmAudio?.startScratch(initialDisplacementSeconds: initialDisplacementSeconds)
    }

    func updateScratch(seconds: Double) {
        pcmAudio?.updateScratch(seconds: seconds)
    }

    func endScratch() {
        isScratching = false
        pcmAudio?.endScratch()
    }

    // MARK: - libav Open / Close

    private func openLibav(url: URL) throws {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?

        var ret = avformat_open_input(&fmtCtx, url.path, nil, nil)
        guard ret == 0, let fmtCtx = fmtCtx else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("avformat_open_input failed: \(ret)")
        }
        self.formatCtx = fmtCtx

        ret = avformat_find_stream_info(fmtCtx, nil)
        guard ret >= 0 else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("avformat_find_stream_info failed: \(ret)")
        }
        timelineStartSeconds = Self.timelineStart(in: fmtCtx)

        // Find best video stream
        let streamIdx = av_find_best_stream(fmtCtx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard streamIdx >= 0 else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("No video stream found")
        }
        self.videoStreamIdx = streamIdx

        let stream = fmtCtx.pointee.streams[Int(streamIdx)]!
        let codecParams = stream.pointee.codecpar!
        self.videoTimeBase = stream.pointee.time_base
        self.frameWidth = codecParams.pointee.width
        self.frameHeight = codecParams.pointee.height

        // Calculate FPS
        let avgFrameRate = stream.pointee.avg_frame_rate
        if avgFrameRate.den > 0 && avgFrameRate.num > 0 {
            self.fpsValue = Double(avgFrameRate.num) / Double(avgFrameRate.den)
        }

        // Find decoder
        let codec = avcodec_find_decoder(codecParams.pointee.codec_id)
        guard codec != nil else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("Codec not found: \(codecParams.pointee.codec_id)")
        }

        // Allocate codec context
        let cdcCtx = avcodec_alloc_context3(codec)
        guard let cdcCtx = cdcCtx else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("avcodec_alloc_context3 failed")
        }
        self.codecCtx = cdcCtx

        ret = avcodec_parameters_to_context(cdcCtx, codecParams)
        guard ret >= 0 else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("avcodec_parameters_to_context failed: \(ret)")
        }

        // Try VideoToolbox HW acceleration
        setupVideoToolbox(cdcCtx)

        // Open codec
        ret = avcodec_open2(cdcCtx, codec, nil)
        guard ret == 0 else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("avcodec_open2 failed: \(ret)")
        }

        // Create pixel buffer pool
        createPixelBufferPool()

        // Set up swscale context for BGRA conversion
        setupSwscale()
    }

    private var boundedDurationSeconds: Double? {
        Self.validDurationSeconds(CMTimeGetSeconds(duration))
    }

    /// The playable section in seconds.
    private struct PlaybackBounds {
        var start: Double = 0
        /// nil while the duration is unknown.
        var end: Double?
        /// True when a playback range ends before the media does.
        var endsEarly = false

        /// The out point that must stop decoding before the file ends.
        var earlyEnd: Double? { endsEarly ? end : nil }
    }

    private var playbackBounds: PlaybackBounds {
        stateLock.lock(); defer { stateLock.unlock() }
        return _playbackBounds
    }

    /// Limits seeks, loops, and stop to a normalized section; nil plays the whole file.
    func setPlaybackRange(_ range: PlaybackRange?) {
        stateLock.lock()
        _playbackRange = range
        stateLock.unlock()
        updatePlaybackBounds()
    }

    /// Recomputes the bounds and silences audio past the out point. Called
    /// after the range or the duration changes; serialized so whichever call
    /// runs last sees both.
    private func updatePlaybackBounds() {
        playbackBoundsUpdateLock.withLock {
            var bounds = PlaybackBounds()
            if let durationSec = boundedDurationSeconds {
                stateLock.lock()
                let range = _playbackRange ?? .full
                stateLock.unlock()
                bounds = PlaybackBounds(
                    start: range.start * durationSec,
                    end: range.end * durationSec,
                    endsEarly: range.end < 1
                )
            }
            stateLock.lock()
            _playbackBounds = bounds
            stateLock.unlock()
            if let audio = pcmAudio { applyBounds(bounds, to: audio) }
        }
    }

    /// playbackBoundsUpdateLock held.
    private func applyBounds(_ bounds: PlaybackBounds, to audio: PCMAudioEngine) {
        audio.setPlayableEnd(seconds: bounds.earlyEnd)
        audio.setDisplayEnd(seconds: bounds.end)
        applyAudioLoop(bounds, to: audio)
    }

    /// Lets the audio loop the section by itself, so its end runs into its
    /// start without a gap; the decode loop follows with the video. Without
    /// a known end, the decode loop restarts both at EOF.
    private func syncAudioLoop() {
        playbackBoundsUpdateLock.withLock {
            if let audio = pcmAudio { applyAudioLoop(playbackBounds, to: audio) }
        }
    }

    /// playbackBoundsUpdateLock held, so the newest loop setting lands last.
    private func applyAudioLoop(_ bounds: PlaybackBounds, to audio: PCMAudioEngine) {
        if isLooping, let end = bounds.end, end > bounds.start {
            audio.setLoop(start: bounds.start, end: end)
        } else {
            audio.clearLoop()
        }
    }

    private func clampedPlaybackSeconds(_ seconds: Double) -> Double {
        let bounds = playbackBounds
        guard seconds.isFinite else { return bounds.start }
        let target = max(bounds.start, seconds)
        guard let end = bounds.end else { return target }
        return min(target, end)
    }

    /// Playback resumed outside the section (or at its out point) begins at the in point.
    private func playbackStartPosition(from position: Double) -> Double {
        let bounds = playbackBounds
        if position < bounds.start - Self.timestampTolerance { return bounds.start }
        if let end = bounds.earlyEnd, position >= end - Self.timestampTolerance { return bounds.start }
        return position
    }

    /// The container's duration, else its video stream's. Nil if neither says:
    /// some report AV_NOPTS_VALUE or 0 although the sound's length is known.
    private func videoDurationSeconds() -> Double? {
        libavLock.withLock {
            guard let formatCtx else { return nil }
            return Self.formatDurationSeconds(formatCtx.pointee.duration)
                ?? formatCtx.pointee.streams[Int(videoStreamIdx)].flatMap { Self.streamDurationSeconds($0.pointee) }
        }
    }

    /// The longest other stream's, for a file whose sound could not be read either.
    private func otherStreamDurationSeconds() -> Double? {
        libavLock.withLock {
            formatCtx.flatMap { Self.bestMediaStreamDurationSeconds(formatCtx: $0, excludingStream: videoStreamIdx) }
        }
    }

    private static func validDurationSeconds(_ seconds: Double?) -> Double? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    private static func timelineStart(in format: UnsafeMutablePointer<AVFormatContext>) -> Double {
        let start = format.pointee.start_time
        return start == noPTS ? 0 : Double(start) / Double(AV_TIME_BASE)
    }

    private static func correctedTimestamp(_ seconds: Double) -> Double {
        // Container start_time is rounded to microseconds. Preserve actual
        // negative preroll, but keep a rounded first frame on the zero origin.
        seconds < 0 && seconds >= -timestampTolerance ? 0 : seconds
    }

    private static func formatDurationSeconds(_ duration: Int64) -> Double? {
        guard duration != Self.noPTS, duration > 0 else { return nil }
        return validDurationSeconds(Double(duration) / Double(AV_TIME_BASE))
    }

    private static func streamDurationSeconds(_ stream: AVStream) -> Double? {
        guard stream.duration != Self.noPTS, stream.duration > 0 else { return nil }
        return validDurationSeconds(Double(stream.duration) * av_q2d(stream.time_base))
    }

    private static func bestMediaStreamDurationSeconds(
        formatCtx: UnsafeMutablePointer<AVFormatContext>,
        excludingStream excludedStream: Int32
    ) -> Double? {
        var best: Double?
        for idx in 0..<Int(formatCtx.pointee.nb_streams) where idx != Int(excludedStream) {
            guard let stream = formatCtx.pointee.streams[idx],
                  let codecParams = stream.pointee.codecpar else { continue }

            let mediaType = codecParams.pointee.codec_type
            guard mediaType == AVMEDIA_TYPE_VIDEO || mediaType == AVMEDIA_TYPE_AUDIO else { continue }

            guard let duration = streamDurationSeconds(stream.pointee) else { continue }
            if best == nil || duration > best! {
                best = duration
            }
        }
        return best
    }

    private func setupVideoToolbox(_ cdcCtx: UnsafeMutablePointer<AVCodecContext>) {
        var hwDeviceCtx: UnsafeMutablePointer<AVBufferRef>?
        let ret = av_hwdevice_ctx_create(&hwDeviceCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0)
        if ret == 0, let hwCtx = hwDeviceCtx {
            cdcCtx.pointee.hw_device_ctx = av_buffer_ref(hwCtx)
            av_buffer_unref(&hwDeviceCtx)
            print("[FFmpegLib] VideoToolbox HW acceleration enabled")
        } else {
            print("[FFmpegLib] VideoToolbox not available, using SW decoding")
        }
    }

    private func setupSwscale() {
        guard let cdcCtx = codecCtx else { return }
        let srcFmt = cdcCtx.pointee.pix_fmt
        let dstFmt = AV_PIX_FMT_BGRA

        // swscale may not be needed if HW decoding outputs BGRA or NV12
        // Set up anyway as fallback
        swsCtx = sws_getContext(
            frameWidth, frameHeight, srcFmt,
            frameWidth, frameHeight, dstFmt,
            Int32(SWS_BILINEAR.rawValue), nil, nil, nil
        )
    }

    // MARK: - Pre-decode Thread (separate ffmpeg context)

    private var preFmtCtx: UnsafeMutablePointer<AVFormatContext>?
    private var preCodecCtx: UnsafeMutablePointer<AVCodecContext>?
    private var preVideoStreamIdx: Int32 = -1
    private var preVideoTimeBase: AVRational = AVRational(num: 1, den: 1)
    private var preDecodeThread: Thread?
    private var _preDecodeShouldStop = false
    private var preDecodeShouldStop: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _preDecodeShouldStop }
        set { stateLock.lock(); _preDecodeShouldStop = newValue; stateLock.unlock() }
    }
    private var preDecodeStoppedSemaphore: DispatchSemaphore?
    private let preDecodeLifecycleLock = NSLock()
    /// Asked for before its context was open. Under `preDecodeLifecycleLock`.
    private var preDecodeIsWanted = false

    private func openAuxiliaryDecodeContext(url: URL) -> AuxiliaryDecodeContext? {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        var cdcCtx: UnsafeMutablePointer<AVCodecContext>?
        defer {
            if cdcCtx != nil { avcodec_free_context(&cdcCtx) }
            if fmtCtx != nil { avformat_close_input(&fmtCtx) }
        }

        guard avformat_open_input(&fmtCtx, url.path, nil, nil) == 0, let openedFmtCtx = fmtCtx else { return nil }
        guard avformat_find_stream_info(openedFmtCtx, nil) >= 0 else { return nil }

        let streamIdx = av_find_best_stream(openedFmtCtx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard streamIdx >= 0 else { return nil }

        let stream = openedFmtCtx.pointee.streams[Int(streamIdx)]!
        let codecParams = stream.pointee.codecpar!
        guard let codec = avcodec_find_decoder(codecParams.pointee.codec_id) else { return nil }
        cdcCtx = avcodec_alloc_context3(codec)
        guard let openedCodecCtx = cdcCtx else { return nil }

        guard avcodec_parameters_to_context(openedCodecCtx, codecParams) >= 0 else { return nil }
        // Enable VideoToolbox on auxiliary decode contexts too.
        setupVideoToolbox(openedCodecCtx)
        guard avcodec_open2(openedCodecCtx, codec, nil) == 0 else { return nil }

        let context = AuxiliaryDecodeContext(
            formatCtx: openedFmtCtx,
            codecCtx: openedCodecCtx,
            streamIdx: streamIdx,
            timeBase: stream.pointee.time_base
        )
        fmtCtx = nil
        cdcCtx = nil
        return context
    }

    private static func closeAuxiliaryDecodeContext(_ context: AuxiliaryDecodeContext) {
        var codecCtx: UnsafeMutablePointer<AVCodecContext>? = context.codecCtx
        var formatCtx: UnsafeMutablePointer<AVFormatContext>? = context.formatCtx
        avcodec_free_context(&codecCtx)
        avformat_close_input(&formatCtx)
    }

    /// Opens the second context, which scratch, scrubbing and reverse decode
    /// ahead with. After the video is ready, as it takes as long as opening
    /// the file; a scrub that began meanwhile has it from then on.
    private func preparePreDecoding(url: URL) async {
        guard let context = openAuxiliaryDecodeContext(url: url) else { return }
        preDecodeLifecycleLock.lock()
        defer { preDecodeLifecycleLock.unlock() }
        guard !isTearingDown, preFmtCtx == nil else { return Self.closeAuxiliaryDecodeContext(context) }
        preFmtCtx = context.formatCtx
        preCodecCtx = context.codecCtx
        preVideoStreamIdx = context.streamIdx
        preVideoTimeBase = context.timeBase
        if preDecodeIsWanted { startPreDecodeThreadLocked() }
    }

    private func closePreDecodeContext() {
        preDecodeLifecycleLock.lock()
        defer { preDecodeLifecycleLock.unlock() }
        if preCodecCtx != nil { avcodec_free_context(&preCodecCtx) }
        if preFmtCtx != nil { avformat_close_input(&preFmtCtx) }
        preVideoStreamIdx = -1
    }

    private func ensurePreDecodeRunning() {
        preDecodeLifecycleLock.lock()
        defer { preDecodeLifecycleLock.unlock() }

        stateLock.lock()
        let isStarted = preDecodeStoppedSemaphore != nil
        stateLock.unlock()
        guard !isStarted else { return }
        guard preFmtCtx != nil else {
            preDecodeIsWanted = true
            return
        }

        startPreDecodeThreadLocked()
    }

    private func startPreDecodeThreadLocked() {
        guard !isTearingDown, stopPreDecodeThreadLocked() else { return }
        let stoppedSemaphore = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            defer {
                if let self {
                    self.stateLock.lock()
                    self.preDecodeThread = nil
                    self.preDecodeStoppedSemaphore = nil
                    self.stateLock.unlock()
                }
                stoppedSemaphore.signal()
            }

            guard let self else { return }
            self.preDecodeLoop()
        }
        thread.name = "FFmpegPreDecodeThread"
        thread.qualityOfService = .userInitiated

        stateLock.lock()
        _preDecodeShouldStop = false
        preDecodeThread = thread
        preDecodeStoppedSemaphore = stoppedSemaphore
        #if VJDECK_TESTING
        workerThreadStartsForTesting += 1
        #endif
        stateLock.unlock()

        thread.start()
    }

    @discardableResult
    private func stopPreDecodeThread(timeout: DispatchTimeInterval = FFmpegInProcessPlayer.threadStopTimeout) -> Bool {
        preDecodeLifecycleLock.lock()
        defer { preDecodeLifecycleLock.unlock() }

        return stopPreDecodeThreadLocked(timeout: timeout)
    }

    @discardableResult
    private func stopPreDecodeThreadLocked(timeout: DispatchTimeInterval = FFmpegInProcessPlayer.threadStopTimeout) -> Bool {
        preDecodeIsWanted = false
        stateLock.lock()
        guard let stoppedSemaphore = preDecodeStoppedSemaphore else {
            _preDecodeShouldStop = true
            stateLock.unlock()
            return true
        }
        _preDecodeShouldStop = true
        stateLock.unlock()

        guard stoppedSemaphore.wait(timeout: .now() + timeout) == .success else {
            print("[FFmpegLib] Pre-decode thread stop timed out")
            return false
        }

        stateLock.lock()
        preDecodeThread = nil
        preDecodeStoppedSemaphore = nil
        stateLock.unlock()
        return true
    }

    private func preDecodeLoop() {
        guard let fmtCtx = preFmtCtx, let cdcCtx = preCodecCtx else { return }

        var pkt = av_packet_alloc()
        var frm = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frm)
        }
        guard let packet = pkt, let frame = frm else { return }

        var lastTargetPTS: Double = -1

        while !preDecodeShouldStop {
            let targetPTS = seekOffset
            guard let dur = boundedDurationSeconds else {
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }

            // Calculate window around current position
            // Bias backward during reverse, forward during normal play
            let cacheFrameCount = bidirectionalCache.frameCount
            let windowTotal = max(2.0, Double(cacheFrameCount) / max(1, fpsValue) * 0.5)
            let windowStart: Double
            let windowEnd: Double
            if isReversing {
                windowStart = max(0, targetPTS - windowTotal * 0.9)
                windowEnd = min(dur, targetPTS + windowTotal * 0.1)
            } else {
                windowStart = max(0, targetPTS - windowTotal * 0.3)
                windowEnd = min(dur, targetPTS + windowTotal * 0.7)
            }

            // If target moved significantly, re-seek
            let moveThreshold = isReversing ? 0.2 : 0.5
            if abs(targetPTS - lastTargetPTS) > moveThreshold {
                lastTargetPTS = targetPTS

                // Seek pre-decode context to window start (nearest keyframe before)
                let ts = Int64((windowStart + timelineStartSeconds) / av_q2d(preVideoTimeBase))
                av_seek_frame(fmtCtx, preVideoStreamIdx, ts, AVSEEK_FLAG_BACKWARD)
                avcodec_flush_buffers(cdcCtx)
            }

            // Decode frames until we fill the window or target moves
            var framesDecoded = 0
            let maxPerBatch = 30

            while !preDecodeShouldStop && framesDecoded < maxPerBatch {
                let readRet = av_read_frame(fmtCtx, packet)
                if readRet < 0 {
                    // EOF — seek back to start of window
                    let ts = Int64((windowStart + timelineStartSeconds) / av_q2d(preVideoTimeBase))
                    av_seek_frame(fmtCtx, preVideoStreamIdx, ts, AVSEEK_FLAG_BACKWARD)
                    avcodec_flush_buffers(cdcCtx)
                    break
                }

                if packet.pointee.stream_index != preVideoStreamIdx {
                    av_packet_unref(packet)
                    continue
                }

                avcodec_send_packet(cdcCtx, packet)
                av_packet_unref(packet)

                while !preDecodeShouldStop {
                    let recvRet = avcodec_receive_frame(cdcCtx, frame)
                    if recvRet < 0 { break }

                    var rawPTS = frame.pointee.pts
                    if rawPTS == Self.noPTS {
                        rawPTS = frame.pointee.best_effort_timestamp
                    }
                    let pts = Self.correctedTimestamp(Double(rawPTS) * av_q2d(preVideoTimeBase) - timelineStartSeconds)

                    // Skip frames outside window
                    if pts > windowEnd {
                        av_frame_unref(frame)
                        break
                    }

                    // Only cache if not already present
                    if bidirectionalCache.frame(nearPTS: pts, tolerance: 0.01) == nil {
                        if let cached = captureFrameForCache(frame, pts: pts) {
                            bidirectionalCache.insert(cached)
                            framesDecoded += 1
                        }
                    }

                    av_frame_unref(frame)
                }

                // Check if target moved during decode
                if abs(seekOffset - lastTargetPTS) > 0.5 {
                    break
                }
            }

            // Sleep briefly before next check
            Thread.sleep(forTimeInterval: framesDecoded > 0 ? 0.01 : 0.05)
        }
    }

    private func startTimelinePreviewThread(url: URL) {
        timelinePreviewLifecycleLock.lock()
        defer { timelinePreviewLifecycleLock.unlock() }

        guard !isTearingDown, stopTimelinePreviewThreadLocked() else { return }

        stateLock.lock()
        _timelinePreviewShouldStop = false
        _timelinePreviewGeneration &+= 1
        let generation = _timelinePreviewGeneration
        stateLock.unlock()

        let stoppedSemaphore = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self, url, generation] in
            defer {
                if let self {
                    self.stateLock.lock()
                    if self._timelinePreviewGeneration == generation {
                        self.timelinePreviewThread = nil
                        self.timelinePreviewStoppedSemaphore = nil
                    }
                    self.stateLock.unlock()
                }
                stoppedSemaphore.signal()
            }

            self?.timelinePreviewDecodeLoop(url: url, generation: generation)
        }
        thread.name = "FFmpegTimelinePreviewThread"
        thread.qualityOfService = .utility

        stateLock.lock()
        timelinePreviewThread = thread
        timelinePreviewStoppedSemaphore = stoppedSemaphore
        #if VJDECK_TESTING
        workerThreadStartsForTesting += 1
        #endif
        stateLock.unlock()

        thread.start()
    }

    @discardableResult
    private func stopTimelinePreviewThread(timeout: DispatchTimeInterval = FFmpegInProcessPlayer.threadStopTimeout) -> Bool {
        timelinePreviewLifecycleLock.lock()
        defer { timelinePreviewLifecycleLock.unlock() }

        return stopTimelinePreviewThreadLocked(timeout: timeout)
    }

    @discardableResult
    private func stopTimelinePreviewThreadLocked(timeout: DispatchTimeInterval = FFmpegInProcessPlayer.threadStopTimeout) -> Bool {
        stateLock.lock()
        _timelinePreviewShouldStop = true
        _timelinePreviewGeneration &+= 1
        guard let stoppedSemaphore = timelinePreviewStoppedSemaphore else {
            stateLock.unlock()
            return true
        }
        stateLock.unlock()

        guard stoppedSemaphore.wait(timeout: .now() + timeout) == .success else {
            print("[FFmpegLib] Timeline preview thread stop timed out")
            return false
        }

        stateLock.lock()
        timelinePreviewThread = nil
        timelinePreviewStoppedSemaphore = nil
        stateLock.unlock()
        return true
    }

    private func timelinePreviewIsCurrent(generation: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !_timelinePreviewShouldStop && _timelinePreviewGeneration == generation
    }

    private var timelinePreviewLookupTolerance: Double {
        return max(0.05, min(0.25, timelinePreviewInterval * 0.75))
    }

    private var playbackCacheLookupTolerance: Double {
        let frameDuration = 1.0 / max(1.0, fpsValue)
        return min(0.08, max(0.034, frameDuration * 1.25))
    }

    private var stalePlaybackFrameTolerance: Double {
        let frameDuration = 1.0 / max(1.0, fpsValue)
        return max(0.05, frameDuration * 2.0)
    }

    private func timelinePreviewDecodeLoop(url: URL, generation: Int) {
        guard let context = openAuxiliaryDecodeContext(url: url) else { return }
        defer { Self.closeAuxiliaryDecodeContext(context) }

        var pkt: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        var frm: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frm)
        }
        guard let packet = pkt, let frame = frm else { return }

        let interval = max(0.05, timelinePreviewInterval)
        let previewW = timelinePreviewWidth
        let previewH = timelinePreviewHeight
        guard previewW > 0, previewH > 0 else { return }

        var nextSamplePTS = 0.0
        var inserted = 0
        var decoded = 0
        let batchSize = 120

        while timelinePreviewIsCurrent(generation: generation) {
            let readRet = av_read_frame(context.formatCtx, packet)
            if readRet < 0 { break }

            if packet.pointee.stream_index != context.streamIdx {
                av_packet_unref(packet)
                continue
            }

            avcodec_send_packet(context.codecCtx, packet)
            av_packet_unref(packet)

            while timelinePreviewIsCurrent(generation: generation) {
                let recvRet = avcodec_receive_frame(context.codecCtx, frame)
                if recvRet < 0 { break }
                decoded += 1

                var rawPTS = frame.pointee.pts
                if rawPTS == Self.noPTS {
                    rawPTS = frame.pointee.best_effort_timestamp
                }
                guard rawPTS != Self.noPTS else {
                    av_frame_unref(frame)
                    continue
                }

                let pts = Self.correctedTimestamp(Double(rawPTS) * av_q2d(context.timeBase) - timelineStartSeconds)
                guard pts.isFinite, pts >= 0 else {
                    av_frame_unref(frame)
                    continue
                }

                if pts + interval * 0.25 >= nextSamplePTS {
                    if !timelinePreviewCache.contains(nearPTS: pts, tolerance: interval * 0.45),
                       let cached = captureTimelinePreviewFrame(frame, pts: pts, width: previewW, height: previewH) {
                        timelinePreviewCache.insert(cached)
                        inserted += 1
                    }
                    while nextSamplePTS <= pts {
                        nextSamplePTS += interval
                    }
                }

                av_frame_unref(frame)

                if decoded % batchSize == 0 {
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
        }

        #if DEBUG
        if inserted > 0 {
            print("[FFmpegLib] Timeline preview cache filled: \(inserted) frames")
        }
        #endif
    }

    private func closeLibav() {
        libavLock.lock()
        defer { libavLock.unlock() }
        decoderNeedsDrain = false

        if let ctx = swsCtx {
            sws_freeContext(ctx)
            swsCtx = nil
        }
        if codecCtx != nil {
            avcodec_free_context(&codecCtx)
        }
        if formatCtx != nil {
            avformat_close_input(&formatCtx)
        }
    }

    private func seekLibav(to seconds: Double) {
        guard seconds.isFinite else { return }
        libavLock.lock()
        defer { libavLock.unlock() }
        decoderNeedsDrain = false
        guard let fmtCtx = formatCtx else { return }

        let target = max(0, seconds)
        let ts = Int64((target + timelineStartSeconds) * Double(AV_TIME_BASE))
        av_seek_frame(fmtCtx, -1, ts, AVSEEK_FLAG_BACKWARD)

        if let cdcCtx = codecCtx {
            avcodec_flush_buffers(cdcCtx)
        }
    }

    // MARK: - Decode Thread

    /// Called under playbackSeekLock before changing the seek clock or audio.
    private func invalidateDecodeSeekForPreview() {
        stateLock.lock()
        // An older queued or in-flight seek must not end this new preview.
        _decodeSeekGeneration &+= 1
        _pendingDecodeSeekTarget = nil
        _isSeekPreviewing = true
        stateLock.unlock()
    }

    private func requestDecodeThreadSeek(to target: Double) {
        stateLock.lock()
        _pendingDecodeSeekTarget = target
        _decodeSeekGeneration &+= 1
        _decodeSkipPTS = target
        _isSeekPreviewing = true
        stateLock.unlock()
        frameQueue.flush()
    }

    private func takePendingDecodeSeek() -> (target: Double, generation: UInt64)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let target = _pendingDecodeSeekTarget else { return nil }
        _pendingDecodeSeekTarget = nil
        return (target, _decodeSeekGeneration)
    }

    private var hasPendingDecodeSeek: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _pendingDecodeSeekTarget != nil
    }

    private func completeDecodeThreadSeek(generation: UInt64) {
        stateLock.lock()
        if _decodeSeekGeneration == generation && _pendingDecodeSeekTarget == nil {
            _isSeekPreviewing = false
        }
        stateLock.unlock()
    }

    private var isDecodeThreadActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return decodeStoppedSemaphore != nil
    }

    private func startDecodeThread() {
        decodeLifecycleLock.lock()
        defer { decodeLifecycleLock.unlock() }

        guard !isTearingDown, stopDecodeThreadLocked() else { return }
        let stoppedSemaphore = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            defer {
                if let self {
                    if self.decodeShouldStop {
                        self.frameQueue.flush()
                        self.reverseFrameQueue.flush()
                    }
                    self.stateLock.lock()
                    self.decodeThread = nil
                    self.decodeStoppedSemaphore = nil
                    self.stateLock.unlock()
                }
                stoppedSemaphore.signal()
            }

            guard let self else { return }
            if !self.decodeShouldStop {
                if self.isReversing {
                    self.reverseDecodeLoop()
                } else {
                    self.decodeLoop()
                }
            }
        }
        thread.name = "FFmpegDecodeThread"
        thread.qualityOfService = .userInteractive

        stateLock.lock()
        _decodeShouldStop = false
        decodeThread = thread
        decodeStoppedSemaphore = stoppedSemaphore
        #if VJDECK_TESTING
        workerThreadStartsForTesting += 1
        #endif
        stateLock.unlock()

        thread.start()
    }

    @discardableResult
    private func stopDecodeThread(timeout: DispatchTimeInterval = FFmpegInProcessPlayer.threadStopTimeout) -> Bool {
        decodeLifecycleLock.lock()
        defer { decodeLifecycleLock.unlock() }

        return stopDecodeThreadLocked(timeout: timeout)
    }

    @discardableResult
    private func stopDecodeThreadLocked(timeout: DispatchTimeInterval = FFmpegInProcessPlayer.threadStopTimeout) -> Bool {
        stateLock.lock()
        guard let stoppedSemaphore = decodeStoppedSemaphore else {
            _decodeShouldStop = true
            _pendingDecodeSeekTarget = nil
            stateLock.unlock()
            return true
        }
        _decodeShouldStop = true
        _pendingDecodeSeekTarget = nil
        stateLock.unlock()

        guard stoppedSemaphore.wait(timeout: .now() + timeout) == .success else {
            print("[FFmpegLib] Decode thread stop timed out")
            return false
        }

        stateLock.lock()
        decodeThread = nil
        decodeStoppedSemaphore = nil
        stateLock.unlock()
        return true
    }

    private func decodeLoop() {
        var pkt: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        var frm: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frm)
        }

        guard let packet = pkt, let frame = frm else { return }

        // Outer loop for seamless looping (no recursion)
        outer: while !decodeShouldStop {
            // PTS of the first frame at or after a playback range's out point.
            var passedRangeEndAt: Double?
            var audioWrapped = false
            // A frame past the seek's skip point was decoded: the decoder is
            // no longer catching up from the keyframe.
            var reachedSkipPoint = false
            while !decodeShouldStop {
                if let pendingSeek = takePendingDecodeSeek() {
                    reachedSkipPoint = false
                    frameQueue.flush()
                    decodeSkipPTS = pendingSeek.target
                    seekLibav(to: pendingSeek.target)
                    let primedUntil = primeFrameQueueFromCache(startingAt: pendingSeek.target)
                    setDecodeSkipPTS(target: pendingSeek.target, primedUntil: primedUntil)
                    completeDecodeThreadSeek(generation: pendingSeek.generation)
                    continue
                }

                if isSeekPreviewing {
                    Thread.sleep(forTimeInterval: 0.005)
                    continue
                }

                // The audio is back at the loop's start before the decoder
                // reached the end: follow it now. Frames past the clock would
                // never be shown, and a full queue would keep the decoder from
                // the end for good. A decoder still catching up from the
                // keyframe is in the loop already; starting it over would never
                // let a loop shorter than that catch-up show a frame.
                let wrapHeard = pcmAudio?.takeLoopWrap() == true
                if wrapHeard && reachedSkipPoint {
                    audioWrapped = true
                    break
                }

                if frameQueue.isFull {
                    Thread.sleep(forTimeInterval: 0.005)
                    continue
                }

                libavLock.lock()
                guard let fmtCtx = formatCtx, let cdcCtx = codecCtx else {
                    libavLock.unlock()
                    break outer
                }

                let readRet: Int32
                if decoderNeedsDrain {
                    decoderNeedsDrain = false
                    readRet = 0
                } else {
                    let readStart = CACurrentMediaTime()
                    readRet = av_read_frame(fmtCtx, packet)
                    VideoReadPriority.videoDidRead(from: volume, in: CACurrentMediaTime() - readStart,
                                                   framesAhead: frameQueue.count, of: frameQueue.capacity)
                    if readRet < 0 {
                        // Flush delayed frames before handling EOF.
                        avcodec_send_packet(cdcCtx, nil)
                    } else if packet.pointee.stream_index != videoStreamIdx {
                        av_packet_unref(packet)
                        libavLock.unlock()
                        continue
                    } else {
                        avcodec_send_packet(cdcCtx, packet)
                        av_packet_unref(packet)
                    }
                }

                let rangeEnd = playbackBounds.earlyEnd
                while !decodeShouldStop {
                    let recvRet = avcodec_receive_frame(cdcCtx, frame)
                    if recvRet < 0 { break }

                    var rawPTS = frame.pointee.pts
                    if rawPTS == Self.noPTS {
                        rawPTS = frame.pointee.best_effort_timestamp
                    }
                    let pts = Self.correctedTimestamp(Double(rawPTS) * av_q2d(videoTimeBase) - timelineStartSeconds)

                    // Skip pre-seek frames (keyframe → target gap)
                    if pts < decodeSkipPTS - Self.decodePrerollTolerance {
                        av_frame_unref(frame)
                        continue
                    }
                    reachedSkipPoint = true

                    // Frames from the out point on are never shown; treat it as EOF.
                    if let rangeEnd, pts >= rangeEnd - Self.timestampTolerance {
                        passedRangeEndAt = pts
                        // The packet may still have output. If the out point moves
                        // later, read it before sending the next packet.
                        decoderNeedsDrain = true
                        av_frame_unref(frame)
                        break
                    }

                    // Cache display-ready frame data when preDecodeLoop has not already cached it.
                    if bidirectionalCache.frame(nearPTS: pts, tolerance: 0.01) == nil {
                        if let cached = captureFrameForCache(frame, pts: pts) {
                            bidirectionalCache.insert(cached)
                        }
                    }

                    if let pb = frameToPixelBuffer(frame) {
                        #if DEBUG
                        let decoded = DecodedFrame(pixelBuffer: pb, pts: pts, source: .playbackQueue)
                        #else
                        let decoded = DecodedFrame(pixelBuffer: pb, pts: pts)
                        #endif
                        while !decodeShouldStop && !frameQueue.enqueue(decoded) {
                            Thread.sleep(forTimeInterval: 0.002)
                        }
                    }

                    av_frame_unref(frame)
                }
                libavLock.unlock()
                // Decoder drained or out point reached; handleEOF below,
                // which also follows an audio loop wrap.
                if readRet < 0 || passedRangeEndAt != nil { break }
            }

            // EOF reached — loop or stop
            if !handleEOF(passedRangeEndAt: passedRangeEndAt, audioWrapped: audioWrapped) { break outer }
            // Continue after a loop reset, a later out point, or to process a user seek.
        }
    }

    /// Called from decodeLoop on EOF, at a playback range's out point
    /// (`passedRangeEndAt`), or when the audio's loop wrap was heard first
    /// (`audioWrapped`). Sets up for seamless loop.
    /// Returns true if loop should continue, false to stop.
    private func handleEOF(passedRangeEndAt: Double? = nil, audioWrapped wrapHeard: Bool = false) -> Bool {
        if hasPendingDecodeSeek { return true }
        // Without looping, decoding still waits here until playback reaches the
        // end (the display link stops it there): looping turned on meanwhile
        // loops seamlessly, an out point may still move later, and audio that
        // already wrapped still takes the video with it.
        guard !decodeShouldStop else { return false }

        // Keep the last video frame visible through its display duration and
        // any remaining audio. An empty frame queue alone does not mean EOF
        // has reached the presentation clock.
        var audioWrapped = wrapHeard
        let audioBefore = pcmAudio
        while !decodeShouldStop && !audioWrapped {
            if isSeekPreviewing || hasPendingDecodeSeek { return true }
            let bounds = playbackBounds
            if let passedRangeEndAt,
               bounds.earlyEnd.map({ passedRangeEndAt < $0 - Self.timestampTolerance }) ?? true {
                return true  // The out point moved past the decoder; keep decoding.
            }
            // Audio that loops by itself, or already wrapped before its loop
            // was turned off, restarts the video when its wrap is heard.
            let audioLoops = pcmAudio.map { $0.hasLoop || $0.hasPendingLoopWrap } ?? false
            if audioLoops {
                if pcmAudio?.takeLoopWrap() == true {
                    audioWrapped = true
                    break
                }
            } else if hasReachedPlaybackEnd(bounds) {
                break
            }
            Thread.sleep(forTimeInterval: 0.005)
        }

        playbackSeekLock.lock()
        defer { playbackSeekLock.unlock() }
        if decodeShouldStop { return false }
        // A seek can start during the tail wait or before acquiring this lock.
        // Previewing also covers the interval before its decode request is queued.
        if isSeekPreviewing || hasPendingDecodeSeek { return true }
        // The sound joined as the loop's end came (`joinSound`): it wraps by
        // itself, so come back here and follow it.
        if !audioWrapped, pcmAudio !== audioBefore { return true }
        // Audio already back at the start takes the video with it.
        guard isLooping || audioWrapped else { return false }

        let bounds = playbackBounds
        let start = bounds.start
        // Frames decoded before the out point moved earlier must not block the loop.
        frameQueue.flush()
        restartClock(at: start, endsPassOf: (start, bounds.end))

        seekLibav(to: start)
        let primedUntil = primeFrameQueueFromCache(startingAt: start)
        setDecodeSkipPTS(target: start, primedUntil: primedUntil)

        // Audio without its own loop restarts here, with the video.
        if !audioWrapped {
            pcmAudio?.seek(to: start)
        }

        #if VJDECK_TESTING
        stateLock.withLock { completedLoopsForTesting += 1 }
        #endif

        return true  // caller should re-enter decode loop
    }

    /// An out point ends on the clock alone. The file end also waits for
    /// the remaining decoded frames to be presented.
    private func hasReachedPlaybackEnd(_ bounds: PlaybackBounds) -> Bool {
        let time = currentPlaybackTime()
        if let end = bounds.earlyEnd { return time >= end }
        return frameQueue.isEmpty && (bounds.end.map({ time >= $0 }) ?? true)
    }

    // MARK: - Frame Cache Capture

    private func captureTimelinePreviewFrame(
        _ frame: UnsafeMutablePointer<AVFrame>,
        pts: Double,
        width dstW: Int,
        height dstH: Int
    ) -> CachedFrame? {
        guard dstW > 0, dstH > 0, dstW % 2 == 0, dstH % 2 == 0 else { return nil }

        if frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            guard let cvBuf = frame.pointee.data.3 else { return nil }
            let pixelBuffer = Unmanaged<CVPixelBuffer>.fromOpaque(cvBuf).takeUnretainedValue()
            if Self.isDirectlyCacheablePixelBuffer(pixelBuffer) {
                return CachedFrame(pixelBuffer: pixelBuffer, pts: pts)
            }
            return makeCachedNV12Frame(from: pixelBuffer, pts: pts, width: dstW, height: dstH)
        }

        if frame.pointee.format == AV_PIX_FMT_NV12.rawValue {
            guard let yData = frame.pointee.data.0,
                  let uvData = frame.pointee.data.1 else { return nil }
            return makeCachedNV12FrameFromNV12Planes(
                yData: yData,
                yStride: Int(frame.pointee.linesize.0),
                uvData: uvData,
                uvStride: Int(frame.pointee.linesize.1),
                sourceWidth: Int(frame.pointee.width),
                sourceHeight: Int(frame.pointee.height),
                pts: pts,
                width: dstW,
                height: dstH
            )
        }

        guard let yData = frame.pointee.data.0,
              let uData = frame.pointee.data.1,
              let vData = frame.pointee.data.2 else { return nil }

        return makeCachedNV12FrameFromPlanarYUV420(
            yData: yData,
            yStride: Int(frame.pointee.linesize.0),
            uData: uData,
            uStride: Int(frame.pointee.linesize.1),
            vData: vData,
            vStride: Int(frame.pointee.linesize.2),
            sourceWidth: Int(frame.pointee.width),
            sourceHeight: Int(frame.pointee.height),
            pts: pts,
            width: dstW,
            height: dstH
        )
    }

    private func makeCachedNV12Frame(
        from pixelBuffer: CVPixelBuffer,
        pts: Double,
        width dstW: Int,
        height dstH: Int
    ) -> CachedFrame? {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0, CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return nil }

        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

        if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            return makeCachedNV12FrameFromNV12Planes(
                yData: yBase.assumingMemoryBound(to: UInt8.self),
                yStride: yStride,
                uvData: uvBase.assumingMemoryBound(to: UInt8.self),
                uvStride: uvStride,
                sourceWidth: srcW,
                sourceHeight: srcH,
                pts: pts,
                width: dstW,
                height: dstH
            )
        }

        if fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange {
            return makeCachedNV12FrameFromP010Planes(
                yData: yBase.assumingMemoryBound(to: UInt16.self),
                yStridePixels: yStride / MemoryLayout<UInt16>.stride,
                uvData: uvBase.assumingMemoryBound(to: UInt16.self),
                uvStridePixels: uvStride / MemoryLayout<UInt16>.stride,
                sourceWidth: srcW,
                sourceHeight: srcH,
                pts: pts,
                width: dstW,
                height: dstH
            )
        }

        return nil
    }

    private func makeCachedNV12FrameFromNV12Planes(
        yData: UnsafePointer<UInt8>,
        yStride: Int,
        uvData: UnsafePointer<UInt8>,
        uvStride: Int,
        sourceWidth srcW: Int,
        sourceHeight srcH: Int,
        pts: Double,
        width dstW: Int,
        height dstH: Int
    ) -> CachedFrame? {
        guard srcW > 0, srcH > 0 else { return nil }

        let ySize = dstW * dstH
        let uvSize = ySize / 2
        let nv12 = [UInt8](unsafeUninitializedCapacity: ySize + uvSize) { buffer, count in
            let dst = buffer.baseAddress!
            for row in 0..<dstH {
                let srcY = min(srcH - 1, row * srcH / dstH)
                let srcRow = yData + srcY * yStride
                let dstRow = dst + row * dstW
                for col in 0..<dstW {
                    let srcX = min(srcW - 1, col * srcW / dstW)
                    dstRow[col] = srcRow[srcX]
                }
            }

            let uvDst = dst + ySize
            let srcUVH = max(1, srcH / 2)
            let srcUVW = max(1, srcW / 2)
            let dstUVH = dstH / 2
            let dstUVW = dstW / 2
            for row in 0..<dstUVH {
                let srcY = min(srcUVH - 1, row * srcUVH / max(1, dstUVH))
                let srcRow = uvData + srcY * uvStride
                let dstRow = uvDst + row * dstW
                for col in 0..<dstUVW {
                    let srcX = min(srcUVW - 1, col * srcUVW / max(1, dstUVW))
                    dstRow[col * 2] = srcRow[srcX * 2]
                    dstRow[col * 2 + 1] = srcRow[srcX * 2 + 1]
                }
            }
            count = ySize + uvSize
        }
        return CachedFrame(nv12Data: nv12, pts: pts, width: dstW, height: dstH)
    }

    private func makeCachedNV12FrameFromP010Planes(
        yData: UnsafePointer<UInt16>,
        yStridePixels: Int,
        uvData: UnsafePointer<UInt16>,
        uvStridePixels: Int,
        sourceWidth srcW: Int,
        sourceHeight srcH: Int,
        pts: Double,
        width dstW: Int,
        height dstH: Int
    ) -> CachedFrame? {
        guard srcW > 0, srcH > 0 else { return nil }

        let ySize = dstW * dstH
        let uvSize = ySize / 2
        let nv12 = [UInt8](unsafeUninitializedCapacity: ySize + uvSize) { buffer, count in
            let dst = buffer.baseAddress!
            for row in 0..<dstH {
                let srcY = min(srcH - 1, row * srcH / dstH)
                let srcRow = yData + srcY * yStridePixels
                let dstRow = dst + row * dstW
                for col in 0..<dstW {
                    let srcX = min(srcW - 1, col * srcW / dstW)
                    dstRow[col] = UInt8(truncatingIfNeeded: srcRow[srcX] >> 8)
                }
            }

            let uvDst = dst + ySize
            let srcUVH = max(1, srcH / 2)
            let srcUVW = max(1, srcW / 2)
            let dstUVH = dstH / 2
            let dstUVW = dstW / 2
            for row in 0..<dstUVH {
                let srcY = min(srcUVH - 1, row * srcUVH / max(1, dstUVH))
                let srcRow = uvData + srcY * uvStridePixels
                let dstRow = uvDst + row * dstW
                for col in 0..<dstUVW {
                    let srcX = min(srcUVW - 1, col * srcUVW / max(1, dstUVW))
                    dstRow[col * 2] = UInt8(truncatingIfNeeded: srcRow[srcX * 2] >> 8)
                    dstRow[col * 2 + 1] = UInt8(truncatingIfNeeded: srcRow[srcX * 2 + 1] >> 8)
                }
            }
            count = ySize + uvSize
        }
        return CachedFrame(nv12Data: nv12, pts: pts, width: dstW, height: dstH)
    }

    private func makeCachedNV12FrameFromPlanarYUV420(
        yData: UnsafePointer<UInt8>,
        yStride: Int,
        uData: UnsafePointer<UInt8>,
        uStride: Int,
        vData: UnsafePointer<UInt8>,
        vStride: Int,
        sourceWidth srcW: Int,
        sourceHeight srcH: Int,
        pts: Double,
        width dstW: Int,
        height dstH: Int
    ) -> CachedFrame? {
        guard srcW > 0, srcH > 0 else { return nil }

        let ySize = dstW * dstH
        let uvSize = ySize / 2
        let nv12 = [UInt8](unsafeUninitializedCapacity: ySize + uvSize) { buffer, count in
            let dst = buffer.baseAddress!
            for row in 0..<dstH {
                let srcY = min(srcH - 1, row * srcH / dstH)
                let srcRow = yData + srcY * yStride
                let dstRow = dst + row * dstW
                for col in 0..<dstW {
                    let srcX = min(srcW - 1, col * srcW / dstW)
                    dstRow[col] = srcRow[srcX]
                }
            }

            let uvDst = dst + ySize
            let srcUVH = max(1, srcH / 2)
            let srcUVW = max(1, srcW / 2)
            let dstUVH = dstH / 2
            let dstUVW = dstW / 2
            for row in 0..<dstUVH {
                let srcY = min(srcUVH - 1, row * srcUVH / max(1, dstUVH))
                let uRow = uData + srcY * uStride
                let vRow = vData + srcY * vStride
                let dstRow = uvDst + row * dstW
                for col in 0..<dstUVW {
                    let srcX = min(srcUVW - 1, col * srcUVW / max(1, dstUVW))
                    dstRow[col * 2] = uRow[srcX]
                    dstRow[col * 2 + 1] = vRow[srcX]
                }
            }
            count = ySize + uvSize
        }
        return CachedFrame(nv12Data: nv12, pts: pts, width: dstW, height: dstH)
    }

    /// Capture a decoded frame for seek/scrub caching.
    /// HW path keeps the VideoToolbox CVPixelBuffer directly to avoid CPU copies.
    /// SW path: copies Y plane and interleaves U+V planes from YUV420P AVFrame.
    private func captureFrameForCache(_ frame: UnsafeMutablePointer<AVFrame>, pts: Double) -> CachedFrame? {
        let w = Int(frameWidth)
        let h = Int(frameHeight)
        guard w > 0 && h > 0 else { return nil }

        let ySize = w * h
        let uvSize = ySize / 2  // interleaved UV

        if frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            guard let pixelBuffer = videoToolboxPixelBuffer(from: frame) else { return nil }
            return Self.isDirectlyCacheablePixelBuffer(pixelBuffer)
                ? CachedFrame(pixelBuffer: pixelBuffer, pts: pts)
                : nil

        } else {
            // SW decoded — YUV420P planar (data[0]=Y, data[1]=U, data[2]=V)
            guard let yData = frame.pointee.data.0,
                  let uData = frame.pointee.data.1,
                  let vData = frame.pointee.data.2 else { return nil }
            let yStride = Int(frame.pointee.linesize.0)
            let uStride = Int(frame.pointee.linesize.1)
            let vStride = Int(frame.pointee.linesize.2)
            let uvH = h / 2
            let uvW = w / 2

            let nv12 = [UInt8](unsafeUninitializedCapacity: ySize + uvSize) { buf, count in
                let dst = buf.baseAddress!
                if yStride == w {
                    memcpy(dst, yData, ySize)
                } else {
                    for row in 0..<h { memcpy(dst + row * w, yData + row * yStride, w) }
                }
                let uvDst = dst + ySize
                for row in 0..<uvH {
                    let uRow = uData + row * uStride
                    let vRow = vData + row * vStride
                    let dstRow = uvDst + row * w
                    for col in 0..<uvW {
                        dstRow[col * 2] = uRow[col]
                        dstRow[col * 2 + 1] = vRow[col]
                    }
                }
                count = ySize + uvSize
            }
            return CachedFrame(nv12Data: nv12, pts: pts, width: w, height: h)
        }
    }

    private static func isDirectlyCacheablePixelBuffer(_ pixelBuffer: CVPixelBuffer) -> Bool {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        return fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || fmt == kCVPixelFormatType_32BGRA
    }

    // MARK: - Frame Conversion

    private func videoToolboxPixelBuffer(from frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        guard frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue,
              let cvBuf = frame.pointee.data.3 else {
            return nil
        }

        // takeUnretainedValue gives a managed Swift reference; ARC then
        // retains it on assignment/return and balances with a release when the
        // last owner drops it. Do not add passRetained here.
        return Unmanaged<CVPixelBuffer>.fromOpaque(cvBuf).takeUnretainedValue()
    }

    private func firstFrameToPixelBuffer(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        if let pixelBuffer = videoToolboxPixelBuffer(from: frame) {
            return pixelBuffer
        }

        return swscaleConvertFirstFrame(frame)
    }

    private func swscaleConvertFirstFrame(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let width = Int(frame.pointee.width)
        let height = Int(frame.pointee.height)
        guard width > 0, height > 0 else { return nil }

        let srcFmt = AVPixelFormat(rawValue: frame.pointee.format)
        guard let ctx = sws_getContext(
            Int32(width), Int32(height), srcFmt,
            Int32(width), Int32(height), AV_PIX_FMT_BGRA,
            Int32(SWS_BILINEAR.rawValue), nil, nil, nil
        ) else {
            return nil
        }
        defer { sws_freeContext(ctx) }

        let attrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(
            nil,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard let pb = pixelBuffer else { return nil }

        return copyFrameWithSwscale(frame, context: ctx, height: Int32(height), pixelBuffer: pb)
    }

    private func frameToPixelBuffer(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        // Check if HW decoded — frame contains CVPixelBuffer directly
        if let pixelBuffer = videoToolboxPixelBuffer(from: frame) {
            return pixelBuffer
        }

        // SW path: convert to BGRA via swscale
        return swscaleConvert(frame)
    }

    private var lastSwsFmt: AVPixelFormat = AV_PIX_FMT_NONE

    private func swscaleConvert(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let srcFmt = AVPixelFormat(rawValue: frame.pointee.format)

        // Recreate swsCtx if format changed or not yet created
        if swsCtx == nil || srcFmt != lastSwsFmt {
            if let old = swsCtx { sws_freeContext(old) }
            lastSwsFmt = srcFmt
            swsCtx = sws_getContext(
                frameWidth, frameHeight, srcFmt,
                frameWidth, frameHeight, AV_PIX_FMT_BGRA,
                Int32(SWS_BILINEAR.rawValue), nil, nil, nil
            )
        }

        guard let ctx = swsCtx else { return nil }

        var pixelBuffer: CVPixelBuffer?
        if let pool = pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        }
        if pixelBuffer == nil {
            CVPixelBufferCreate(nil, Int(frameWidth), Int(frameHeight),
                                kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        }
        guard let pb = pixelBuffer else { return nil }

        return copyFrameWithSwscale(frame, context: ctx, height: frameHeight, pixelBuffer: pb)
    }

    private func copyFrameWithSwscale(
        _ frame: UnsafeMutablePointer<AVFrame>,
        context ctx: UnsafeMutablePointer<SwsContext>,
        height: Int32,
        pixelBuffer pb: CVPixelBuffer
    ) -> CVPixelBuffer? {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let dstData = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let dstLinesize = Int32(CVPixelBufferGetBytesPerRow(pb))

        // Build source plane pointers from AVFrame
        var srcSlices: [UnsafePointer<UInt8>?] = [
            frame.pointee.data.0.map { UnsafePointer($0) },
            frame.pointee.data.1.map { UnsafePointer($0) },
            frame.pointee.data.2.map { UnsafePointer($0) },
            frame.pointee.data.3.map { UnsafePointer($0) }
        ]
        var srcStrides: [Int32] = [
            frame.pointee.linesize.0,
            frame.pointee.linesize.1,
            frame.pointee.linesize.2,
            frame.pointee.linesize.3
        ]

        // Build destination
        var dstSlice: UnsafeMutablePointer<UInt8>? = dstData.assumingMemoryBound(to: UInt8.self)
        var dstStride: Int32 = dstLinesize

        _ = srcSlices.withUnsafeMutableBufferPointer { srcBuf in
            srcStrides.withUnsafeMutableBufferPointer { strideBuf in
                withUnsafeMutablePointer(to: &dstSlice) { dstBuf in
                    withUnsafeMutablePointer(to: &dstStride) { dstStrideBuf in
                        sws_scale(ctx,
                                  srcBuf.baseAddress,
                                  strideBuf.baseAddress,
                                  0, height,
                                  dstBuf,
                                  dstStrideBuf)
                    }
                }
            }
        }

        return pb
    }

    private func createPixelBufferPool() {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(frameWidth),
            kCVPixelBufferHeightKey as String: Int(frameHeight),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pixelBufferPool)
    }

    // MARK: - Display Link

    private func startDisplayLink() {
        guard !isTearingDown else { return }
        displayLinkLock.lock()
        guard displayLink == nil, !displayLinkStartPending else {
            displayLinkLock.unlock()
            return
        }
        displayLinkGeneration &+= 1
        let generation = displayLinkGeneration
        displayLinkStartPending = true
        displayLinkLock.unlock()

        Task { @MainActor [weak self] in
            guard let self else { return }
            let driver = AppDisplayLinkDriver(
                label: "com.bada.VJDeck.player-display-link"
            ) { [weak self] target in
                self?.onDisplayLink(target: target)
            }
            guard self.installDisplayLink(driver, generation: generation) else {
                driver.stop()
                return
            }
            guard let screen = self.currentDisplayScreen() else {
                self.stopDisplayLink()
                return
            }
            driver.start(for: screen)
        }
    }

    private func stopDisplayLink() {
        displayLinkLock.lock()
        displayLinkGeneration &+= 1
        displayLinkStartPending = false
        let driver = displayLink
        displayLink = nil
        displayLinkLock.unlock()
        driver?.stop(waitForRender: true)
        presentPeekedFrame()
    }

    /// The deck's own view draws for the display link's vsync, and may show
    /// the frame due there before the display link presents it
    /// (`queuedFrame(for:marksShown:)`). If the display link then stops (pause)
    /// or the deck reaches its out point, that vsync is never presented and
    /// the view would step back to the frame before, so it is presented now.
    /// The position stays where the display link last reported it.
    private func presentPeekedFrame() {
        guard !isTearingDown, let frame = frameQueue.takePeeked() else { return }
        #if DEBUG
        delegate?.playerDidOutputPixelBuffer(frame.pixelBuffer, at: currentTime, source: frame.source, loadID: loadID)
        #else
        delegate?.playerDidOutputPixelBuffer(frame.pixelBuffer, at: currentTime, loadID: loadID)
        #endif
        recentFrameCache.add(frame)
    }

    private func installDisplayLink(
        _ driver: AppDisplayLinkDriver,
        generation: UInt64
    ) -> Bool {
        displayLinkLock.lock()
        defer { displayLinkLock.unlock() }
        guard displayLinkStartPending,
              displayLinkGeneration == generation,
              displayLink == nil else {
            return false
        }
        displayLinkStartPending = false
        displayLink = driver
        return true
    }

    func setPreferredDisplayID(_ displayID: CGDirectDisplayID?) {
        displayLinkLock.lock()
        preferredDisplayID = displayID
        let driver = displayLink
        displayLinkLock.unlock()

        guard let driver else { return }
        Task { @MainActor [weak self, weak driver] in
            guard let self, let driver else { return }
            self.rebindCurrentDisplay(driver: driver)
        }
    }

    @MainActor
    private func rebindCurrentDisplay(driver: AppDisplayLinkDriver) {
        displayLinkLock.lock()
        guard displayLink === driver else {
            displayLinkLock.unlock()
            return
        }
        let displayID = preferredDisplayID
        displayLinkLock.unlock()

        guard let screen = Self.displayScreen(for: displayID) ?? NSScreen.main
                ?? NSScreen.screens.first else { return }
        driver.rebind(to: screen)
    }

    @MainActor
    private func currentDisplayScreen() -> NSScreen? {
        displayLinkLock.lock()
        let displayID = preferredDisplayID
        displayLinkLock.unlock()
        return Self.displayScreen(for: displayID) ?? NSScreen.main ?? NSScreen.screens.first
    }

    @MainActor
    private static func displayScreen(for displayID: CGDirectDisplayID?) -> NSScreen? {
        guard let displayID else { return nil }
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                as? CGDirectDisplayID) == displayID
        }
    }

    /// Presents the frame for the vsync at `target` (`CACurrentMediaTime` seconds).
    private func onDisplayLink(target: CFTimeInterval) {
        guard !isSeekPreviewing else { return }

        if isReversing {
            // Reverse: use audio clock for timeline position, video frames for display
            var revPTS: Double
            if let audio = pcmAudio, audio.isPlaying {
                revPTS = audio.currentTime
                let start = playbackBounds.start
                if start > 0 && revPTS <= start {
                    // Hold reverse scrubbing at the in point.
                    audio.pause()
                    audio.seek(to: start)
                    revPTS = start
                }
                reverseCurrentPTS = revPTS
                seekOffset = revPTS
            } else {
                revPTS = reverseCurrentPTS
            }
            let frame = reverseFrameQueue.dequeue()
            if let frame, pcmAudio == nil {
                // Without audio the frames shown move the position.
                revPTS = max(playbackBounds.start, frame.pts)
                reverseCurrentPTS = revPTS
                moveClock(to: revPTS)
            }
            let time = CMTimeMakeWithSeconds(max(0, revPTS), preferredTimescale: 600)
            currentTime = time
            delegate?.playerDidUpdateTime(time, loadID: loadID)

            if let frame {
                #if DEBUG
                delegate?.playerDidOutputPixelBuffer(frame.pixelBuffer, at: time, source: frame.source, loadID: loadID)
                #else
                delegate?.playerDidOutputPixelBuffer(frame.pixelBuffer, at: time, loadID: loadID)
                #endif
            }
            return
        }

        let frameTime = framePlaybackTime(at: target)
        let playbackTime = frameTime.seconds
        let bounds = playbackBounds
        // Without looping the deck never plays past its out point, so the time
        // reported until the queued stop runs stays at it.
        let reportedTime = isLooping ? playbackTime : bounds.end.map { min(playbackTime, $0) } ?? playbackTime

        let time = CMTimeMakeWithSeconds(max(0, reportedTime), preferredTimescale: 600)
        currentTime = time
        delegate?.playerDidUpdateTime(time, loadID: loadID)

        // Forward playback
        // Stops once the audio has played to the end. The coming frame is
        // shown up to a refresh after the audio rendered so far, so stopping
        // by it would cut that audio off; until then the out point below
        // holds the last frame.
        if let end = bounds.end, !isLooping, currentPlaybackTime() >= end {
            // Views get no queued frame from now on; the deck's own may
            // already show the one due at this vsync.
            presentPeekedFrame()
            DispatchQueue.main.async { [weak self] in self?.stopIfPastOutPoint() }
            return
        }
        // Hold the last frame before the out point until the loop resets the clock.
        if let end = bounds.earlyEnd, playbackTime >= end {
            // The last frame before it is shown, if no vsync fell in its time:
            // views drawing for when their frames reach the screen got to it
            // first, and must not step back from it. No queued frame is shown
            // past the out point: later ones lie outside the range. A full
            // queue would keep the decoder from reaching the out point (after
            // the out point moves behind the clock, or a display stall lets the
            // clock pass it).
            if let last = frameQueue.dequeueUpTo(pts: Self.lastDue(before: end)) {
                #if DEBUG
                delegate?.playerDidOutputPixelBuffer(last.pixelBuffer, at: time, source: last.source, loadID: loadID)
                #else
                delegate?.playerDidOutputPixelBuffer(last.pixelBuffer, at: time, loadID: loadID)
                #endif
                recentFrameCache.add(last)
            }
            frameQueue.flush()
            return
        }
        // A silent loop's next pass before the decoder restarts it: the frame
        // comes from the cache. The queued frames end the pass that is ending
        // and would hold up the loop: at the file's end the decoder waits for
        // the queue to empty, and a full queue keeps it from an out point.
        // Checked again under the lock the decoder restarts the loop under: a
        // restart since the check above has queued the new pass. One under way
        // flushes the queue itself.
        if frameTime.pass > 0, playbackSeekLock.try() {
            if framePlaybackTime(at: target).pass > 0 {
                frameQueue.flush()
            }
            playbackSeekLock.unlock()
        }

        // A view drawing for before its vsync (a negative fine offset larger
        // than its delay to the screen, `PresentationLatency`) still finds its
        // frame queued: the display link takes frames that much later.
        let holdBack = min(0, PresentationLatency.fineOffset)
        var dequeueTime = playbackTime
        if holdBack < 0 {
            let heldBack = frameTimeAndPass(at: target + holdBack)
            // Held back across a loop's restart, that time is still in the
            // pass it ended, and the queue holds the next pass, which must not
            // be drained: views that far behind keep the last frame shown
            // until their time wraps too.
            if heldBack.pass < 0 { return }
            dequeueTime = heldBack.seconds
        }
        if let frame = frameQueue.dequeueUpTo(pts: dequeueTime) {
            if dequeueTime - frame.pts > stalePlaybackFrameTolerance {
                if !outputBidirectionalPlaybackFallback(near: dequeueTime, at: time) {
                    bidirectionalCache.updatePosition(dequeueTime)
                }
                return
            }

            let pb = frame.pixelBuffer
            #if DEBUG
            delegate?.playerDidOutputPixelBuffer(pb, at: time, source: frame.source, loadID: loadID)
            #else
            delegate?.playerDidOutputPixelBuffer(pb, at: time, loadID: loadID)
            #endif
            recentFrameCache.add(frame)
            bidirectionalCache.updatePosition(dequeueTime)
        } else {
            if let nextFrame = frameQueue.peek() {
                if nextFrame.pts - dequeueTime > stalePlaybackFrameTolerance {
                    _ = outputBidirectionalPlaybackFallback(near: dequeueTime, at: time)
                } else {
                    bidirectionalCache.updatePosition(dequeueTime)
                }
            } else {
                _ = outputBidirectionalPlaybackFallback(near: dequeueTime, at: time)
            }
        }

    }

    /// The frame the display link would take at `target`, left in the queue.
    /// The display link runs on the deck window's display, so a display whose
    /// vsync comes later (another monitor's phase, or a longer refresh) would
    /// show the frame picked for that earlier vsync: up to a refresh late, or
    /// more on a slower display. The deck's own view also asks for its vsync,
    /// which the display link may not have reached yet; it passes
    /// `marksShown`, so the frame is presented if the display link stops first.
    /// Nil whenever the display link would not show a queued frame (a stale
    /// one gives way to the frame caches); the caller then shows the last
    /// presented one. A silent loop's next pass before the decoder restarts
    /// it comes from the cache, as the display link shows it: it begins at
    /// every loop seam.
    ///
    /// `target` may be when the frame reaches the screen, later than its
    /// vsync (`PresentationLatency`), so a view can be ahead of the display
    /// link. It gets to an out point first and holds the last frame before
    /// it. It gets to a loop's next pass first, while the queue still holds
    /// the pass that is ending (with audio the decoder restarts the loop when
    /// the wrap is heard, `PCMAudioEngine.videoFrameTimeAndPass`): that frame
    /// comes from the cache, the frame due then, never a later one; without
    /// it, the pass's last frame holds rather than the display link's, which
    /// is older. A view behind its vsync asks the pass before after the
    /// restart, also from the cache. After a resume it holds the frame shown
    /// while paused until its time comes (`FrameQueue.hold`). Inside a frame
    /// the display link has taken, nil: that frame is the last presented one.
    func queuedFrame(for target: CFTimeInterval, marksShown: Bool = false) -> CVPixelBuffer? {
        queuedFrameChoice(for: target, marksShown: marksShown)?.buffer
    }

    private func queuedFrameChoice(for target: CFTimeInterval, marksShown: Bool) -> (buffer: CVPixelBuffer, pts: Double)? {
        // A time outside the queue's loop pass: the cached frame due then,
        // else `held`.
        var fromCache: (time: Double, oldest: Double, held: DecodedFrame?)?
        let queued: DecodedFrame? = {
            // Only while the display link runs: a pause holds the deck on its
            // last frame. Held across the read, since teardown stops the
            // display link before it releases `pcmAudio`.
            displayLinkLock.lock()
            defer { displayLinkLock.unlock() }
            guard displayLink != nil, !isTearingDown, !isSeekPreviewing, !isReversing else { return nil }
            let bounds = playbackBounds
            // The loop pass against the queue's: with audio the decoder
            // restarts a loop once its wrap is heard.
            let frameTime = frameTimeAndPass(at: target)
            let heardNow = currentPlaybackTime()
            if let end = bounds.end, !isLooping, heardNow >= end { return nil }
            // Never a frame from the out point on: the decoder queues none, but
            // the cache may prime one.
            let lastDue = bounds.earlyEnd.map { Self.lastDue(before: $0) } ?? .infinity
            let playbackTime = min(frameTime.seconds, lastDue)
            // Nothing before the in point is shown, nor a stale frame.
            let oldest = max(bounds.start - Self.timestampTolerance, playbackTime - stalePlaybackFrameTolerance)
            if frameTime.pass > 0 {
                // The next pass: without it cached, the pass that is ending
                // holds its last frame, the newest queued (the display link
                // may have taken it), rather than the display link's, older.
                let passEnd = frameQueue.peekUpTo(pts: lastDue) ?? frameQueue.lastTaken
                fromCache = (playbackTime, oldest, passEnd)
                return nil
            }
            if frameTime.pass < 0 {
                // The pass before, after the decoder restarted the loop: a
                // view behind its vsync (a negative fine offset).
                fromCache = (playbackTime, oldest, nil)
                return nil
            }
            if let held = frameQueue.held, playbackTime < held.pts - FrameQueue.dueTolerance { return held }
            // Stale by what is heard now, not by the time asked: a short queue
            // may not reach a view's lead, and gives its newest frame then.
            let staleFrom = min(max(heardNow, playbackTime - PresentationLatency.longestLead), playbackTime)
            if let frame = frameQueue.peekUpTo(pts: playbackTime, oldest: staleFrom - stalePlaybackFrameTolerance,
                                               marksShown: marksShown) {
                return frame
            }
            // Just emptied (a loop's restart or a seek) and not yet filled:
            // the display link's frame is from before.
            if frameQueue.isEmpty, frameQueue.lastTaken == nil {
                fromCache = (playbackTime, oldest, nil)
            }
            return nil
        }()
        // Outside the lock: a cached frame may be copied into a new buffer.
        if let fromCache {
            if let cached = cachedFrame(dueBy: fromCache.time, oldest: fromCache.oldest) { return cached }
            return fromCache.held.map { ($0.pixelBuffer, $0.pts) }
        }
        return queued.map { ($0.pixelBuffer, $0.pts) }
    }

    /// The latest time to ask the queue for a frame before `end`: a frame is
    /// due a little early (`FrameQueue.dueTolerance`), and one at `end` lies
    /// outside the range.
    private static func lastDue(before end: Double) -> Double {
        end - FrameQueue.dueTolerance - timestampTolerance
    }

    /// The cached frame due at `time`, display-ready. The same buffer while the
    /// same frame is asked for: views asking in turn share it, and the
    /// effects drawn from it.
    private func cachedFrame(dueBy time: Double, oldest: Double) -> (buffer: CVPixelBuffer, pts: Double)? {
        guard let due = bidirectionalCache.frame(dueBy: time, oldest: oldest) else { return nil }
        if let shown = cachedFrameLock.withLock({ cachedFrameShown }), shown.pts == due.pts { return (shown.buffer, due.pts) }
        guard let buffer = bidirectionalCache.displayPixelBuffer(for: due) else { return nil }
        cachedFrameLock.withLock { cachedFrameShown = (due.pts, buffer) }
        return (buffer, due.pts)
    }

    #if VJDECK_TESTING
    /// Drive presentation at the real playback clock without a display device.
    func presentFrameForTesting(at target: CFTimeInterval = CACurrentMediaTime()) {
        onDisplayLink(target: target)
    }
    func playbackTimeForTesting() -> Double { currentPlaybackTime() }
    func showsNextPassForTesting(at target: CFTimeInterval) -> Bool { framePlaybackTime(at: target).pass > 0 }
    /// The video frame time at `target` and its loop pass against the queue's.
    func frameTimeAndPassForTesting(at target: CFTimeInterval) -> (seconds: Double, pass: Int) {
        frameTimeAndPass(at: target)
    }
    var hasDisplayLinkForTesting: Bool { displayLinkLock.withLock { displayLink != nil } }
    /// Empties the decoded frame cache, as eviction does far from the playback position.
    func flushFrameCacheForTesting() { bidirectionalCache.flush() }
    /// The time of the frame `queuedFrame(for:marksShown:)` gives.
    func queuedFramePTSForTesting(for target: CFTimeInterval, marksShown: Bool = false) -> Double? {
        queuedFrameChoice(for: target, marksShown: marksShown)?.pts
    }
    /// The time of the frame the display link took last.
    var lastTakenPTSForTesting: Double? { frameQueue.lastTaken?.pts }
    /// The time of the frame presented when the deck paused.
    var shownWhilePausedPTSForTesting: Double? { stateLock.withLock { shownWhilePaused?.frame.pts } }
    #endif

    /// The playback time of the video frame shown at `target`. The audio clock
    /// moves once per render callback (11.6 ms at 512 frames), so a frame picked
    /// from it lands a callback early or late against the display's steady
    /// 16.7 ms: 60 fps video skipped about one frame in ten and 30 fps held
    /// frames for one or three refreshes instead of two. Carried on to the
    /// vsync, it moves by the same amount every refresh. Without audio the
    /// clock is read at the vsync too, not when the display link calls: that
    /// comes about a refresh earlier, at a time that moves with scheduling.
    ///
    /// `pass`, without audio, against the decoder's loop pass (with audio,
    /// `frameTimeAndPass(at:)`). A loop without audio restarts once the
    /// decoder sees its clock past the out point, a few milliseconds after it
    /// gets there, and a vsync up to a refresh ahead gets there first: 1. Its
    /// time is then in the next pass, no further in than a restart now would
    /// put it, and the frames still queued are the end of the pass that is
    /// ending. A time before the restart, for a view behind its vsync, is in
    /// the pass it ended, or an earlier one of a short loop, and the queue
    /// holds the next one: −1.
    private func framePlaybackTime(at target: CFTimeInterval) -> (seconds: Double, pass: Int) {
        if let audio = pcmAudio {
            return (audio.videoFrameTime(at: target), 0)
        }
        let clock = wallClock
        if let before = clock.timeInPassBefore(at: target) { return (before, -1) }
        let time = clock.time(at: target)
        let bounds = playbackBounds
        guard clock.isPlaying, let end = bounds.end, end > bounds.start, time >= end, isLooping else {
            return (time, 0)
        }
        let intoNextPass = max(0, min(time - end, (target - CACurrentMediaTime()) * clock.rate))
        return (bounds.start + intoNextPass.truncatingRemainder(dividingBy: end - bounds.start), 1)
    }

    /// The video frame time at `target` and its loop pass against the
    /// queue's, with audio too: its decoder restarts a loop once the wrap is
    /// heard (`PCMAudioEngine.videoFrameTimeAndPass`).
    private func frameTimeAndPass(at target: CFTimeInterval) -> (seconds: Double, pass: Int) {
        if let audio = pcmAudio { return audio.videoFrameTimeAndPass(at: target) }
        return framePlaybackTime(at: target)
    }

    /// The display link keeps ticking while the main thread is busy, so several of
    /// these can be queued behind other main-thread work. Each checks again: a hot
    /// cue, seek, loop or stop handled in between must not be undone.
    private func stopIfPastOutPoint() {
        // A pause handled in between holds its position; a scrub in progress
        // decides again once it ends, as the display link does.
        guard state == .playing, !isSeekPreviewing else { return }
        if !isLooping, let end = playbackBounds.end, currentPlaybackTime() >= end {
            stop()
        } else {
            resumeDecodingIfEnded()
        }
    }

    private func currentPlaybackTime() -> Double {
        // Audio is ALWAYS the master clock
        if let audio = pcmAudio {
            return audio.currentTime
        }
        // Fallback only when no audio loaded at all
        return wallClock.time(at: CACurrentMediaTime())
    }

    /// The playback clock without audio: the time played since the last
    /// play, seek, rate change or loop, at the rate.
    private struct WallClock {
        /// A clock running from `start`, since it jumped at `jumpedAt` (a
        /// loop's restart if `restartedLoop`), until a restart of the loop
        /// from `loopStart` to `loopEnd` ended it.
        struct Pass {
            let offset: Double
            let start: CFTimeInterval
            let rate: Double
            let jumpedAt: CFTimeInterval
            let restartedLoop: Bool
            let loopStart: Double
            let loopEnd: Double?
        }

        let offset: Double
        let start: CFTimeInterval
        let paused: Double
        let rate: Double
        let isPlaying: Bool
        /// When the time last jumped (`restartClock`), and the clock of the
        /// loop pass the jump ended, if it was a loop's restart.
        let jumpedAt: CFTimeInterval
        let passBefore: Pass?

        /// The playback time at `time` (`CACurrentMediaTime` seconds). Before
        /// the last jump, the time it jumped to: as the audio clock holds a
        /// play's or a seek's position until it is heard, nothing from before
        /// it is shown, at a time before the in point or one never played.
        func time(at time: CFTimeInterval) -> Double {
            isPlaying ? offset + (max(time, jumpedAt) - start) * rate : offset + paused
        }

        /// The time at `time`, before a loop's restart, in the pass it ended.
        /// Before that pass began, the time it jumped to, as `time(at:)`; but
        /// a loop's restart began it: an earlier pass of a loop shorter than
        /// the time back. Wrapped into the loop as that restart left it, as is
        /// a time past its end until the decoder restarted it, shown then as
        /// the next pass.
        func timeInPassBefore(at time: CFTimeInterval) -> Double? {
            guard isPlaying, time < jumpedAt, let pass = passBefore else { return nil }
            let from = pass.restartedLoop ? time : max(time, pass.jumpedAt)
            let before = pass.offset + (from - pass.start) * pass.rate
            guard let end = pass.loopEnd, end > pass.loopStart, before < pass.loopStart || before >= end else {
                return before
            }
            let length = end - pass.loopStart
            let into = (before - pass.loopStart).truncatingRemainder(dividingBy: length)
            return pass.loopStart + (into < 0 ? into + length : into)
        }
    }

    /// The state is read first: play and pause write the clock before the
    /// state, so a change in between still gives a consistent time.
    private var wallClock: WallClock {
        let isPlaying = state == .playing
        stateLock.lock()
        let offset = _seekOffset
        let start = _startTime
        let paused = _pausedTime
        let rate = _currentRate
        let jumpedAt = _clockJumpedAt
        let passBefore = _passBeforeJump
        stateLock.unlock()
        return WallClock(offset: offset, start: start, paused: paused, rate: Double(rate), isPlaying: isPlaying,
                         jumpedAt: jumpedAt, passBefore: passBefore)
    }

    // MARK: - Keyframe Index

    private func startKeyframeIndexing(url: URL) {
        let generation = resetKeyframeIndexForNewTask()
        let task = Task.detached(priority: .utility) { [weak self, url, generation] in
            do {
                let keyframes = try Self.scanKeyframeIndex(url: url)
                try Task.checkCancellation()
                self?.completeKeyframeIndex(keyframes, generation: generation)
            } catch is CancellationError {
                return
            } catch {
                self?.failKeyframeIndex(generation: generation)
                print("[FFmpegLib] Keyframe index failed: \(error)")
            }
        }

        keyframeIndexLock.lock()
        if keyframeIndexGeneration == generation {
            keyframeIndexTask = task
        } else {
            task.cancel()
        }
        keyframeIndexLock.unlock()
    }

    private func resetKeyframeIndexForNewTask() -> Int {
        keyframeIndexLock.lock()
        let oldTask = keyframeIndexTask
        keyframeIndexTask = nil
        keyframeIndexGeneration += 1
        keyframePTS.removeAll()
        let generation = keyframeIndexGeneration
        keyframeIndexLock.unlock()

        oldTask?.cancel()
        return generation
    }

    private func cancelKeyframeIndexing() {
        keyframeIndexLock.lock()
        let oldTask = keyframeIndexTask
        keyframeIndexTask = nil
        keyframeIndexGeneration += 1
        keyframePTS.removeAll()
        keyframeIndexLock.unlock()

        oldTask?.cancel()
    }

    private func completeKeyframeIndex(_ keyframes: [Double], generation: Int) {
        keyframeIndexLock.lock()
        guard keyframeIndexGeneration == generation else {
            keyframeIndexLock.unlock()
            return
        }
        keyframePTS = keyframes
        keyframeIndexTask = nil
        keyframeIndexLock.unlock()

        print("[FFmpegLib] Keyframe index: \(keyframes.count) keyframes")
    }

    private func failKeyframeIndex(generation: Int) {
        keyframeIndexLock.lock()
        if keyframeIndexGeneration == generation {
            keyframeIndexTask = nil
            keyframePTS.removeAll()
        }
        keyframeIndexLock.unlock()
    }

    private static func scanKeyframeIndex(url: URL) throws -> [Double] {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?

        var ret = avformat_open_input(&fmtCtx, url.path, nil, nil)
        guard ret == 0, let openedFmtCtx = fmtCtx else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("keyframe avformat_open_input failed: \(ret)")
        }
        defer { avformat_close_input(&fmtCtx) }

        ret = avformat_find_stream_info(openedFmtCtx, nil)
        guard ret >= 0 else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("keyframe avformat_find_stream_info failed: \(ret)")
        }

        let streamIdx = av_find_best_stream(openedFmtCtx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard streamIdx >= 0 else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("keyframe video stream not found")
        }

        let stream = openedFmtCtx.pointee.streams[Int(streamIdx)]!
        let timeBase = stream.pointee.time_base
        let timelineStartSeconds = Self.timelineStart(in: openedFmtCtx)

        var keyframes: [Double] = []
        var pkt = av_packet_alloc()
        defer { av_packet_free(&pkt) }
        guard let packet = pkt else { return keyframes }

        // Scan all video packets for keyframes
        while av_read_frame(openedFmtCtx, packet) >= 0 {
            if Task.isCancelled {
                av_packet_unref(packet)
                throw CancellationError()
            }

            if packet.pointee.stream_index == streamIdx,
               packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                let rawPTS = packet.pointee.pts != Self.noPTS ? packet.pointee.pts : packet.pointee.dts
                if rawPTS != Self.noPTS {
                    let pts = Self.correctedTimestamp(Double(rawPTS) * av_q2d(timeBase) - timelineStartSeconds)
                    if pts.isFinite && pts >= 0 {
                        keyframes.append(pts)
                    }
                }
            }
            av_packet_unref(packet)
        }

        return keyframes.sorted()
    }

    /// Find the keyframe PTS just before the given time
    private func previousKeyframePTS(before time: Double) -> Double? {
        keyframeIndexLock.lock()
        defer { keyframeIndexLock.unlock() }

        guard !keyframePTS.isEmpty else {
            let fallbackStep = max(0.5, min(2.0, 60.0 / max(1.0, fpsValue)))
            let fallbackPTS = time - fallbackStep
            return fallbackPTS > 0.01 ? max(0, fallbackPTS) : nil
        }

        // Binary search for largest keyframe PTS < time
        var lo = 0, hi = keyframePTS.count - 1
        var result: Double?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if keyframePTS[mid] < time - 0.01 {
                result = keyframePTS[mid]
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return result
    }

    // MARK: - Reverse Playback

    func stopReverse() {
        guard !isTearingDown else { return }
        guard stopDecodeThread() else { return }
        isReversing = false
        reverseFrameQueue.flush()
    }

    /// Background thread loop for reverse playback.
    /// Decodes GOPs in reverse and enqueues frames for display link.
    private func reverseDecodeLoop() {
        var currentTarget = reverseCurrentPTS

        var pkt: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        var frm: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frm)
        }
        guard let packet = pkt, let frame = frm else { return }

        let start = playbackBounds.start
        while !decodeShouldStop && currentTarget > start + 0.01 {
            guard let prevKF = previousKeyframePTS(before: currentTarget) else { break }

            // Decode GOP forward from keyframe, collect frames up to currentTarget
            seekLibav(to: prevKF)

            var gopFrames: [DecodedFrame] = []
            let maxFrames = 60

            decodeGOP: while gopFrames.count < maxFrames && !decodeShouldStop {
                libavLock.lock()
                guard let fmtCtx = formatCtx, let cdcCtx = codecCtx else {
                    libavLock.unlock()
                    break
                }

                let readRet = av_read_frame(fmtCtx, packet)
                if readRet < 0 { libavLock.unlock(); break }

                if packet.pointee.stream_index != videoStreamIdx {
                    av_packet_unref(packet)
                    libavLock.unlock()
                    continue
                }

                avcodec_send_packet(cdcCtx, packet)
                av_packet_unref(packet)

                while !decodeShouldStop {
                    let recvRet = avcodec_receive_frame(cdcCtx, frame)
                    if recvRet < 0 { break }

                    var rawPTS = frame.pointee.pts
                    if rawPTS == Self.noPTS {
                        rawPTS = frame.pointee.best_effort_timestamp
                    }
                    let pts = Self.correctedTimestamp(Double(rawPTS) * av_q2d(videoTimeBase) - timelineStartSeconds)

                    if pts >= currentTarget {
                        av_frame_unref(frame)
                        libavLock.unlock()
                        break decodeGOP
                    }
                    // Frames before the in point are outside the playable section.
                    if pts < start - Self.timestampTolerance {
                        av_frame_unref(frame)
                        continue
                    }

                    // Capture to bidirectional cache
                    if let cached = captureFrameForCache(frame, pts: pts) {
                        bidirectionalCache.insert(cached)
                    }

                    if let pb = frameToPixelBuffer(frame) {
                        #if DEBUG
                        gopFrames.append(DecodedFrame(pixelBuffer: pb, pts: pts, source: .reverseQueue))
                        #else
                        gopFrames.append(DecodedFrame(pixelBuffer: pb, pts: pts))
                        #endif
                    }
                    av_frame_unref(frame)
                }
                libavLock.unlock()
            }

            if decodeShouldStop { break }

            // Enqueue in reverse order, paced by frame rate
            let frameDuration = 1.0 / fpsValue
            for reversedFrame in gopFrames.reversed() {
                if decodeShouldStop { break }

                while !decodeShouldStop && !reverseFrameQueue.enqueue(reversedFrame) {
                    Thread.sleep(forTimeInterval: 0.005)
                }

                Thread.sleep(forTimeInterval: frameDuration)
            }

            currentTarget = prevKF
        }
    }
}
