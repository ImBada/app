import Combine
import CoreGraphics
import Foundation
import QuartzCore

/// Represents a single browser tab with its own navigation history, media state,
/// Deck-style playback controls, source mode (`Video` / `Canvas`), mute override,
/// and live Chromium (CEF) page controller.
@MainActor
final class WebBrowserTab: Identifiable, ObservableObject {
    static let minPlaybackRate: Double = 0.25
    static let maxPlaybackRate: Double = 2.0
    static let defaultPlaybackRate: Double = 1.0

    /// Piecewise-linear mapping that places `1.00×` dead-center (`0.5`) on the fader:
    /// `[0.0, 0.5] -> [0.25×, 1.00×]`, `[0.5, 1.0] -> [1.00×, 2.00×]`.
    static func rate(forNormalizedFader position: Double) -> Double {
        let p = max(0, min(1, position))
        if p <= 0.5 {
            return minPlaybackRate + (p / 0.5) * (defaultPlaybackRate - minPlaybackRate)
        } else {
            return defaultPlaybackRate + ((p - 0.5) / 0.5) * (maxPlaybackRate - defaultPlaybackRate)
        }
    }

    /// The fader's rate as set by a drag or a MIDI fader: it snaps to `1.00×` around the center
    /// detent and moves in 0.05 steps elsewhere.
    static func snappedRate(forNormalizedFader position: Double) -> Double {
        if abs(position - 0.5) < 0.035 { return defaultPlaybackRate }
        return (rate(forNormalizedFader: position) * 20).rounded() / 20
    }

    static func normalizedFader(forRate rate: Double) -> Double {
        let r = max(minPlaybackRate, min(maxPlaybackRate, rate))
        if r <= defaultPlaybackRate {
            return 0.5 * (r - minPlaybackRate) / (defaultPlaybackRate - minPlaybackRate)
        } else {
            return 0.5 + 0.5 * (r - defaultPlaybackRate) / (maxPlaybackRate - defaultPlaybackRate)
        }
    }

    let id: UUID
    @Published var urlText: String
    /// The address the tab has loaded or is loading; unlike `urlText`, never an unsubmitted draft.
    @Published var committedAddress: String
    @Published var currentURL: URL?
    @Published var title: String
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var estimatedProgress: Double = 0
    @Published var navigationError: String?
    /// Records this tab's visits in Web Browser history; nil when history is not recorded.
    var visitRecorder: WebBrowserHistoryTabRecorder?
    /// A change of `currentTime` alone is published by `mediaTime`, not by the tab.
    var detectedMedia: WebBrowserDetectedMedia? {
        get { storedDetectedMedia }
        set {
            guard newValue != storedDetectedMedia else { return }
            let timeOnly = newValue.map { new in
                storedDetectedMedia.map { $0.withCurrentTime(new.currentTime) == new } ?? false
            } ?? false
            if !timeOnly { objectWillChange.send() }
            storedDetectedMedia = newValue
            mediaTime.update(newValue?.currentTime ?? 0)
        }
    }
    private var storedDetectedMedia: WebBrowserDetectedMedia?
    let mediaTime = WebBrowserMediaTime()
    @Published var detectedSources: [WebBrowserDetectedSourceItem] = []
    /// Whether the multi-source hover preview atlas is currently open for this tab.
    private(set) var isPreviewAtlasActive = false
    /// Expected pixel size of the current preview atlas layout, so Metal never samples an atlas
    /// painted for a different grid geometry.
    private(set) var expectedPreviewAtlasPixelSize: CGSize = .zero
    /// The page is playing sound (unmuted media or WebAudio), as reported by the tracker script.
    var isAudible = false {
        didSet {
            guard isAudible != oldValue else { return }
            if isAudible {
                showAudioIndicator()
            } else {
                holdAudioIndicator()
            }
        }
    }
    /// Drives the tab's speaker icon: on as soon as the page is audible, off only after
    /// `audioIndicatorHold` of silence, so short gaps (buffering, or the moment between unmuting and
    /// the page's next report) don't make the icon blink.
    @Published private(set) var showsAudioIndicator = false
    @Published var isPageMuted = false
    @Published var volume: Double = 1.0
    @Published var isLooping = true
    @Published var playbackRate: Double = 1.0
    @Published private(set) var activeNudgeRate: Double?
    /// Set by Auto Sync on a Deck routed here while it runs. It drives the video instead of the
    /// fader's `playbackRate`, which is kept for when sync stops; a held nudge still wins.
    @Published private(set) var autoSyncRate: Double?
    /// The page's latest exact time (see `WebBrowserPlaybackClockSample`). Not published: the
    /// rounded time in `mediaTime` already reports progress.
    private(set) var playbackClockSample: WebBrowserPlaybackClockSample? {
        didSet { playbackClockStore.set(playbackClockSample) }
    }
    /// The source (`mediaSrc`) `playbackClockSample` belongs to.
    private var playbackClockSource: String?
    /// `playbackClockSample` for a linked Deck's waveform, which reads it on its render thread.
    nonisolated let playbackClockStore = WebBrowserPlaybackClockStore()
    /// The clocks of the Decks linked to this tab, which know what the tab does not: the Decks'
    /// rate changes since the page's last exact time, and a scratch seek still waiting.
    private let linkedDeckClocks = NSHashTable<WebBrowserDeckClock>.weakObjects()
    var deckClocks: [WebBrowserDeckClock] { linkedDeckClocks.allObjects }

