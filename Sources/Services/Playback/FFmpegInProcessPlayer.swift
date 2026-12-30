import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics
import AVFoundation
import AppKit

/// In-process video player using libavcodec directly.
/// Replaces FFmpegPipePlayer — no subprocess, instant seek, frame-accurate PTS.
final class FFmpegInProcessPlayer: @unchecked Sendable {
    weak var delegate: VideoPlayerServiceDelegate?
    let loadID: Int
    private let settingsSnapshot: AppSettingsSnapshot

    private var displayLink: AppDisplayLinkDriver?
    private var displayLinkStartPending = false
    private var displayLinkGeneration: UInt64 = 0
    private var preferredDisplayID: CGDirectDisplayID?
    private let displayLinkLock = NSLock()
    private let sound: PlayerSound
    /// The deck's sound, once playback runs on its clock (`joinSound`).
    var pcmAudio: PCMAudioEngine? { sound.engine }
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
        if let end = playbackBounds.end, currentPlaybackTime() >= end - LibavTime.tolerance {
            stop()
        } else {
            pause()
        }
        play()
    }

    // libav state
    private var formatCtx: UnsafeMutablePointer<AVFormatContext>?
    private var decoder: VideoDecoder?
    /// For the pictures of `decoder`. Under `libavLock`.
    private var frameConverter: SoftwareFrameConverter?
    private var decoderNeedsDrain = false  // protected by libavLock
    /// Negative for a file that is only a sound. It has no decoder either.
    private var videoStreamIdx: Int32 = -1
    /// A song without a cover: it plays with no picture. Set while opening, before any thread runs.
    private var isSoundOnly = false
    private var videoTimeBase: AVRational = AVRational(num: 1, den: 1)
    private var timelineStartSeconds: Double = 0
    private(set) var fpsValue: Double = 30.0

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
    #if VJDECK_TESTING
    var makeOfflineAudioEngineForTesting: ((DeckPCM) -> PCMAudioEngine)? {
        get { sound.makeOfflineEngineForTesting }
        set { sound.makeOfflineEngineForTesting = newValue }
    }
    /// Holds the load once the sound is ready, before it joins the video.
    var audioReadyGateForTesting: ((URL) async -> Void)?
    /// Holds the load before the deck hears of its sound.
    var soundExtractedGateForTesting: (() async -> Void)?
    private var completedLoopsForTesting = 0
    var completedLoopCountForTesting: Int { stateLock.withLock { completedLoopsForTesting } }
    var audioURLForTesting: URL? { sound.audioURLForTesting }
    var waitingAudioForTesting: PCMAudioEngine? { sound.waitingEngine }
    private var workerThreadStartsForTesting = 0
    var workerThreadStartCountForTesting: Int { stateLock.withLock { workerThreadStartsForTesting } + timelinePreview.threadStartsForTesting }
    var isDecodeThreadActiveForTesting: Bool { isDecodeThreadActive }
    private var preDecodedFramesForTesting = 0
    /// The frames decoded ahead, cached or not.
    var preDecodedFrameCountForTesting: Int { stateLock.withLock { preDecodedFramesForTesting } }
    private var preDecodeRestsForTesting: PreDecodeTarget?
    /// Whether decoding ahead has filled the cache for how things are now.
    var isPreDecodingAtRestForTesting: Bool {
        let target = preDecodeTarget
        return target != nil && stateLock.withLock { preDecodeRestsForTesting } == target
    }
    #endif
    private let scrubRefinementQueue = DispatchQueue(label: "com.bada.VJDeck.scrub-refinement", qos: .userInitiated)

    // Reverse playback
    private let keyframeIndex = KeyframeIndex()
    private var reverseFrameQueue = FrameQueue(capacity: 60)
    private(set) var isReversing: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isReversing }
        set { stateLock.lock(); _isReversing = newValue; stateLock.unlock() }
    }
    private var reverseCurrentPTS: Double {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _reverseCurrentPTS }
        set { stateLock.lock(); _reverseCurrentPTS = newValue; stateLock.unlock() }
    }
    var currentRate: Float { clock.rate }

    // Frame queue + decode thread (resized on video load based on memory budget)
    private let frameQueue = FrameQueue(capacity: 30)
    private let recentFrameCache = RecentFrameCache(capacity: 30)
    let bidirectionalCache = BidirectionalFrameCache()
    private let timelinePreview: TimelinePreview
    private var decodeThread: Thread?
    private var _decodeShouldStop = false
    private var decodeStoppedSemaphore: DispatchSemaphore?

    /// Protects decoder/formatCtx access between decode thread and main thread
    private let libavLock = NSRecursiveLock()

    /// Protects shared playback state accessed from display link, decode, and main threads
    private let stateLock = NSLock()
    // Serializes EOF resets with the clock/audio update that begins a playing seek.
    private let playbackSeekLock = NSLock()

    /// Serializes decode thread start/stop so each thread generation is joined once.
    private let decodeLifecycleLock = NSLock()
    /// Set by cleanup() before joining worker threads so a concurrent caller
    /// (UI scrub/pause/reverse on the main thread) cannot restart a worker
    /// whose libav contexts are about to be freed. Guarded by stateLock.
    private var _isTearingDown = false
    private var isTearingDown: Bool { stateLock.withLock { _isTearingDown } }
    private static let threadStopTimeout: DispatchTimeInterval = .milliseconds(500)
    private static let cleanupThreadStopTimeout: DispatchTimeInterval = .seconds(2)
    private static let decodePrerollTolerance = 0.05

    private let clock = WallClock()
    private var _isSeekPreviewing = false
    private var _pendingDecodeSeekTarget: Double?
    private var _decodeSeekGeneration: UInt64 = 0
    private var _scrubRefinementGeneration: UInt64 = 0
    private var preparedScrubPlayback: PreparedScrubPlayback?  // protected by stateLock
    private var _isReversing = false
    private var _reverseCurrentPTS: Double = 0
    private var _playbackRange: PlaybackRange?
    private var _playbackBounds = PlaybackBounds()
    private let playbackBoundsUpdateLock = NSLock()

    // Thread-safe accessors
    private var decodeShouldStop: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _decodeShouldStop }
        set { stateLock.lock(); _decodeShouldStop = newValue; stateLock.unlock() }
    }
    private var isSeekPreviewing: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isSeekPreviewing }
        set { stateLock.lock(); _isSeekPreviewing = newValue; stateLock.unlock() }
    }

    /// Thread-safe copy of the clock's offset for decode thread to read
    private var _decodeSkipPTS: Double = 0
    private var decodeSkipPTS: Double {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _decodeSkipPTS }
        set { stateLock.lock(); _decodeSkipPTS = newValue; stateLock.unlock() }
    }


    /// `outputDevice` is where the deck plays to; nil follows Settings.
    init(loadID: Int, settingsSnapshot: AppSettingsSnapshot, outputDevice: AudioDeviceSelection? = nil) {
        self.loadID = loadID
        self.settingsSnapshot = settingsSnapshot
        sound = PlayerSound(outputDevice: outputDevice ?? settingsSnapshot.selectedOutputDevice,
                            normalize: settingsSnapshot.normalizeAudio, masterTempo: settingsSnapshot.masterTempo)
        timelinePreview = TimelinePreview(budgetMB: settingsSnapshot.timelinePreviewCacheMB)
    }

    func setFrameCacheBudget(_ budgetMB: Int) {
        applyCacheBudget(budgetMB: budgetMB)
    }

    func setTimelinePreviewCacheBudget(_ budgetMB: Int) {
        guard timelinePreview.setBudget(budgetMB) else { return }
        if let durationSec = boundedDurationSeconds {
            timelinePreview.configure(width: Int(frameWidth), height: Int(frameHeight), durationSec: durationSec)
        }
        if let sourceURL, !isSoundOnly {
            timelinePreview.start(url: sourceURL)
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

    deinit {
        // The preview's thread uses only what `TimelinePreview` holds, so it can end after the player.
        cleanup(previewStopTimeout: .seconds(0))
    }

    func cleanup() {
        cleanup(previewStopTimeout: Self.cleanupThreadStopTimeout)
    }

    private func cleanup(previewStopTimeout: DispatchTimeInterval) {
        stateLock.lock()
        _isTearingDown = true
        stateLock.unlock()
        timelinePreview.isClosed = true
        sound.isClosed = true
        cancelScrubRefinement()
        keyframeIndex.cancel()
        stopDisplayLink()
        pcmAudio?.stop()
        let decodeStopped = stopDecodeThread(timeout: Self.cleanupThreadStopTimeout)
        let preDecodeStopped = stopPreDecodeThread(timeout: Self.cleanupThreadStopTimeout)
        let timelinePreviewStopped = timelinePreview.stop(timeout: previewStopTimeout)
        frameQueue.flush()
        recentFrameCache.flush()
        bidirectionalCache.flush()
        // The next file's frames have the same times.
        cachedFrameLock.withLock { cachedFrameShown = nil }
        timelinePreview.flush()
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
        sound.release()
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
        timelinePreview.isClosed = false
        sound.isClosed = false
        state = .loading
        sourceURL = url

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
        let feed = PlayerSound.Feed()
        if !hasSoundTrack { feed.end() }
        // A load that ends early cancels these and waits for them.
        async let soundURL = hasSoundTrack ? await sound.extract(from: url, estimatedDuration: estimatedDuration, into: feed) : nil
        async let startedEngine = hasSoundTrack ? await sound.startEngine() : nil

        // Only a file that does not say how long it is waits for its sound here.
        var durationSec = videoDurationSeconds()
        if durationSec == nil {
            let soundDuration = await soundURL == nil ? nil : feed.duration
            durationSec = Self.validDurationSeconds(soundDuration)
            // The stream of a sound alone has the guessed length, which says nothing if none was decoded.
            if durationSec == nil, !isSoundOnly { durationSec = otherStreamDurationSeconds() }
            try Task.checkCancellation()
        }
        self.duration = CMTimeMakeWithSeconds(durationSec ?? 0, preferredTimescale: 600)
        // Without a length it would loop without a pause.
        if isSoundOnly, boundedDurationSeconds == nil {
            closeLibav()
            throw FFmpegDecoder.DecoderError.transcodeFailed("No sound in the file")
        }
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
        timelinePreview.configure(width: Int(frameWidth), height: Int(frameHeight), durationSec: durationSec ?? 0)

        clock.restart(at: 0)
        decodeSkipPTS = 0
        currentTime = .zero

        state = .paused
        videoReady()
        delegate?.playerDidLoadVideo(item, firstFrame: firstFrame, saved: saved, loadID: loadID)
        if !isSoundOnly {
            keyframeIndex.start(url: url)
            timelinePreview.start(url: url)
        }
        async let scrubbingReady: Void = isSoundOnly ? () : await preparePreDecoding(url: url)

        // A long file's sound starts with the part that is decoded.
        await feed.waitUntilItCanStart()
        var engine = await startedEngine
        let startsEarly = feed.isDecoding
        if startsEarly {
            try Task.checkCancellation()
            engine = sound.give(feed, to: engine, savedPeak: saved?.soundPeak)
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
            engine = sound.give(feed, to: engine, savedPeak: nil)
            #if VJDECK_TESTING
            if let audioReadyGateForTesting {
                if let engine { sound.hold(engine) }
                await audioReadyGateForTesting(audioURL)
                try Task.checkCancellation()
            }
            #endif
            if let engine { await startSound(engine) }
        }
        if feed.levelPeak != saved?.soundPeak { WaveformCache.saveSoundPeak(feed.levelPeak, for: url) }
    }

    // MARK: - Sound

    private func startSound(_ engine: PCMAudioEngine) async {
        sound.hold(engine)
        await MainActor.run {
            guard !Task.isCancelled else { return }
            delegate?.playerWillStartSound(loadID: loadID)
            joinSound(engine)
        }
    }

    /// Moves playback from the video's own clock to the sound's, which then
    /// leads as it does for a file whose sound was there from the start. A
    /// playing video goes on unchanged and the sound comes in where it is.
    /// Waits while something else holds the position, and for an output that
    /// has not started: the video plays on without it. Main thread, where all
    /// that controls playback runs.
    private func joinSound(_ audio: PCMAudioEngine, isRetry: Bool = false) {
        guard !isTearingDown, sound.waitingEngine === audio else { return }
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
            sound.applySettings(to: audio)
            audio.setRate(clock.rate)
            applyBounds(playbackBounds, to: audio)
            let reading = clockReading
            if reading.isPlaying {
                audio.join(at: reading.offset, time: reading.start, notBefore: reading.jumpedAt)
            } else {
                let position = reading.time(at: 0)
                audio.seek(to: position)
                // Resuming still holds the frame shown while paused.
                stateLock.withLock {
                    if shownWhilePaused?.position == position { shownWhilePaused?.position = audio.currentTime }
                }
            }
            sound.join(audio)
        }
    }

    func setOutputDevice(_ deviceID: AudioDeviceID?, onlyIfNeeded: Bool) {
        sound.setOutputDevice(deviceID, onlyIfNeeded: onlyIfNeeded)
    }

    /// The file's first frame, or the one a paused seek to `seconds` shows,
    /// from the main decoder: opening the file again for it would take as long
    /// as opening it did. Nothing else uses the decoder yet, and whatever does
    /// later seeks first.
    private func decodeFirstFrame(at seconds: Double) -> CVPixelBuffer? {
        libavLock.lock()
        defer { libavLock.unlock() }
        guard let formatCtx, let decoder else { return nil }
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
            decoder.send(packet)
            while decoder.receive(frame) {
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
        clock.restart(at: playbackPosition)
        isSeekPreviewing = false
        state = .playing
        startDecodeThread()
        startDisplayLink()
    }

    func pause() {
        guard state == .playing else { return }
        clock.pause()
        state = .paused
        isSeekPreviewing = false
        pcmAudio?.pause()
        stopDisplayLink()
        stateLock.withLock { playbackEnds += 1 }
        // Stopping the decoder empties the queue.
        let shown = frameQueue.lastTaken
        let position = currentPlaybackTime()
        // Decoding ahead goes on from here, not from where playback started.
        clock.move(to: position)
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
        clock.restart(at: start)
        isSeekPreviewing = false
        state = .stopped
        pcmAudio?.stop()
        if start > 0 { pcmAudio?.seek(to: start) }
        stopDisplayLink()
        stateLock.withLock { playbackEnds += 1 }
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
        clock.move(to: target)
        currentTime = CMTimeMakeWithSeconds(target, preferredTimescale: 600)
        delegate?.playerDidUpdateTime(currentTime, loadID: loadID)
        outputCachedFrame(near: target, at: currentTime)
    }

    /// Called when scratch ends — full seek to sync all state (clock, decodeSkipPTS, etc.)
    func finalizeScratchPosition() {
        guard !isTearingDown else { return }
        guard seek(toSeconds: clock.offset) else { return }
        guard !isDecodeThreadActive, !isSoundOnly else { return }

        // If seek didn't produce a visible frame (VP9 edge case after reverse),
        // briefly play to capture one frame then stop.
        if !lastSeekProducedFrame {
            frameQueue.flush()
            seekLibav(to: clock.offset)
            decodeSkipPTS = clock.offset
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

        clock.restart(at: target)
        decodeSkipPTS = target

        currentTime = CMTimeMakeWithSeconds(clock.offset, preferredTimescale: 600)
        delegate?.playerDidUpdateTime(currentTime, loadID: loadID)
        pcmAudio?.seek(to: clock.offset)

        lastSeekProducedFrame = false
        if !wasPlaying {
            // DESIGN: Paused scrubbing intentionally favors immediate, approximate feedback.
            // Keep the requested playback time, but show the nearest pre-cached sample
            // (earlier or later within tolerance); on a miss, show the first decoded frame.
            // This is not a frame-accuracy bug. Do not add exact-frame/interval checks
            // or decode up to the target in this path. Only mini-bar release may request
            // separate background refinement of the image, without delaying this seek.
            lastSeekProducedFrame = outputCachedFrame(near: clock.offset, at: currentTime)
            if lastSeekProducedFrame {
                frameQueue.flush()
                seekLibav(to: clock.offset)
                return true
            }
        } else {
            bidirectionalCache.updatePosition(clock.offset)
        }

        frameQueue.flush()
        seekLibav(to: clock.offset)

        if wasPlaying {
            let primedUntil = primeFrameQueueFromCache(startingAt: clock.offset)
            setDecodeSkipPTS(target: clock.offset, primedUntil: primedUntil)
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

    /// Jumps while playing, to be at `seconds` at `time` (`CACurrentMediaTime` seconds) and to go on
    /// from there at once: the sound comes in where that has got to by the time it is heard, so the
    /// output's latency does not hold a beat up. False where that cannot be; nothing has moved then.
    func seek(toSeconds seconds: Double, at time: CFTimeInterval) -> Bool {
        guard !isTearingDown, state == .playing, !isReversing, !isScratching else { return false }
        cancelScrubRefinement()
        return seekWhilePlaying(to: clampedPlaybackSeconds(seconds), at: time)
    }

    /// Moves the sound for a jump. With a `time` it plays on from there at once (see
    /// `seek(toSeconds:at:)`), but not while the output is being switched, which `join` cannot follow.
    private func moveSound(to seconds: Double, at time: CFTimeInterval?) {
        guard let pcmAudio else { return }
        if let time, pcmAudio.canJoin {
            pcmAudio.join(at: seconds, time: time, notBefore: time)
        } else {
            pcmAudio.seek(to: seconds)
            if time != nil { pcmAudio.play() }
        }
    }

    @discardableResult
    private func seekWhilePlaying(to target: Double, at time: CFTimeInterval? = nil) -> Bool {
        playbackSeekLock.lock()
        invalidateDecodeSeekForPreview()
        clock.restart(at: target)
        decodeSkipPTS = target
        moveSound(to: target, at: time)
        playbackSeekLock.unlock()

        currentTime = CMTimeMakeWithSeconds(target, preferredTimescale: 600)
        delegate?.playerDidUpdateTime(currentTime, loadID: loadID)

        lastSeekProducedFrame = outputCachedFrame(near: target, at: currentTime)

        if isDecodeThreadActive {
            requestDecodeThreadSeek(to: target)
            if time == nil { pcmAudio?.play() }
            startDisplayLink()
            return true
        }

        frameQueue.flush()
        seekLibav(to: target)
        let primedUntil = primeFrameQueueFromCache(startingAt: target)
        setDecodeSkipPTS(target: target, primedUntil: primedUntil)
        isSeekPreviewing = false
        if time == nil { pcmAudio?.play() }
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
              formatCtx != nil, let decoder else { return }

        // Read packets until we decode a video frame
        // Some codecs (VP9) need multiple packets before producing a frame
        for _ in 0..<500 {
            let readRet = av_read_frame(formatCtx, packet)
            if readRet < 0 { break }

            if packet.pointee.stream_index != videoStreamIdx {
                av_packet_unref(packet)
                continue
            }

            decoder.send(packet)
            av_packet_unref(packet)

            // Drain all available frames from decoder
            while true {
                guard decoder.receive(frame) else { break }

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
                    seekLibav(to: clock.offset)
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
            clock.restart(at: pos, rate: rate)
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
            // A paused deck stops here: going on forwards, as from the slow
            // nudge to the fast one, is up to `play`.
            let isPlaying = state == .playing
            if !isPlaying {
                pcmAudio?.pause()
                stopDisplayLink()
            }
            isReversing = false
            reverseFrameQueue.flush()
            let currentPos = reverseCurrentPTS
            clock.restart(at: currentPos, rate: rate)

            frameQueue.flush()
            decodeSkipPTS = currentPos
            seekLibav(to: currentPos)
            pcmAudio?.seek(to: currentPos)
            pcmAudio?.setRate(rate)

            if rate > 0, isPlaying {
                pcmAudio?.play()
                startDecodeThread()
            }
        } else {
            clock.restart(at: pos, rate: rate, continuing: true)

            pcmAudio?.setRate(rate)
        }
    }

    func setVolume(_ volume: Float) {
        sound.setVolume(max(0, min(1, volume)))
    }

    func setNormalize(_ enabled: Bool) {
        sound.setNormalize(enabled)
    }

    func setMasterTempo(_ enabled: Bool) {
        sound.setMasterTempo(enabled)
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
        clock.restart(at: pos)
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

    /// `time`: as for `seek(toSeconds:at:)`, while playing.
    func updatePreviewSeek(toSeconds seconds: Double, at time: CFTimeInterval? = nil) {
        guard !isTearingDown else { return }
        cancelScrubRefinement()
        let target = clampedPlaybackSeconds(seconds)
        playbackSeekLock.lock()
        if state == .playing {
            invalidateDecodeSeekForPreview()
            frameQueue.flush()
        }
        clock.move(to: target)
        moveSound(to: target, at: state == .playing && !isReversing && !isScratching ? time : nil)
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
        return seek(toSeconds: clock.offset)
    }

    /// Refines the paused image and retains its decoder for a prompt play start.
    /// Dragging keeps immediate cached feedback; preparation never changes its position.
    @MainActor
    func refinePausedScrubFrame(toSeconds seconds: Double) {
        guard !isTearingDown else { return }
        guard state == .paused || state == .stopped, !isReversing, !isSoundOnly, let url = sourceURL else { return }
        let target = clampedPlaybackSeconds(seconds)
        guard abs(currentPlaybackTime() - target) <= LibavTime.tolerance else { return }
        let generation = cancelScrubRefinement()
        let startSeconds = timelineStartSeconds
        scrubRefinementQueue.async { [weak self] in
            guard let self, self.isScrubRefinementCurrent(generation),
                  let prepared = self.decodeScrubRefinement(url: url, target: target,
                                                        startSeconds: startSeconds, generation: generation) else { return }
            let frame = prepared.preview
            guard self.storePreparedScrubPlayback(prepared, generation: generation) else {
                prepared.context.close()
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isScrubRefinementCurrent(generation),
                      self.state == .paused || self.state == .stopped, !self.isReversing,
                      abs(self.currentPlaybackTime() - target) <= LibavTime.tolerance else { return }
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
              abs(prepared.position - position) <= LibavTime.tolerance,
              CVPixelBufferGetWidth(prepared.preview) == Int(frameWidth),
              CVPixelBufferGetHeight(prepared.preview) == Int(frameHeight) else { return nil }
        preparedScrubPlayback = nil
        return prepared
    }

    private func discardPreparedScrubPlayback(_ prepared: PreparedScrubPlayback) {
        let context = prepared.context
        // No self capture: this is also reached from deinit/cleanup.
        scrubRefinementQueue.async { context.close() }
    }

    private func adoptPreparedScrubPlayback(_ prepared: PreparedScrubPlayback) {
        libavLock.lock()
        let previous = formatCtx.flatMap { format in
            decoder.map { AuxiliaryDecodeContext(formatCtx: format, decoder: $0,
                                                 streamIdx: videoStreamIdx, timeBase: videoTimeBase) }
        }
        formatCtx = prepared.context.formatCtx
        decoder = prepared.context.decoder
        videoStreamIdx = prepared.context.streamIdx
        videoTimeBase = prepared.context.timeBase
        // Refinement may have returned before draining the current packet.
        // Consume its remaining output before sending another packet.
        decoderNeedsDrain = true
        libavLock.unlock()
        for frame in prepared.frames { frameQueue.enqueue(frame) }
        if let previous { scrubRefinementQueue.async { previous.close() } }
    }

    private func decodeScrubRefinement(url: URL, target: Double, startSeconds: Double, generation: UInt64) -> PreparedScrubPlayback? {
        let deadline = CACurrentMediaTime() + 5
        guard let context = AuxiliaryDecodeContext.open(url: url) else { return nil }
        var transferredContext = false
        defer { if !transferredContext { context.close() } }
        guard isScrubRefinementCurrent(generation) else { return nil }
        let timestamp = Int64((target + startSeconds) * Double(AV_TIME_BASE))
        guard av_seek_frame(context.formatCtx, -1, timestamp, AVSEEK_FLAG_BACKWARD) >= 0 else { return nil }
        context.decoder.flush()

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
                let rawPTS = source.pointee.pts != LibavTime.noPTS ? source.pointee.pts : source.pointee.best_effort_timestamp
                guard rawPTS != LibavTime.noPTS, let pixelBuffer = firstFrameToPixelBuffer(source) else { return nil }
                let pts = LibavTime.correctedTimestamp(Double(rawPTS) * av_q2d(context.timeBase) - startSeconds)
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
                context.decoder.send(nil)
            } else if packet.pointee.stream_index != context.streamIdx {
                av_packet_unref(packet)
                continue
            } else {
                context.decoder.send(packet)
                av_packet_unref(packet)
            }
            while CACurrentMediaTime() < deadline && isScrubRefinementCurrent(generation) {
                guard context.decoder.receive(frame) else { break }
                let rawPTS = frame.pointee.pts != LibavTime.noPTS ? frame.pointee.pts : frame.pointee.best_effort_timestamp
                guard rawPTS != LibavTime.noPTS else { av_frame_unref(frame); continue }
                let pts = LibavTime.correctedTimestamp(Double(rawPTS) * av_q2d(context.timeBase) - startSeconds)
                if pts >= target - LibavTime.tolerance {
                    if pts > target + LibavTime.tolerance {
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
        preDecodeWake.signal()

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
        if let hit = timelinePreview.pixelBufferHit(nearPTS: target) {
            delegate?.playerDidOutputPixelBuffer(
                hit.pixelBuffer,
                at: time,
                source: .timelinePreviewCache(index: hit.index, count: hit.count),
                loadID: loadID
            )
            return true
        }
        #else
        if let pb = timelinePreview.pixelBuffer(nearPTS: target) {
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
        let rangeEnd = playbackBounds.earlyEnd.map { $0 - LibavTime.tolerance } ?? .infinity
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
        timelineStartSeconds = LibavTime.timelineStart(in: fmtCtx)

        // Find best video stream
        var streamIdx = av_find_best_stream(fmtCtx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        // A song's cover that cannot be decoded, such as a PNG, does not keep its sound from playing.
        if streamIdx >= 0, let picture = fmtCtx.pointee.streams[Int(streamIdx)],
           picture.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0,
           avcodec_find_decoder(picture.pointee.codecpar.pointee.codec_id) == nil {
            streamIdx = -1
        }
        self.videoStreamIdx = streamIdx
        isSoundOnly = streamIdx < 0
        if isSoundOnly {
            (frameWidth, frameHeight) = (0, 0)
            // Without a sound that can be decoded, there is nothing to play.
            var soundDecoder: UnsafePointer<AVCodec>?
            guard av_find_best_stream(fmtCtx, AVMEDIA_TYPE_AUDIO, -1, -1, &soundDecoder, 0) >= 0, soundDecoder != nil else {
                throw FFmpegDecoder.DecoderError.transcodeFailed("No video or decodable audio stream found")
            }
            return
        }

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

        decoder = try VideoDecoder(codecParams)
        frameConverter = SoftwareFrameConverter(width: Int(frameWidth), height: Int(frameHeight))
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
        if position < bounds.start - LibavTime.tolerance { return bounds.start }
        if let end = bounds.earlyEnd, position >= end - LibavTime.tolerance { return bounds.start }
        return position
    }

    /// The container's duration, else its video stream's, if it has one. Nil if neither says:
    /// some report AV_NOPTS_VALUE or 0 although the sound's length is known, and a song's may
    /// only be guessed from its bitrate.
    private func videoDurationSeconds() -> Double? {
        libavLock.withLock {
            guard let formatCtx else { return nil }
            if isSoundOnly, formatCtx.pointee.duration_estimation_method == AVFMT_DURATION_FROM_BITRATE { return nil }
            return Self.formatDurationSeconds(formatCtx.pointee.duration)
                ?? (isSoundOnly ? nil
                    : formatCtx.pointee.streams[Int(videoStreamIdx)].flatMap { Self.streamDurationSeconds($0.pointee) })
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

    private static func formatDurationSeconds(_ duration: Int64) -> Double? {
        guard duration != LibavTime.noPTS, duration > 0 else { return nil }
        return validDurationSeconds(Double(duration) / Double(AV_TIME_BASE))
    }

    private static func streamDurationSeconds(_ stream: AVStream) -> Double? {
        guard stream.duration != LibavTime.noPTS, stream.duration > 0 else { return nil }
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

    // MARK: - Pre-decode Thread (separate ffmpeg context)

    private var preFmtCtx: UnsafeMutablePointer<AVFormatContext>?
    private var preDecoder: VideoDecoder?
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
    /// Ends the rest of the pre-decode thread, when it is to stop or the position was moved.
    private let preDecodeWake = DispatchSemaphore(value: 0)
    /// Asked for before its context was open. Under `preDecodeLifecycleLock`.
    private var preDecodeIsWanted = false

    /// Opens the second context, which scratch, scrubbing and reverse decode
    /// ahead with. After the video is ready, as it takes as long as opening
    /// the file; a scrub that began meanwhile has it from then on.
    private func preparePreDecoding(url: URL) async {
        guard let context = AuxiliaryDecodeContext.open(url: url) else { return }
        preDecodeLifecycleLock.lock()
        defer { preDecodeLifecycleLock.unlock() }
        guard !isTearingDown, preFmtCtx == nil else { return context.close() }
        preFmtCtx = context.formatCtx
        preDecoder = context.decoder
        preVideoStreamIdx = context.streamIdx
        preVideoTimeBase = context.timeBase
        if preDecodeIsWanted { startPreDecodeThreadLocked() }
    }

    private func closePreDecodeContext() {
        preDecodeLifecycleLock.lock()
        defer { preDecodeLifecycleLock.unlock() }
        preDecoder?.close()
        preDecoder = nil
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
            self.preDecoder?.releaseUnusedPictures()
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
        preDecodeWake.signal()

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

    /// What the cache is filled for. Once it is, decoding ahead rests until one of these changes.
    private struct PreDecodeTarget: Equatable {
        var position: Double
        let isReversing: Bool
        let duration: Double
        let byteBudget: Int
        let playbackEnds: Int

        /// Whether `other` differs only in a position this close.
        func isNear(_ other: PreDecodeTarget, within distance: Double) -> Bool {
            var moved = self
            moved.position = other.position
            return moved == other && abs(position - other.position) <= distance
        }
    }

    /// How often playback was paused or stopped. The thread runs on while a scratched deck plays, which
    /// drops the frames it cached, and a loop and a stop both start over at the same position.
    /// Under `stateLock`, and counted once the display link no longer moves the cache's position.
    private var playbackEnds = 0

    /// Nil while the duration is unknown.
    private var preDecodeTarget: PreDecodeTarget? {
        guard let duration = boundedDurationSeconds else { return nil }
        let ends = stateLock.withLock { playbackEnds }
        return PreDecodeTarget(position: clock.offset, isReversing: isReversing, duration: duration,
                               byteBudget: bidirectionalCache.byteBudget, playbackEnds: ends)
    }

    private func preDecodeLoop() {
        guard let fmtCtx = preFmtCtx, let decoder = preDecoder else { return }

        var pkt = av_packet_alloc()
        var frm = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frm)
        }
        guard let packet = pkt, let frame = frm else { return }
        if let timestamps = HapDecoder.frameTimestamps(of: fmtCtx.pointee.streams[Int(preVideoStreamIdx)]!) {
            return preDecodeListedFrames(timestamps, packet: packet, frame: frame)
        }
        let converter = SoftwareFrameConverter(width: Int(frameWidth), height: Int(frameHeight))

        // What the window is being read for since the last seek, and what it was last read to its end for.
        var reading: PreDecodeTarget?
        var filled: PreDecodeTarget?
        // Moved while it was read, the cache dropped frames for those near another position, even if it is back.
        var movedWhileReading = false
        // Where the position stood still for a whole rest.
        var restedAt: Double?

        while !preDecodeShouldStop {
            guard let target = preDecodeTarget else {
                waitForPreDecodeWake()
                continue
            }
            // Read from the window's start after a significant move, or once it was read to its end and the
            // position rests elsewhere. Not after every move: a long keyframe interval would never be decoded
            // to its end, and a small cache would drop what the way back needs.
            let moveThreshold = target.isReversing ? 0.2 : 0.5
            if let filled, target == filled && !movedWhileReading
                || target.isNear(filled, within: moveThreshold) && target.position != restedAt {
                decoder.releaseUnusedPictures()
                restedAt = waitForPreDecodeWake() ? nil : target.position
                continue
            }

            // Calculate window around current position
            // Bias backward during reverse, forward during normal play
            let cacheFrameCount = bidirectionalCache.frameCount
            let windowTotal = max(2.0, Double(cacheFrameCount) / max(1, fpsValue) * 0.5)
            let windowStart: Double
            let windowEnd: Double
            if isReversing {
                windowStart = max(0, target.position - windowTotal * 0.9)
                windowEnd = min(target.duration, target.position + windowTotal * 0.1)
            } else {
                windowStart = max(0, target.position - windowTotal * 0.3)
                windowEnd = min(target.duration, target.position + windowTotal * 0.7)
            }

            let readingFor: PreDecodeTarget
            if let reading, abs(target.position - reading.position) <= moveThreshold {
                readingFor = reading
            } else {
                readingFor = target
                reading = target
                filled = nil
                movedWhileReading = false
                #if VJDECK_TESTING
                stateLock.withLock { preDecodeRestsForTesting = nil }
                #endif
                // The cache drops what is farthest from it.
                bidirectionalCache.updatePosition(target.position)

                // Seek pre-decode context to window start (nearest keyframe before)
                let ts = Int64((windowStart + timelineStartSeconds) / av_q2d(preVideoTimeBase))
                av_seek_frame(fmtCtx, preVideoStreamIdx, ts, AVSEEK_FLAG_BACKWARD)
                decoder.flush()
            }

            // Decode frames until we fill the window or target moves
            var framesDecoded = 0
            let maxPerBatch = 30
            var reachedEnd = false

            while !preDecodeShouldStop && !reachedEnd && framesDecoded < maxPerBatch {
                if av_read_frame(fmtCtx, packet) < 0 {
                    // The file's last frames are still in the decoder.
                    decoder.send(nil)
                    reachedEnd = true
                } else {
                    defer { av_packet_unref(packet) }
                    guard packet.pointee.stream_index == preVideoStreamIdx else { continue }
                    decoder.send(packet)
                }

                while !preDecodeShouldStop {
                    guard decoder.receive(frame) else { break }
                    defer { av_frame_unref(frame) }
                    #if VJDECK_TESTING
                    stateLock.withLock { preDecodedFramesForTesting += 1 }
                    #endif

                    var rawPTS = frame.pointee.pts
                    if rawPTS == LibavTime.noPTS {
                        rawPTS = frame.pointee.best_effort_timestamp
                    }
                    let pts = LibavTime.correctedTimestamp(Double(rawPTS) * av_q2d(preVideoTimeBase) - timelineStartSeconds)

                    // Frames come in the order of their times: the rest is past the window too.
                    if pts > windowEnd {
                        reachedEnd = true
                        break
                    }

                    // Only cache if not already present
                    if bidirectionalCache.frame(nearPTS: pts, tolerance: 0.01) == nil {
                        if let cached = captureFrameForCache(frame, pts: pts, displayed: converter.pixelBuffer(from: frame)) {
                            bidirectionalCache.insert(cached)
                            framesDecoded += 1
                        }
                    }
                }

                // Check if target moved during decode
                let moved = abs(clock.offset - readingFor.position)
                if moved > 0 { movedWhileReading = true }
                if moved > 0.5 { break }
            }

            if reachedEnd {
                filled = readingFor
                reading = nil
                #if VJDECK_TESTING
                if !movedWhileReading { stateLock.withLock { preDecodeRestsForTesting = readingFor } }
                #endif
            }

            // Sleep briefly before next check
            if framesDecoded > 0 {
                Thread.sleep(forTimeInterval: 0.01)
            } else {
                waitForPreDecodeWake()
            }
        }
    }

    /// Rests for a moment, or until the position is moved or the thread is to stop, which `play` waits
    /// for. Whether it was one of these.
    @discardableResult
    private func waitForPreDecodeWake() -> Bool {
        guard preDecodeWake.wait(timeout: .now() + 0.05) == .success else { return false }
        while preDecodeWake.wait(timeout: .now()) == .success {}
        return true
    }

    /// Fills the cache around the position with frames that can each be decoded by itself, the nearest
    /// first. Only those are read: a second of such a video can be tens of megabytes.
    private func preDecodeListedFrames(_ timestamps: [Int64], packet: UnsafeMutablePointer<AVPacket>,
                                       frame: UnsafeMutablePointer<AVFrame>) {
        guard let fmtCtx = preFmtCtx, let decoder = preDecoder else { return }
        let times = timestamps.map { LibavTime.correctedTimestamp(Double($0) * av_q2d(preVideoTimeBase) - timelineStartSeconds) }
        // Once for each position: one may be damaged, or as far away as another that the cache keeps instead.
        var tried: Set<Int> = []
        var lastPosition = -1.0
        var frameBytes = max(1, Int(frameWidth) * Int(frameHeight) * 4)

        while !preDecodeShouldStop {
            let position = clock.offset
            if position != lastPosition {
                lastPosition = position
                tried.removeAll()
            }
            // The cache drops what is farthest from it.
            bidirectionalCache.updatePosition(position)
            let capacity = max(1, bidirectionalCache.byteBudget / frameBytes)
            let nearest = times.firstIndex { $0 >= position } ?? times.count
            let missing = (0..<capacity).lazy
                .flatMap { [nearest + $0, nearest - 1 - $0] }
                .prefix(capacity)
                .first { [self] index in
                    times.indices.contains(index) && !tried.contains(index)
                        && bidirectionalCache.frame(nearPTS: times[index], tolerance: 0.001) == nil
                }
            guard let missing else {
                // The cache may be made smaller meanwhile.
                decoder.releaseUnusedPictures()
                waitForPreDecodeWake()
                continue
            }

            decoder.flush()
            av_seek_frame(fmtCtx, preVideoStreamIdx, timestamps[missing], AVSEEK_FLAG_BACKWARD)
            tried.insert(missing)
            while !preDecodeShouldStop, av_read_frame(fmtCtx, packet) >= 0 {
                defer { av_packet_unref(packet) }
                guard packet.pointee.stream_index == preVideoStreamIdx,
                      packet.pointee.flags & AV_PKT_FLAG_DISCARD == 0 else { continue }
                decoder.send(packet)
                if decoder.receive(frame) {
                    if let cached = captureFrameForCache(frame, pts: times[missing], displayed: nil) {
                        bidirectionalCache.insert(cached)
                        frameBytes = cached.byteSize
                    }
                    av_frame_unref(frame)
                }
                break
            }
        }
    }

    private var playbackCacheLookupTolerance: Double {
        let frameDuration = 1.0 / max(1.0, fpsValue)
        return min(0.08, max(0.034, frameDuration * 1.25))
    }

    private var stalePlaybackFrameTolerance: Double {
        let frameDuration = 1.0 / max(1.0, fpsValue)
        return max(0.05, frameDuration * 2.0)
    }

    private func closeLibav() {
        libavLock.lock()
        defer { libavLock.unlock() }
        decoderNeedsDrain = false

        frameConverter = nil
        decoder?.close()
        decoder = nil
        if formatCtx != nil {
            avformat_close_input(&formatCtx)
        }
    }

    private func seekLibav(to seconds: Double) {
        // Nothing reads a sound's file here, and a far seek in an MP3 reads up to there.
        guard seconds.isFinite, !isSoundOnly else { return }
        libavLock.lock()
        defer { libavLock.unlock() }
        decoderNeedsDrain = false
        guard let fmtCtx = formatCtx else { return }

        let target = max(0, seconds)
        let ts = Int64((target + timelineStartSeconds) * Double(AV_TIME_BASE))
        av_seek_frame(fmtCtx, -1, ts, AVSEEK_FLAG_BACKWARD)

        decoder?.flush()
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
                    // A sound alone goes back by its own clock.
                    if !self.isSoundOnly { self.reverseDecodeLoop() }
                } else {
                    self.decodeLoop()
                }
            }
            self.libavLock.withLock { self.decoder?.releaseUnusedPictures() }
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

                // Nothing to decode: at its end at once, which `handleEOF`
                // waits for, taking the sound's loop wraps.
                if isSoundOnly { break }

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
                guard let fmtCtx = formatCtx, let decoder else {
                    libavLock.unlock()
                    break outer
                }

                let readRet: Int32
                if decoderNeedsDrain {
                    decoderNeedsDrain = false
                    readRet = 0
                } else {
                    readRet = av_read_frame(fmtCtx, packet)
                    if readRet < 0 {
                        // Flush delayed frames before handling EOF.
                        decoder.send(nil)
                    } else if packet.pointee.stream_index != videoStreamIdx {
                        av_packet_unref(packet)
                        libavLock.unlock()
                        continue
                    } else {
                        decoder.send(packet)
                        av_packet_unref(packet)
                    }
                }

                let rangeEnd = playbackBounds.earlyEnd
                while !decodeShouldStop {
                    guard decoder.receive(frame) else { break }

                    var rawPTS = frame.pointee.pts
                    if rawPTS == LibavTime.noPTS {
                        rawPTS = frame.pointee.best_effort_timestamp
                    }
                    let pts = LibavTime.correctedTimestamp(Double(rawPTS) * av_q2d(videoTimeBase) - timelineStartSeconds)

                    // Skip pre-seek frames (keyframe → target gap)
                    if pts < decodeSkipPTS - Self.decodePrerollTolerance {
                        av_frame_unref(frame)
                        continue
                    }
                    reachedSkipPoint = true

                    // Frames from the out point on are never shown; treat it as EOF.
                    if let rangeEnd, pts >= rangeEnd - LibavTime.tolerance {
                        passedRangeEndAt = pts
                        // The packet may still have output. If the out point moves
                        // later, read it before sending the next packet.
                        decoderNeedsDrain = true
                        av_frame_unref(frame)
                        break
                    }

                    let pb = frameToPixelBuffer(frame)

                    // Cache display-ready frame data when preDecodeLoop has not already cached it.
                    if bidirectionalCache.frame(nearPTS: pts, tolerance: 0.01) == nil {
                        if let cached = captureFrameForCache(frame, pts: pts, displayed: pb) {
                            bidirectionalCache.insert(cached)
                        }
                    }

                    if let pb {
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
               bounds.earlyEnd.map({ passedRangeEndAt < $0 - LibavTime.tolerance }) ?? true {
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
        clock.restart(at: start, endsPassOf: (start, bounds.end))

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

    /// Capture a decoded frame for seek/scrub caching.
    /// HW path keeps the VideoToolbox CVPixelBuffer directly to avoid CPU copies.
    /// SW path: BT.709 8-bit 4:2:0 is kept as compact bytes. Anything else, or a
    /// size that changed within the file, as `displayed`, the picture as it is shown.
    private func captureFrameForCache(
        _ frame: UnsafeMutablePointer<AVFrame>, pts: Double, displayed: @autoclosure () -> CVPixelBuffer?
    ) -> CachedFrame? {
        let w = Int(frameWidth)
        let h = Int(frameHeight)
        guard w > 0 && h > 0 else { return nil }

        let ySize = w * h
        let uvSize = ySize / 2  // interleaved UV

        if frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            guard let pixelBuffer = videoToolboxPixelBuffer(from: frame) else { return nil }
            return CachedFrame.isDirectlyCacheable(pixelBuffer)
                ? CachedFrame(pixelBuffer: pixelBuffer, pts: pts)
                : nil

        } else if frame.pointee.format != AV_PIX_FMT_YUV420P.rawValue || !SoftwareFrameConverter.canKeepSamples(of: frame)
                    || frame.pointee.width != frameWidth || frame.pointee.height != frameHeight {
            return displayed().map { CachedFrame(pixelBuffer: $0, pts: pts) }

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

        return SoftwareFrameConverter(width: Int(frame.pointee.width), height: Int(frame.pointee.height))
            .pixelBuffer(from: frame)
    }

    private func frameToPixelBuffer(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        // Check if HW decoded — frame contains CVPixelBuffer directly
        if let pixelBuffer = videoToolboxPixelBuffer(from: frame) {
            return pixelBuffer
        }

        return frameConverter?.pixelBuffer(from: frame)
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
                clock.offset = revPTS
            } else {
                revPTS = reverseCurrentPTS
            }
            var frame = reverseFrameQueue.dequeue()
            // More than one frame a vsync, at a fast rate or in a 120 fps file:
            // the last is shown. One stays queued, to even out the vsyncs.
            while reverseFrameQueue.count > 1 { frame = reverseFrameQueue.dequeue() }
            if let frame, pcmAudio == nil {
                // Without audio the frames shown move the position.
                revPTS = max(playbackBounds.start, frame.pts)
                reverseCurrentPTS = revPTS
                clock.move(to: revPTS)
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
            let oldest = max(bounds.start - LibavTime.tolerance, playbackTime - stalePlaybackFrameTolerance)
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
        end - FrameQueue.dueTolerance - LibavTime.tolerance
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
        let reading = clockReading
        if let before = reading.timeInPassBefore(at: target) { return (before, -1) }
        let time = reading.time(at: target)
        let bounds = playbackBounds
        guard reading.isPlaying, let end = bounds.end, end > bounds.start, time >= end, isLooping else {
            return (time, 0)
        }
        let intoNextPass = max(0, min(time - end, (target - CACurrentMediaTime()) * reading.rate))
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
        return clockReading.time(at: CACurrentMediaTime())
    }

    /// The state is read first: play and pause write the clock before the
    /// state, so a change in between still gives a consistent time.
    private var clockReading: WallClock.Reading {
        clock.reading(isPlaying: state == .playing)
    }

    // MARK: - Reverse Playback

    func stopReverse() {
        guard !isTearingDown else { return }
        guard stopDecodeThread() else { return }
        // `pause` follows, but does nothing on a deck that was paused before.
        stopDisplayLink()
        isReversing = false
        reverseFrameQueue.flush()
        // The sound may have moved on before its picture was decoded. Without
        // sound the picture shown is the one at the position.
        if let audio = pcmAudio {
            let position = audio.currentTime
            outputBidirectionalPlaybackFallback(near: position, at: CMTimeMakeWithSeconds(position, preferredTimescale: 600))
        }
    }

    /// Background thread loop for reverse playback. Decodes forward from the
    /// keyframe before the position and enqueues the frames newest first. A long
    /// keyframe interval takes several rounds, each keeping the frames right
    /// before the ones already shown: all of them at once would take too much memory.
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
        let frameDuration = 1.0 / fpsValue
        let maxFrames = 60
        // Where the sound has got to, but far enough from the in point for
        // another round (more than 10 ms): its picture is still to come.
        var reachedTarget: Double { max(reverseCurrentPTS, start + max(frameDuration, 0.02)) }
        while !decodeShouldStop && currentTarget > start + 0.01 {
            // Decoding up to the position can take a second in a large video:
            // frames cached there, as around a paused position, come first.
            let cached = cachedFrames(rightBefore: currentTarget, notBefore: start - LibavTime.tolerance, maxCount: maxFrames)
            if let oldest = cached.first {
                enqueueReversed(cached, frameDuration: frameDuration)
                currentTarget = min(oldest.pts, reachedTarget)
                continue
            }

            guard let prevKF = keyframeIndex.keyframe(before: currentTarget, fps: fpsValue) else { break }

            // Decode from the keyframe up to currentTarget, keeping the frames from roundStart on.
            var roundStart = max(prevKF, currentTarget - Double(maxFrames) * frameDuration)
            seekLibav(to: prevKF)

            var roundFrames: [DecodedFrame] = []

            decodeRound: while !decodeShouldStop {
                libavLock.lock()
                guard let fmtCtx = formatCtx, let decoder else {
                    libavLock.unlock()
                    break
                }

                let readRet = av_read_frame(fmtCtx, packet)
                if readRet < 0 {
                    // The file's last frames are still in the decoder.
                    decoder.send(nil)
                } else if packet.pointee.stream_index != videoStreamIdx {
                    av_packet_unref(packet)
                    libavLock.unlock()
                    continue
                } else {
                    decoder.send(packet)
                    av_packet_unref(packet)
                }

                while !decodeShouldStop {
                    guard decoder.receive(frame) else { break }

                    var rawPTS = frame.pointee.pts
                    if rawPTS == LibavTime.noPTS {
                        rawPTS = frame.pointee.best_effort_timestamp
                    }
                    let pts = LibavTime.correctedTimestamp(Double(rawPTS) * av_q2d(videoTimeBase) - timelineStartSeconds)

                    if pts >= currentTarget {
                        av_frame_unref(frame)
                        libavLock.unlock()
                        break decodeRound
                    }
                    // Left for the next round, or before the in point and so
                    // outside the playable section.
                    if pts < roundStart || pts < start - LibavTime.tolerance {
                        av_frame_unref(frame)
                        continue
                    }

                    let pb = frameToPixelBuffer(frame)

                    // Capture to bidirectional cache
                    if let cached = captureFrameForCache(frame, pts: pts, displayed: pb) {
                        bidirectionalCache.insert(cached)
                    }

                    if let pb {
                        #if DEBUG
                        roundFrames.append(DecodedFrame(pixelBuffer: pb, pts: pts, source: .reverseQueue))
                        #else
                        roundFrames.append(DecodedFrame(pixelBuffer: pb, pts: pts))
                        #endif
                        // More frames than the average rate gives: the oldest wait for the next round.
                        if roundFrames.count > maxFrames {
                            roundFrames.removeFirst()
                            roundStart = roundFrames[0].pts
                        }
                    }
                    av_frame_unref(frame)
                }
                libavLock.unlock()
                if readRet < 0 { break }
            }

            if decodeShouldStop { break }

            enqueueReversed(roundFrames, frameDuration: frameDuration)
            currentTarget = min(roundStart, reachedTarget)
        }
    }

    /// Enqueues frames newest first, paced by the frame rate and the playback rate.
    private func enqueueReversed(_ frames: [DecodedFrame], frameDuration: Double) {
        var due = CACurrentMediaTime()
        for (index, frame) in frames.enumerated().reversed() {
            if decodeShouldStop { return }
            // The sound went on while these were decoded: catch up with it.
            if index > 0, frame.pts > reverseCurrentPTS + frameDuration {
                due = max(due, CACurrentMediaTime())
                continue
            }

            while !decodeShouldStop && !reverseFrameQueue.enqueue(frame) {
                Thread.sleep(forTimeInterval: 0.005)
            }

            // The rate can change while it is held.
            due += frameDuration / max(0.05, Double(abs(clock.rate)))
            // In short steps: releasing the nudge waits for this thread.
            while !decodeShouldStop {
                let wait = due - CACurrentMediaTime()
                guard wait > 0 else { break }
                Thread.sleep(forTimeInterval: min(wait, 0.005))
            }
        }
    }

    /// The cached frames that lead up to `time` without a gap, oldest first.
    /// Not the compact 8-bit 4:2:0 copies: the shader converts those, and swscale
    /// the BGRA pictures decoded after them (`captureFrameForCache`).
    private func cachedFrames(rightBefore time: Double, notBefore start: Double, maxCount: Int) -> [DecodedFrame] {
        let longestGap = 1.5 / fpsValue
        let cached = bidirectionalCache.framesInRange(from: max(start, time - Double(maxCount) / fpsValue), to: time)
        var next = time
        var frames: [DecodedFrame] = []
        for frame in cached.reversed() where frame.pts < time {
            guard next - frame.pts <= longestGap, frames.count < maxCount, frame.isDirectPixelBuffer,
                  let buffer = bidirectionalCache.displayPixelBuffer(for: frame) else { break }
            next = frame.pts
            #if DEBUG
            frames.append(DecodedFrame(pixelBuffer: buffer, pts: frame.pts, source: .reverseQueue))
            #else
            frames.append(DecodedFrame(pixelBuffer: buffer, pts: frame.pts))
            #endif
        }
        return frames.reversed()
    }
}