    func attachDeckClock(_ clock: WebBrowserDeckClock) {
        linkedDeckClocks.add(clock)
    }

    func detachDeckClock(_ clock: WebBrowserDeckClock) {
        linkedDeckClocks.remove(clock)
    }
    @Published var cuePointSeconds: Double = 0 {
        didSet { if cuePointSeconds != oldValue { saveCueState() } }
    }
    @Published var isCueHeld = false
    @Published var sourceMode: WebBrowserSourceMode = .video
    /// Hot cues, markers and playback range a Deck routed to this tab sets on its video
    /// (normalized 0–1). Kept on the tab so every Deck showing it shares them; cleared when the
    /// tab moves to another video. Saved with the cue point per video (`identifyVideoForCues`).
    @Published var hotCues: [Double?] = HotCueSlots.empty {
        didSet { if hotCues != oldValue { saveCueState() } }
    }
    @Published var markers: [Double] = [] {
        didSet { if markers != oldValue { saveCueState() } }
    }
    @Published private(set) var playbackRange: PlaybackRange?
    /// The waveform, reference audio and beat grid of the video, found while a Deck shows the tab.
    let analysis = WebBrowserTabAnalysis()

    private(set) var isCuePreviewing = false
    private var lastNonZeroVolume: Double = 1.0
    private var audioIndicatorOffTask: Task<Void, Never>?
    /// How long the speaker icon outlasts the sound (tests shorten it).
    var audioIndicatorHold: Duration = .milliseconds(1500)
    /// Sound would play if the tab's mute were lifted (tracker report), so unmuting can show the
    /// speaker before the page's next report.
    var isAudibleIfUnmuted = false
    /// A text field in the page has focus (tracker report): keyboard mappings let keys through.
    var isEditingText = false
    private var lastSeekTargetTime: Double?
    private var lastSeekUptimeNs: UInt64 = 0
    /// Numbers each seek sent to the page, which echoes the latest one with its exact times.
    private(set) var seekSerial = 0
    /// A seek whose exact times have not come back yet; older ones are set aside until then.
    private var pendingClockSeek: (serial: Int, uptimeNs: UInt64)?
    private var lastRateEditUptimeNs: UInt64 = 0
    private var lastVolumeEditUptimeNs: UInt64 = 0
    private var lastCaptureGeometry: (width: Int, height: Int, hasSource: Bool, corsBlocked: Bool, mode: WebBrowserSourceMode)?
    /// Where the cue state is saved. `cueIdentity` is the video the tab's cue state belongs to
    /// (nil until one is identified); `cueStoreKey` is nil while edits are not saved.
    private var cueStore: WebBrowserVideoStore?
    private var cueIdentity: WebBrowserVideoIdentity?
    private var cueStoreKey: String?
    /// Counts the times another video's cue state, or none, took the place of the tab's.
    private(set) var cueStateSerial = 0
    private var isRestoringCueState = false
    /// Edits made while none could be saved (an ad, several videos the tab cannot tell apart, the
    /// outgoing video after an address change, or before a video was named). They are not the
    /// named video's, so naming a video replaces them with its saved state.
    private var hasUnsavedCueEdits = false
    /// The video shown when the address moved to another one. A SPA player keeps reporting it
    /// for a moment, paired with the new address, so those reports name nothing and start no
    /// waveform analysis.
    private var outgoingMedia: (mediaSrc: String, duration: Double, untilNs: UInt64)?
    private static let outgoingMediaHoldNs: UInt64 = 3_000_000_000

    private static let localEditGraceNs: UInt64 = 350_000_000
    private static let clockSeekGraceNs: UInt64 = 1_500_000_000

    weak var pageController: (any WebBrowserPageController)?
    /// The effect's page that this tab shows, in place of a page of its own.
    let livePage: FXLivePage?
    var livePageObserver: AnyCancellable?

    var hasVideo: Bool {
        detectedMedia?.sourceMode == .video
    }

    /// The live rate currently applied to the video: a held nudge, else Auto Sync's rate, else the
    /// sustained fader rate.
    var effectivePlaybackRate: Double {
        activeNudgeRate ?? autoSyncRate ?? playbackRate
    }

    var isSpeedNudging: Bool {
        activeNudgeRate != nil
    }

    init(
        id: UUID = UUID(),
        initialURLString: String = WebBrowserURLResolver.homeURL.absoluteString,
        title: String = "New Tab",
        livePage: FXLivePage? = nil
    ) {
        self.id = id
        self.livePage = livePage
        self.urlText = initialURLString
        self.committedAddress = initialURLString
        self.title = title
        analysis.source = self
    }

    /// Whether the capture service must hear of this report: its source's size, presence, CORS block
    /// or mode changed. The mode counts on its own: a switch between Canvas and Video at the same size
    /// changes which frames the tab takes (`WebBrowserCaptureService.deliverExternalIOSurface`).
    func shouldNotifyCaptureService(
        width: Int,
        height: Int,
        hasSource: Bool,
        corsBlocked: Bool,
        mode: WebBrowserSourceMode
    ) -> Bool {
        let next = (width: width, height: height, hasSource: hasSource, corsBlocked: corsBlocked, mode: mode)
        if let prev = lastCaptureGeometry,
           prev.width == next.width,
           prev.height == next.height,
           prev.hasSource == next.hasSource,
           prev.corsBlocked == next.corsBlocked,
           prev.mode == next.mode {
            return false
        }
        lastCaptureGeometry = next
        return true
    }

    func resetCaptureGeometryCache() {
        lastCaptureGeometry = nil
    }

    func load(url: URL) {
        navigationError = nil
        urlText = url.absoluteString
        committedAddress = url.absoluteString
        pageController?.loadURLString(url.absoluteString)
    }

    func goBack() { pageController?.goBack() }
    func goForward() { pageController?.goForward() }

    func reloadOrStop() {
        guard let pageController else { return }
        if isLoading {
            pageController.stopLoading()
        } else if currentURL != nil {
            navigationError = nil
            pageController.reload()
        } else if let url = WebBrowserURLResolver.resolve(urlText) {
            load(url: url)
        }
    }

    func togglePlayPause() {
        if isCueHeld {
            isCueHeld = false
            if isCuePreviewing {
                // CUE + Play during a held preview commits playback: releasing CUE no longer snaps
                // back (standard DJ deck behavior).
                isCuePreviewing = false
                return
            }
            // CUE was pressed while playing (now paused at the cue point): Play resumes playback.
        } else if let held = shownHoldTime() {
            pauseHolding(at: held, toggles: true)
            return
        }
        pageController?.evaluateJavaScript("window.__vjdeckTogglePlayPause && window.__vjdeckTogglePlayPause();")
    }

    /// Plays or pauses the video outright (Deck hot cues and Stop need a state, not a toggle).
    /// `holdsShownTime`: a pause keeps the time a linked Deck's waveform shows (see
    /// `shownHoldTime`); Stop, which seeks right after, does not need it.
    func setPlaying(_ playing: Bool, holdsShownTime: Bool = true) {
        if isCueHeld {
            isCueHeld = false
            isCuePreviewing = false
        } else if !playing, holdsShownTime, let held = shownHoldTime() {
            pauseHolding(at: held, toggles: false)
            return
        }
        let jsBool = playing ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetPlaying && window.__vjdeckSetPlaying(\(jsBool));")
    }

    /// Where a pause made now keeps the video: the time a linked Deck's waveform shows, which
    /// draws ahead of the page by its delay to the screen (`WebBrowserDeckClock.heldTime`).
    /// Paused at the page's own time, the waveform would step back by that delay. Nil without a
    /// Deck waveform drawing the running video lately, or a video that cannot seek (a live
    /// stream, an ad): the page's time is kept then.
    func shownHoldTime(at now: CFTimeInterval = CACurrentMediaTime()) -> Double? {
        guard let media = detectedMedia, media.sourceMode == .video, media.isSeekable, !media.isAdPlaying else {
            return nil
        }
        // The Deck that drew last, if several show this tab.
        let frames = deckClocks.compactMap { clock in clock.lastDrawnFrame.map { (clock, $0.target) } }
        guard let clock = frames.max(by: { $0.1 < $1.1 })?.0 else { return nil }
        return clock.heldTime(at: now)
    }

    /// Pauses the video and moves it to `seconds`, where the waveform shows it. The seek holds the
    /// Deck clock there at once (see `seek(to:)`), so the waveform stays put meanwhile; the
    /// paused video steps on to that frame, which the page drew up to the lead behind. The page
    /// leaves a video it finds paused already, and plays it for a toggle (`__vjdeckPauseAt`).
    private func pauseHolding(at seconds: Double, toggles: Bool) {
        seek(to: seconds, pausing: toggles ? .toggling : .pausing)
    }

    /// Limits playback to `range` of the video: it starts at the in point and ends, or loops, at
    /// the out point. Enforced in the page, frame by frame.
    func setPlaybackRange(_ range: PlaybackRange?) {
        guard range != playbackRange else { return }
        playbackRange = range
        applyPlaybackRange()
        saveCueState()
    }

    private func applyPlaybackRange() {
        let args = playbackRange.map { "\($0.start), \($0.end)" } ?? "null, null"
        pageController?.evaluateJavaScript("window.__vjdeckSetPlaybackRange && window.__vjdeckSetPlaybackRange(\(args));")
    }

    func seek(to seconds: Double) {
        seek(to: seconds, pausing: nil)
    }

    /// How `seek(to:pausing:)` pauses the video too, in the same call to the page, so both act on
    /// one video: as a pause, or as a play/pause toggle (see `__vjdeckPauseAt`).
    private enum SeekPause { case pausing, toggling }

    private func seek(to seconds: Double, pausing: SeekPause?) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(media.duration, seconds))
        // The playback bar shows a seek's target until the page reports near it. A pause's move
        // is a few hundredths of a second, which the bar's reports show anyway; it may not even
        // run (a video found paused, or another video the page picks once this one pauses).
        lastSeekTargetTime = pausing == nil ? clamped : nil
        lastSeekUptimeNs = DispatchTime.now().uptimeNanoseconds
        seekSerial &+= 1
        pendingClockSeek = (seekSerial, lastSeekUptimeNs)
        detectedMedia = media.withCurrentTime(clamped)
        // Held at the target until the page reports it playing from there.
        playbackClockSource = media.mediaSrc
        playbackClockSample = WebBrowserPlaybackClockSample(
            mediaTime: clamped,
            wallTime: Date().timeIntervalSince1970,
            rate: effectivePlaybackRate,
            isAdvancing: false
        )
        // The waveform's frames before the seek show a time a pause no longer keeps.
        forgetDeckDrawnFrames()
        switch pausing {
        case nil:
            pageController?.evaluateJavaScript("window.__vjdeckSeek && window.__vjdeckSeek(\(clamped), \(seekSerial));")
        case let mode?:
            let toggles = mode == .toggling ? "true" : "false"
            pageController?.evaluateJavaScript(
                "window.__vjdeckPauseAt && window.__vjdeckPauseAt(\(clamped), \(seekSerial), \(toggles));"
            )
        }
    }

    /// Linked Decks' waveforms drew the video from before a move: a pause keeps nothing from then
    /// (see `WebBrowserDeckClock.forgetDrawnFrame`).
    private func forgetDeckDrawnFrames() {
        for clock in deckClocks { clock.forgetDrawnFrame() }
    }

    func seek(toNormalized normalized: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(1, normalized))
        seek(to: clamped * media.duration)
    }

    func seekBy(_ deltaSeconds: Double) {
        guard detectedMedia?.isSeekable == true, let position = exactCurrentTime() else { return }
        seek(to: position + deltaSeconds)
    }

    /// The video's time now to the millisecond, where a linked Deck's waveform shows it: the
    /// page's exact time carried forward (no further than the range end while it plays), else
    /// its rounded report. Nil without a video source.
    func exactCurrentTime() -> Double? {
        guard let media = detectedMedia, media.sourceMode == .video else { return nil }
        // A Deck scratching the video knows where it is going; any other linked Deck reads the same.
        let clocks = deckClocks
        if let clock = clocks.first(where: \.followsLink) ?? clocks.first,
           let reading = clock.reading(atUptime: CACurrentMediaTime()) {
            return reading.seconds
        }
        let sample = playbackClockSample
        let time = sample?.mediaTime(atWallTime: Date().timeIntervalSince1970) ?? media.currentTime
        let limit = WebBrowserDeckClock.limit(
            from: sample?.mediaTime ?? media.currentTime,
            playing: sample?.isAdvancing ?? media.isPlaying,
            duration: media.duration,
            range: playbackRange
        )
        return max(0, limit.map { min($0, time) } ?? time)
    }

    func toggleLoop() {
        setLoop(!isLooping)
    }

    func setLoop(_ enabled: Bool) {
        isLooping = enabled
        let jsBool = enabled ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetLoop && window.__vjdeckSetLoop(\(jsBool));")
    }

    func applyLoopOverrideIfNeeded() {
        let jsBool = isLooping ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetLoop && window.__vjdeckSetLoop(\(jsBool));")
    }

    func setMuted(_ muted: Bool) {
        if !muted && isPageMuted {
            noteUnmuted()
        }
        isPageMuted = muted
        pageController?.setAudioMuted(muted)
        let jsBool = muted ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(\(jsBool));")
    }

    /// Toggles mute intelligently: if unmuting from 0% volume, restores the last non-zero volume.
    func toggleMute() {
        if isPageMuted || volume <= 0.001 {
            if volume <= 0.001 {
                let restored = max(0.05, min(1.0, lastNonZeroVolume))
                setVolume(restored)
            } else {
                setMuted(false)
            }
        } else {
            setMuted(true)
        }
    }

    func setVolume(_ value: Double) {
        let clamped = max(0, min(1, value))
        if clamped > 0.01 {
            lastNonZeroVolume = clamped
        }
        let willUnmute = clamped > 0.001 && isPageMuted
        guard abs(clamped - volume) >= 0.004 || willUnmute else { return }
        if willUnmute {
            noteUnmuted()
        }
        volume = clamped
        if willUnmute {
            isPageMuted = false
            pageController?.setAudioMuted(false)
        }
        lastVolumeEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        pageController?.evaluateJavaScript("window.__vjdeckSetVolume && window.__vjdeckSetVolume(\(clamped));")
    }

    /// Navigation: the old page's sound is gone, so the icon goes without the hold.
    func clearAudioIndicator() {
        isAudible = false
        audioIndicatorOffTask?.cancel()
        audioIndicatorOffTask = nil
        isAudibleIfUnmuted = false
        showsAudioIndicator = false
    }

    private func showAudioIndicator() {
        audioIndicatorOffTask?.cancel()
        audioIndicatorOffTask = nil
        if !showsAudioIndicator {
            showsAudioIndicator = true
        }
    }

    private func holdAudioIndicator() {
        audioIndicatorOffTask?.cancel()
        let hold = audioIndicatorHold
        audioIndicatorOffTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: hold)
            guard let self, !Task.isCancelled, !self.isAudible else { return }
            self.audioIndicatorOffTask = nil
            self.showsAudioIndicator = false
        }
    }

    /// The page reports sound only on its next update, so a tab with sound gets its speaker back
    /// immediately instead of blinking out between the muted and audible icons.
    private func noteUnmuted() {
        guard isAudibleIfUnmuted else { return }
        showAudioIndicator()
        if !isAudible {
            holdAudioIndicator()
        }
    }

    func applyMuteOverrideIfNeeded() {
        pageController?.setAudioMuted(isPageMuted)
        guard isPageMuted else { return }
        pageController?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(true);")
    }

    func applySourceMode() {
        let modeStr = sourceMode.rawValue
        pageController?.evaluateJavaScript("window.__vjdeckSetSourceMode && window.__vjdeckSetSourceMode('\(modeStr)');")
    }

    /// A Deck shows this tab. In Canvas mode the page then keeps drawing while the window is
    /// unfocused (the tracker holds back the window's blur from it).
    private(set) var isRoutedToDeck = false

    func setRoutedToDeck(_ routed: Bool) {
        guard routed != isRoutedToDeck else { return }
        isRoutedToDeck = routed
        applyDeckOutputState()
    }

    func applyDeckOutputState() {
        pageController?.evaluateJavaScript(
            "window.__vjdeckSetDeckOutput && window.__vjdeckSetDeckOutput(\(isRoutedToDeck));"
        )
    }

    func setPlaybackRate(_ rate: Double) {
        let clamped = max(Self.minPlaybackRate, min(Self.maxPlaybackRate, rate))
        guard abs(clamped - playbackRate) >= 0.001 else { return }
        playbackRate = clamped
        lastRateEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        guard activeNudgeRate == nil, autoSyncRate == nil else { return }
        applyPlaybackRateToWebView(clamped)
    }

    /// Hands the video's rate to Auto Sync (nil hands it back to the fader's `playbackRate`).
    func setAutoSyncRate(_ rate: Double?) {
        let next = rate.flatMap { rate -> Double? in
            guard rate.isFinite, rate > 0 else { return nil }
            return max(Self.minPlaybackRate, min(Self.maxPlaybackRate, rate))
        }
        guard next != autoSyncRate else { return }
        autoSyncRate = next
        lastRateEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        guard activeNudgeRate == nil else { return }
        applyPlaybackRateToWebView(next ?? playbackRate)
    }

    func resetPlaybackRate() {
        setPlaybackRate(Self.defaultPlaybackRate)
    }

    /// Temporarily overrides `<video>.playbackRate` while a fixed-speed Slow/Fast
    /// button is held down, matching VJDeck's Deck nudge behavior.
    func beginSpeedNudge(_ rate: Double) {
        let clamped = max(Self.minPlaybackRate, min(Self.maxPlaybackRate, rate))
        activeNudgeRate = clamped
        applyPlaybackRateToWebView(clamped)
    }

    /// Releases the momentary speed nudge and immediately restores the sustained `playbackRate`.
    func endSpeedNudge() {
        guard activeNudgeRate != nil else { return }
        activeNudgeRate = nil
        lastRateEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        applyPlaybackRateToWebView(autoSyncRate ?? playbackRate)
    }

    func clearActiveSpeedNudge() {
        activeNudgeRate = nil
    }

    /// The tab moved to another video: its cue, hot cues, markers and range belonged to the old one.
    /// They stay saved for it; the next video's are restored once it is identified.
    func resetCueState() {
        cueIdentity = nil
        cueStoreKey = nil
        outgoingMedia = nil
        isCueHeld = false
        isCuePreviewing = false
        lastSeekTargetTime = nil
        lastSeekUptimeNs = 0
        clearPlaybackClockSample()
        clearCuePositionsWithoutSaving()
    }

    /// The saved cues were cleared (Settings › Browser): the tab's copy goes too, so the next edit
    /// does not write them back. The video stays named, so that edit is saved.
    func discardSavedCueState() {
        clearCuePositionsWithoutSaving()
    }

    /// After `resetCueState()` for an address change: reports of `media` (same source and length)
    /// still describe the outgoing video for up to a few seconds.
    func holdCueIdentity(whileReporting media: WebBrowserDetectedMedia?,
                         nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        guard let media, media.isSeekable else { return }
        outgoingMedia = (media.mediaSrc, media.duration, nowNs + Self.outgoingMediaHoldNs)
    }

    /// Whether `media` is still the outgoing video of the last address change (see `outgoingMedia`).
    func isOutgoingMedia(_ media: WebBrowserDetectedMedia, nowNs: UInt64) -> Bool {
        guard let outgoing = outgoingMedia else { return false }
        if media.mediaSrc == outgoing.mediaSrc, abs(media.duration - outgoing.duration) < 0.5,
           nowNs < outgoing.untilNs {
            return true
        }
        outgoingMedia = nil
        return false
    }

    private func clearCuePositionsWithoutSaving() {
        cueStateSerial += 1
        isRestoringCueState = true
        clearCuePositions()
        isRestoringCueState = false
        hasUnsavedCueEdits = false
    }

    private func clearCuePositions() {
        cuePointSeconds = 0
        if hotCues.contains(where: { $0 != nil }) { hotCues = HotCueSlots.empty }
        if !markers.isEmpty { markers = [] }
        // A same-document (SPA) navigation keeps the page script, so clear its range too.
        setPlaybackRange(nil)
    }

    /// Names the video now playing for its saved cue state (`WebBrowserVideoIdentity`); edits are
    /// saved from then on. A newly named video gets its saved cue point, hot cues, markers and
    /// range, or starts empty: the tab's cues belonged to another video (and stay saved there) or
    /// were edited while none could be saved (`hasUnsavedCueEdits`). A page whose videos cannot be
    /// told apart stops saving, but the cues still belong to the video named last.
    func identifyVideoForCues(
        pageURL: URL?,
        store: WebBrowserVideoStore?,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        guard let store, let pageURL, let media = detectedMedia, media.isSeekable, !media.isAdPlaying else {
            return
        }
        if isOutgoingMedia(media, nowNs: nowNs) { return }
        guard let identity = WebBrowserVideoIdentity(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc,
            duration: media.duration,
            sourceCount: media.sourceCount
        ) else {
            cueStoreKey = nil
            return
        }
        if store === cueStore, let current = cueIdentity, identity.isSameVideo(as: current) {
            // Named again after an ad or a stretch it could not be named: save again, and drop
            // the edits made meanwhile, which were not this video's.
            guard cueStoreKey == nil || hasUnsavedCueEdits else { return }
            let saved = store.cues(forKeys: identity.lookupKeys, duration: media.duration)
            cueStoreKey = saved?.key ?? cueStoreKey ?? identity.storageKey
            if hasUnsavedCueEdits { applySavedCues(saved?.cues, duration: media.duration) }
            return
        }
        let replacesNamedVideo = cueIdentity != nil
        cueStore = store
        cueIdentity = identity
        let saved = store.cues(forKeys: identity.lookupKeys, duration: media.duration)
        cueStoreKey = saved?.key ?? identity.storageKey
        guard saved != nil || replacesNamedVideo || hasUnsavedCueEdits else { return }
        applySavedCues(saved?.cues, duration: media.duration)
    }

    /// Replaces the tab's cue state with `saved`, or clears it, without saving it again.
    private func applySavedCues(_ saved: WebBrowserVideoStore.Cues?, duration: Double) {
        cueStateSerial += 1
        isRestoringCueState = true
        defer {
            isRestoringCueState = false
            hasUnsavedCueEdits = false
        }
        guard let saved else {
            clearCuePositions()
            return
        }
        cuePointSeconds = max(0, min(duration, saved.cuePointSeconds))
        hotCues = saved.hotCues
        markers = saved.markers
        setPlaybackRange(saved.playbackRange)
    }

    private func saveCueState() {
        guard !isRestoringCueState else { return }
        // During an ad the video's time and length are the ad's.
        guard detectedMedia?.isAdPlaying != true, let cueStore, let cueStoreKey, let cueIdentity else {
            hasUnsavedCueEdits = true
            return
        }
        cueStore.saveCues(
            WebBrowserVideoStore.Cues(
                duration: cueIdentity.duration,
                cuePointSeconds: cuePointSeconds,
                hotCues: hotCues,
                markers: markers,
                playbackRange: playbackRange
            ),
            forKey: cueStoreKey
        )
    }

    func shouldAcceptTelemetryRate(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        // The video then runs at a rate that is not the fader's.
        guard !isSpeedNudging, autoSyncRate == nil else { return false }
        return nowNs < lastRateEditUptimeNs || (nowNs - lastRateEditUptimeNs) >= Self.localEditGraceNs
    }

    func shouldAcceptTelemetryVolume(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        nowNs < lastVolumeEditUptimeNs || (nowNs - lastVolumeEditUptimeNs) >= Self.localEditGraceNs
    }

    /// Keeps the page's exact time, unless it predates the latest seek made here: the page echoes
    /// the serial of the last seek it ran (`seekSerial`). A seek the page never ran (no video, an
    /// old script, a reload) stops holding samples back after `clockSeekGraceNs`.
    func recordPlaybackClockSample(
        _ sample: WebBrowserPlaybackClockSample,
        seekSerial reportedSerial: Int?,
        mediaSrc: String,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        if let pending = pendingClockSeek {
            let echoed = reportedSerial.map { $0 >= pending.serial } ?? false
            guard echoed || !isClockSeekWaiting(nowNs: nowNs) else { return }
            pendingClockSeek = nil
        }
        // From no source too: the video before the page lost it may have been drawn since.
        let sourceChanged = mediaSrc != playbackClockSource
        playbackClockSource = mediaSrc
        playbackClockSample = sample
        if sourceChanged { forgetDeckDrawnFrames() }
    }

    /// A seek made here still holds the exact time at its target: not yet echoed by the page, and
    /// not past `clockSeekGraceNs` (a seek the page never ran).
    private func isClockSeekWaiting(nowNs: UInt64) -> Bool {
        guard let pending = pendingClockSeek else { return false }
        return nowNs < pending.uptimeNs || nowNs - pending.uptimeNs < Self.clockSeekGraceNs
    }

    /// A video report without an exact time (a held video loading its source). From another
    /// source than the last exact time's, that time no longer describes the video, once no seek
    /// made here holds it. The same source reloading keeps it, though it may report 0 until it has
    /// its position back; stopped (loading a source stops it), it holds where it had run to.
    func noteReportWithoutExactTime(
        mediaSrc: String,
        isPlaying: Bool,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        guard playbackClockSample != nil else { return }
        if mediaSrc != playbackClockSource, !isClockSeekWaiting(nowNs: nowNs) {
            playbackClockSample = nil
            playbackClockSource = nil
            forgetDeckDrawnFrames()
        } else if !isPlaying {
            stopPlaybackClockSample()
        }
    }

    /// The video stopped without a new exact time: the last one, if it ran on, holds where it had
    /// run to.
    func stopPlaybackClockSample(atWallTime now: Double = Date().timeIntervalSince1970) {
        guard let last = playbackClockSample, last.isAdvancing else { return }
        playbackClockSample = WebBrowserPlaybackClockSample(
            mediaTime: last.mediaTime(atWallTime: now),
            wallTime: now,
            rate: last.rate,
            isAdvancing: false,
            duration: last.duration
        )
    }

    /// The page no longer shows that video (or none): its exact time and any seek still waiting
    /// for one belong to it. A new document's script also restarts its seek serial at 0.
    func clearPlaybackClockSample() {
        playbackClockSample = nil
        playbackClockSource = nil
        pendingClockSeek = nil
        forgetDeckDrawnFrames()
    }

    func resolvedTelemetryCurrentTime(_ reportedTime: Double, nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Double {
        guard let target = lastSeekTargetTime else { return reportedTime }
        if nowNs >= lastSeekUptimeNs && (nowNs - lastSeekUptimeNs) < Self.localEditGraceNs {
            if abs(reportedTime - target) <= 1.2 {
                lastSeekTargetTime = nil
                return reportedTime
            }
            return target
        }
        lastSeekTargetTime = nil
        return reportedTime
    }

    func syncVolumeFromTelemetry(_ reportedVolume: Double) {
        let clamped = max(0, min(1, reportedVolume))
        if clamped > 0.01 {
            lastNonZeroVolume = clamped
        }
        if abs(volume - clamped) > 0.01 {
            volume = clamped
        }
    }

    private func applyPlaybackRateToWebView(_ rate: Double) {
        pageController?.evaluateJavaScript("window.__vjdeckSetPlaybackRate && window.__vjdeckSetPlaybackRate(\(rate));")
    }

    func setCuePointHere() {
        guard detectedMedia?.isSeekable == true, let position = exactCurrentTime() else { return }
        cuePointSeconds = position
    }

    func setCuePoint(atNormalized normalized: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(1, normalized))
        cuePointSeconds = clamped * media.duration
    }

    /// DJ-style CUE press:
    /// - While playing: jumps back to `cuePointSeconds` and pauses.
    /// - While paused: updates cue point if moved away, then plays while held.
    /// `placedAt`: where a cue point set at a time goes, such as the nearest beat.
    func cuePress(placedAt: (Double) -> Double = { $0 }) {
        guard let media = detectedMedia, media.isSeekable else { return }
        isCueHeld = true
        let clampedCue = max(0, min(media.duration, cuePointSeconds))
        if media.isPlaying {
            isCuePreviewing = false
            cuePointSeconds = clampedCue
            // Back at the cue point: the waveform's frames of the playing video are from before.
            forgetDeckDrawnFrames()
            pageController?.evaluateJavaScript("window.__vjdeckCueStop && window.__vjdeckCueStop(\(clampedCue));")
        } else {
            // If paused at a different position, save it as the new cue point (DJ CDJ behavior).
            if let position = exactCurrentTime(), abs(position - clampedCue) > 0.15 {
                cuePointSeconds = placedAt(position)
            }
            isCuePreviewing = true
            let cue = cuePointSeconds
            pageController?.evaluateJavaScript("window.__vjdeckCuePreview && window.__vjdeckCuePreview(\(cue));")
        }
    }

    func cueRelease() {
        guard isCueHeld else { return }
        isCueHeld = false
        if isCuePreviewing {
            isCuePreviewing = false
            let cue = cuePointSeconds
            forgetDeckDrawnFrames()
            pageController?.evaluateJavaScript("window.__vjdeckCueStop && window.__vjdeckCueStop(\(cue));")
        }
    }

    func cycleDetectedSource() {
        // Another video is another time: a pause before it reports keeps none of this one's.
        forgetDeckDrawnFrames()
        pageController?.evaluateJavaScript("window.__vjdeckSelectNextSource && window.__vjdeckSelectNextSource();")
    }

    func startDetectedSourcePreview(captureService: WebBrowserCaptureService? = nil) {
        isPreviewAtlasActive = true
        expectedPreviewAtlasPixelSize = .zero
        (captureService ?? .shared).setPreviewAtlasActive(true, for: id)
        pageController?.setPreviewAtlasAllowed(true)
        pageController?.evaluateJavaScript(
            "window.__vjdeckStartPreviewAtlas && window.__vjdeckStartPreviewAtlas();"
        )
    }

    func stopDetectedSourcePreview(captureService: WebBrowserCaptureService? = nil) {
        isPreviewAtlasActive = false
        expectedPreviewAtlasPixelSize = .zero
        if !detectedSources.isEmpty {
            detectedSources = []
        }
        (captureService ?? .shared).setPreviewAtlasActive(false, for: id)
        pageController?.setPreviewAtlasAllowed(false)
        pageController?.evaluateJavaScript(
            "window.__vjdeckStopPreviewAtlas && window.__vjdeckStopPreviewAtlas();"
        )
    }

    func updateExpectedPreviewAtlasPixelSize(_ size: CGSize) {
        expectedPreviewAtlasPixelSize = size
    }

    func requestDetectedSourceSnapshots() {
        guard isPreviewAtlasActive else { return }
        pageController?.evaluateJavaScript(
            "window.__vjdeckCaptureSourceSnapshots && window.__vjdeckCaptureSourceSnapshots();"
        )
    }

    func selectDetectedSource(id: Int) {
        forgetDeckDrawnFrames()
        pageController?.evaluateJavaScript(
            "window.__vjdeckSelectSource && window.__vjdeckSelectSource(\(id));"
        )
    }

    func pauseAllMedia() {
        activeNudgeRate = nil
        pageController?.evaluateJavaScript("window.__vjdeckPauseAll && window.__vjdeckPauseAll();")
    }

    func requestMirrorRefresh() {
        applySourceMode()
        applyDeckOutputState()
        pageController?.evaluateJavaScript("window.__vjdeckForceReport && window.__vjdeckForceReport();")
    }
}

extension WebBrowserTab: WebBrowserTabAnalysisSource {}
