import Combine
import Foundation

/// What a tab's analysis reads from the tab, each time as it is then: an analysis that ends after
/// a while may run again, for the video the tab shows by that time.
@MainActor
protocol WebBrowserTabAnalysisSource: AnyObject {
    var detectedMedia: WebBrowserDetectedMedia? { get }
    var currentURL: URL? { get }
    var committedAddress: String { get }
    var pageController: (any WebBrowserPageController)? { get }
    /// Whether `media` is still the outgoing video of the last address change.
    func isOutgoingMedia(_ media: WebBrowserDetectedMedia, nowNs: UInt64) -> Bool
}

/// Finds the waveform, the reference audio and the beat grid of the video a routed tab plays.
///
/// It publishes for itself: a Deck linked to the tab watches it (`WebBrowserDeckLink`), and the
/// browser's views, which show none of it, do not redraw for it.
@MainActor
final class WebBrowserTabAnalysis: ObservableObject {
    /// The tab, which owns the analysis.
    weak var source: (any WebBrowserTabAnalysisSource)?

    /// Waveform analyzed for <=10-minute routed web videos. The service also saves it to disk.
    @Published var waveformData: WaveformData? {
        didSet {
            if oldValue != nil || waveformData != nil {
                waveformRevision &+= 1
            }
        }
    }
    @Published private(set) var waveformRevision: Int = 0
    @Published var isLoadingWaveform: Bool = false
    /// The decoded audio `waveformData` was drawn from, for a routed Deck's Auto Sync. In RAM only;
    /// nil until it is decoded (a cached waveform can show first) or when it could not be.
    @Published private(set) var referenceAudio: WebBrowserReferenceAudio?
    /// The beat grid of the video `waveformData` shows, for a routed Deck's waveform and tempo
    /// (macOS 27 and later). Found by the service or analyzed from `referenceAudio`; it outlasts
    /// waveform swaps of the same video.
    @Published private(set) var beatGrid: BeatGrid?
    /// Analyzes beat grids; nil where the system has none (tests set their own).
    var beatAnalyzer: (any BeatAnalyzing)? = BeatAnalyzers.system
    #if DEBUG
    @Published var waveformDebugSource: String?
    #endif

    private(set) var observedManifests: [WebBrowserObservedManifest] = []
    /// Bilibili play-info JSON seen since the current document loaded. Unlike manifests it survives
    /// SPA navigations: the player fetches the next video's play-info ahead of time and reuses it
    /// once the address changes, so each entry is matched to the page when an analysis starts.
    private(set) var observedPlayInfos: [WebBrowserObservedPlayInfo] = []
    /// Bumped by each recorded manifest or play-info for the current page; 0 while there are none.
    private var manifestVersion: Int = 0
    private var activeRequestManifestVersion: Int = 0
    private var waveformTask: Task<Void, Never>?
    private var waveformGeneration: Int = 0
    private var activeWaveformBaseKey: String?
    private var activeWaveformDuration: Double = 0
    private var lastAttemptedWaveformBaseKey: String?
    private var lastAttemptedWaveformDuration: Double = 0
    /// The video `beatGrid` belongs to, and its lookup or analysis with the audio it checks.
    private var beatGridVideo: BeatGridVideo?
    private var beatGridTask: Task<Void, Never>?
    private weak var beatGridTaskAudio: WebBrowserReferenceAudio?
    private var beatGridGeneration: Int = 0
    /// The service `beatGrid` came from, and where it keeps it: a halved or doubled tempo is kept there.
    private var beatGridService: WebBrowserWaveformService?
    private var beatGridPlace: WebBrowserWaveformService.BeatGridPlace?
    /// The last save of a halved or doubled tempo: each waits for the one before.
    private var beatGridSave: Task<Void, Never>?
    /// Counts the tempo steps taken here, so a lookup begun before one keeps the stepped grid.
    private var beatGridSteps = 0
    /// The audio the grid (or its absence) was checked against: a grid found without audio can be
    /// another video's, so it is checked once the audio comes. A failed analysis is not retried
    /// for the same audio.
    private weak var beatGridCheckedAudio: WebBrowserReferenceAudio?
    /// A lookup without audio ran for the video: media reports come several times a second, and
    /// each would otherwise read the disk again. Routing the tab again allows one more.
    private var didLookUpBeatGridWithoutAudio = false

    private static let maxObservedManifests = 16
    private static let maxObservedPlayInfos = 12
    private static let waveformDurationMatchTolerance: Double = 2.0

    // MARK: - Waveform Analysis

    private static func strippedFragmentURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    private static func normalizedWaveformMediaSrc(_ mediaSrc: String) -> String {
        let trimmed = mediaSrc.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return strippedFragmentURLString(url)
        }
        return trimmed
    }

    private static func waveformBaseKey(
        pageURL: URL,
        mediaSrc: String,
        activeSourceID: Int
    ) -> String {
        let strippedPageURL = strippedFragmentURLString(pageURL)
        let normalizedSrc = normalizedWaveformMediaSrc(mediaSrc)
        return "\(strippedPageURL)|\(normalizedSrc)|\(activeSourceID)"
    }

    private static func isSameWaveformVideo(
        baseKey: String,
        duration: Double,
        targetBaseKey: String?,
        targetDuration: Double
    ) -> Bool {
        guard let targetBaseKey, targetBaseKey == baseKey else { return false }
        return abs(duration - targetDuration) <= waveformDurationMatchTolerance
    }

    func recordObservedManifest(_ manifest: WebBrowserObservedManifest) {
        if let idx = observedManifests.firstIndex(where: { $0.url == manifest.url }) {
            observedManifests.remove(at: idx)
        }
        observedManifests.append(manifest)
        if observedManifests.count > Self.maxObservedManifests {
            observedManifests.removeFirst(observedManifests.count - Self.maxObservedManifests)
        }
        noteNewBrowserObservation()
    }

    func recordObservedPlayInfo(_ playInfo: WebBrowserObservedPlayInfo) {
        observedPlayInfos.removeAll {
            $0.sourceURL == playInfo.sourceURL && $0.pageURL == playInfo.pageURL && $0.body == playInfo.body
        }
        observedPlayInfos.append(playInfo)
        if observedPlayInfos.count > Self.maxObservedPlayInfos {
            observedPlayInfos.removeFirst(observedPlayInfos.count - Self.maxObservedPlayInfos)
        }
        // A preload of another video only counts once the tab gets there.
        if let currentURL = source?.currentURL, playInfo.match(for: currentURL) != nil {
            noteNewBrowserObservation()
        }
    }

    /// A new manifest or play-info lets a failed analysis run again, and restarts one that is
    /// running without any (the slow yt-dlp fallback) so it can use the browser path.
    private func noteNewBrowserObservation() {
        manifestVersion &+= 1
        if referenceAudio == nil && waveformTask == nil {
            lastAttemptedWaveformBaseKey = nil
            lastAttemptedWaveformDuration = 0
        } else if waveformTask != nil && activeRequestManifestVersion == 0 {
            cancelWaveformAnalysis()
        }
    }

    func clearObservedManifests() {
        observedManifests.removeAll()
        manifestVersion = 0
    }

    /// For a new document; SPA navigations keep the play-info (see `observedPlayInfos`).
    func clearObservedPlayInfos() {
        observedPlayInfos.removeAll()
    }

    /// The play-info that can describe the video at `pageURL` (the service ranks them).
    func applicablePlayInfos(for pageURL: URL) -> [WebBrowserObservedPlayInfo] {
        observedPlayInfos.filter { $0.match(for: pageURL) != nil }
    }

    func resetWaveformState() {
        waveformGeneration &+= 1
        waveformTask?.cancel()
        waveformTask = nil
        if waveformData != nil { waveformData = nil }
        if referenceAudio != nil { referenceAudio = nil }
        if isLoadingWaveform { isLoadingWaveform = false }
        #if DEBUG
        if waveformDebugSource != nil { waveformDebugSource = nil }
        #endif
        activeWaveformBaseKey = nil
        activeWaveformDuration = 0
        lastAttemptedWaveformBaseKey = nil
        lastAttemptedWaveformDuration = 0
        activeRequestManifestVersion = 0
        resetBeatGrid()
    }

    func cancelWaveformAnalysis() {
        waveformGeneration &+= 1
        waveformTask?.cancel()
        waveformTask = nil
        if isLoadingWaveform { isLoadingWaveform = false }
        activeWaveformBaseKey = nil
        activeWaveformDuration = 0
        lastAttemptedWaveformBaseKey = nil
        lastAttemptedWaveformDuration = 0
        activeRequestManifestVersion = 0
    }

    func updateWaveformAnalysis(
        isRoutedToDeck: Bool,
        service: WebBrowserWaveformService = .shared
    ) {
        guard isRoutedToDeck else {
            if isLoadingWaveform || waveformTask != nil {
                cancelWaveformAnalysis()
            }
            cancelBeatGridAnalysis()
            // Another tab may have analyzed the video meanwhile: routing the tab again looks once more.
            beatGridCheckedAudio = nil
            didLookUpBeatGridWithoutAudio = false
            // Only a routed Deck syncs to it, and the service cache keeps recent videos' audio.
            // Routing the tab again looks the video up anew.
            if referenceAudio != nil {
                referenceAudio = nil
                activeWaveformBaseKey = nil
                activeWaveformDuration = 0
                lastAttemptedWaveformBaseKey = nil
                lastAttemptedWaveformDuration = 0
            }
            return
        }

        // The outgoing video of an address change, paired with the new address: wait for the new one.
        if let source, let media = source.detectedMedia,
           source.isOutgoingMedia(media, nowNs: DispatchTime.now().uptimeNanoseconds) {
            return
        }
        guard let source, let media = source.detectedMedia,
              WebBrowserWaveformService.isEligible(
                duration: media.duration,
                isLive: media.isLiveStream,
                isAdPlaying: media.isAdPlaying,
                isVideo: media.sourceMode == .video
              ),
              let pageURL = source.currentURL ?? WebBrowserURLResolver.resolve(source.committedAddress) else {
            if waveformData != nil || isLoadingWaveform || waveformTask != nil {
                resetWaveformState()
            }
            return
        }

        let baseKey = Self.waveformBaseKey(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc,
            activeSourceID: media.activeSourceID
        )
        let beatVideo = BeatGridVideo(
            baseKey: baseKey,
            pageURL: pageURL,
            mediaSrc: media.mediaSrc.isEmpty ? nil : media.mediaSrc,
            duration: media.duration,
            activeSourceID: media.activeSourceID,
            sourceCount: media.sourceCount
        )

        if Self.isSameWaveformVideo(
            baseKey: baseKey,
            duration: media.duration,
            targetBaseKey: activeWaveformBaseKey,
            targetDuration: activeWaveformDuration
        ) && (referenceAudio != nil || waveformTask != nil) {
            // A lookup that stopped while the tab was not routed goes on.
            updateBeatGrid(for: beatVideo, audio: referenceAudio, service: service)
            return
        }
        if Self.isSameWaveformVideo(
            baseKey: baseKey,
            duration: media.duration,
            targetBaseKey: lastAttemptedWaveformBaseKey,
            targetDuration: lastAttemptedWaveformDuration
        ) {
            updateBeatGrid(for: beatVideo, audio: referenceAudio, service: service)
            return
        }

        let cachedWaveform = service.cachedWaveform(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc,
            duration: media.duration,
            activeSourceID: media.activeSourceID
        )
        if let cachedWaveform,
           let cachedAudio = service.cachedReferenceAudio(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc,
            duration: media.duration,
            activeSourceID: media.activeSourceID
           ) {
            waveformGeneration &+= 1
            waveformTask?.cancel()
            waveformTask = nil
            activeRequestManifestVersion = 0
            activeWaveformBaseKey = baseKey
            activeWaveformDuration = media.duration
            lastAttemptedWaveformBaseKey = baseKey
            lastAttemptedWaveformDuration = media.duration
            if isLoadingWaveform { isLoadingWaveform = false }
            waveformData = cachedWaveform
            referenceAudio = cachedAudio
            #if DEBUG
            waveformDebugSource = "WF: Cache"
            #endif
            updateBeatGrid(for: beatVideo, audio: cachedAudio, service: service)
            return
        }

        waveformGeneration &+= 1
        let generation = waveformGeneration
        let launchDuration = media.duration
        let playInfos = applicablePlayInfos(for: pageURL)
        // Play-info fetched for this video on an earlier page has not bumped the version yet.
        if manifestVersion == 0 && !playInfos.isEmpty { manifestVersion = 1 }
        let launchManifestVersion = observedManifests.isEmpty && playInfos.isEmpty ? 0 : manifestVersion
        waveformTask?.cancel()
        waveformTask = nil
        if referenceAudio != nil { referenceAudio = nil }
        // A cached waveform whose audio was evicted shows at once while the audio is fetched again.
        let keepsCachedWaveform = cachedWaveform != nil
        if let cachedWaveform {
            waveformData = cachedWaveform
        } else if waveformData != nil {
            waveformData = nil
        }
        #if DEBUG
        waveformDebugSource = keepsCachedWaveform ? "WF: Cache" : nil
        #endif
        isLoadingWaveform = !keepsCachedWaveform
        activeWaveformBaseKey = baseKey
        activeWaveformDuration = launchDuration
        lastAttemptedWaveformBaseKey = baseKey
        lastAttemptedWaveformDuration = launchDuration
        activeRequestManifestVersion = launchManifestVersion
        // A grid kept for the video shows with its waveform; analyzing one waits for the audio.
        updateBeatGrid(for: beatVideo, audio: nil, service: service)

        let controller = source.pageController
        let fetcher: WebBrowserInMemoryFetcher? = controller.map { pageController in
            { [weak pageController] url, headers, maxBytes in
                guard let pageController else { return nil }
                return await pageController.fetchInMemory(
                    url: url,
                    pageOriginURL: pageURL,
                    headers: headers,
                    maxBytes: maxBytes
                )
            }
        }

        let request = WebBrowserWaveformRequest(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc.isEmpty ? nil : media.mediaSrc,
            browserDuration: media.duration,
            observedManifests: observedManifests,
            observedPlayInfos: playInfos,
            fetcher: fetcher,
            activeSourceID: media.activeSourceID,
            sourceCount: media.sourceCount
        )

        waveformTask = Task.detached(priority: .utility) { [weak self] in
            // A waveform saved in an earlier session shows while the audio is fetched again.
            let showsStoredWaveform: Bool
            if !keepsCachedWaveform, let stored = service.storedWaveform(
                pageURL: pageURL,
                mediaSrc: request.mediaSrc,
                duration: launchDuration,
                activeSourceID: request.activeSourceID,
                sourceCount: request.sourceCount
            ) {
                showsStoredWaveform = await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled, self.waveformGeneration == generation else { return false }
                    self.waveformData = stored
                    self.isLoadingWaveform = false
                    #if DEBUG
                    self.waveformDebugSource = "WF: Disk"
                    #endif
                    return true
                }
            } else {
                showsStoredWaveform = false
            }
            let keepsShownWaveform = keepsCachedWaveform || showsStoredWaveform
            let result = await service.analyze(request)
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.waveformGeneration == generation,
                      Self.isSameWaveformVideo(
                        baseKey: baseKey,
                        duration: launchDuration,
                        targetBaseKey: self.activeWaveformBaseKey,
                        targetDuration: self.activeWaveformDuration
                      ) else {
                    return
                }
                self.isLoadingWaveform = false
                self.waveformTask = nil
                self.activeRequestManifestVersion = 0

                if result == nil && self.manifestVersion != launchManifestVersion {
                    self.activeWaveformBaseKey = nil
                    self.activeWaveformDuration = 0
                    self.lastAttemptedWaveformBaseKey = nil
                    self.lastAttemptedWaveformDuration = 0
                    if let source = self.source, let currentMedia = source.detectedMedia,
                       let currentPageURL = source.currentURL
                        ?? WebBrowserURLResolver.resolve(source.committedAddress) {
                        let currentBaseKey = Self.waveformBaseKey(
                            pageURL: currentPageURL,
                            mediaSrc: currentMedia.mediaSrc,
                            activeSourceID: currentMedia.activeSourceID
                        )
                        if Self.isSameWaveformVideo(
                            baseKey: currentBaseKey,
                            duration: currentMedia.duration,
                            targetBaseKey: baseKey,
                            targetDuration: launchDuration
                        ) {
                            self.updateWaveformAnalysis(isRoutedToDeck: true, service: service)
                            return
                        }
                    }
                }

                if let result {
                    self.waveformData = result.waveform
                    self.referenceAudio = result.referenceAudio
                    self.updateBeatGrid(for: beatVideo, audio: result.referenceAudio, service: service)
                } else if !keepsShownWaveform && self.waveformData != nil {
                    self.waveformData = nil
                }
                #if DEBUG
                let logHost = pageURL.host ?? "web"
                if let result {
                    self.waveformDebugSource = String(
                        format: "WF: %@ (%.1fs)",
                        result.source.debugLabel,
                        result.elapsedSeconds
                    )
                    print("[BrowserWaveform] Loaded via \(result.source.debugLabel) in \(String(format: "%.2fs", result.elapsedSeconds)) for \(logHost)")
                } else if keepsShownWaveform {
                    self.waveformDebugSource = showsStoredWaveform ? "WF: Disk (no audio)" : "WF: Cache (no audio)"
                    print("[BrowserWaveform] Audio unavailable for cached waveform on \(logHost)")
                } else {
                    self.waveformDebugSource = "WF: Failed"
                    print("[BrowserWaveform] Unavailable for \(logHost)")
                }
                #endif
            }
        }
    }

    // MARK: - Beat Grid

    /// The video a beat grid is looked up for, as the service names it.
    private struct BeatGridVideo {
        let baseKey: String
        let pageURL: URL
        let mediaSrc: String?
        let duration: Double
        let activeSourceID: Int
        let sourceCount: Int
    }

    /// Looks up the beat grid of the video the waveform shows, and analyzes `audio` (its
    /// reference audio) when none is kept. Moving to another video drops the previous grid.
    /// Without audio a kept grid is shown at once; when the audio comes, the grid is checked
    /// against it once and found again if it was kept for other audio under the same identity.
    private func updateBeatGrid(
        for video: BeatGridVideo,
        audio: WebBrowserReferenceAudio?,
        service: WebBrowserWaveformService
    ) {
        if let current = beatGridVideo,
           Self.isSameWaveformVideo(
            baseKey: video.baseKey,
            duration: video.duration,
            targetBaseKey: current.baseKey,
            targetDuration: current.duration
           ) {
            // The same video: keep its grid, or the lookup under way.
        } else {
            resetBeatGrid()
            beatGridVideo = video
        }
        beatGridService = service
        guard let analyzer = beatAnalyzer else { return }
        if let audio {
            guard audio !== beatGridCheckedAudio, audio !== beatGridTaskAudio else { return }
        } else {
            // Without audio only a kept grid can be found, once.
            guard beatGridCheckedAudio == nil, !didLookUpBeatGridWithoutAudio, beatGridTask == nil else { return }
        }
        beatGridTask?.cancel()
        beatGridGeneration &+= 1
        let generation = beatGridGeneration
        let steps = beatGridSteps
        beatGridTaskAudio = audio
        beatGridTask = Task.detached(priority: .utility) { [weak self] in
            let result = await service.beatGrid(
                pageURL: video.pageURL,
                mediaSrc: video.mediaSrc,
                duration: video.duration,
                activeSourceID: video.activeSourceID,
                sourceCount: video.sourceCount,
                audio: audio,
                analyzer: analyzer,
                willAnalyze: { [weak self] in
                    // None is kept for this audio: a grid shown meanwhile was found in other audio.
                    await MainActor.run { [weak self] in
                        guard let self, self.beatGridGeneration == generation, self.beatGrid != nil else { return }
                        self.beatGrid = nil
                    }
                }
            )
            let place = service.beatGridPlace(pageURL: video.pageURL, mediaSrc: video.mediaSrc,
                                              duration: video.duration, activeSourceID: video.activeSourceID)
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.beatGridGeneration == generation else { return }
                self.beatGridTask = nil
                self.beatGridTaskAudio = nil
                if let audio {
                    self.beatGridCheckedAudio = audio
                } else {
                    self.didLookUpBeatGridWithoutAudio = true
                }
                switch result {
                case .grid(let grid):
                    // A lookup that began before the tempo was halved or doubled here finds the grid as it was.
                    if self.beatGridSteps != steps, self.beatGrid != nil { break }
                    self.beatGridPlace = place
                    if self.beatGrid !== grid { self.beatGrid = grid }
                case .noRhythm:
                    if self.beatGrid != nil { self.beatGrid = nil }
                case .missing:
                    // Nothing kept yet (the audio's analysis follows), or the analysis failed after
                    // dropping a grid found in other audio.
                    break
                }
            }
        }
    }

    /// Halves or doubles the shown video's tempo and grid, for a video the analysis heard at
    /// twice or half its tempo, and keeps the change with its beats.
    func stepBeatGridTempo(doubling: Bool) {
        guard let grid = beatGrid, let next = grid.steppingTempo(doubling: doubling) else { return }
        beatGridSteps &+= 1
        beatGrid = next
        guard let service = beatGridService, let place = beatGridPlace,
              let stored = service.stepBeatGrid(to: next, at: place), let diskKey = place.diskKey else { return }
        let previous = beatGridSave
        beatGridSave = Task.detached(priority: .utility) {
            await previous?.value
            service.saveBeatGrid(stored, forKey: diskKey)
        }
    }

    /// Whether the beat grid is being looked up or analyzed.
    var isLookingUpBeatGrid: Bool { beatGridTask != nil }

    /// Stops a lookup or analysis no Deck needs now; the grid found so far stays.
    private func cancelBeatGridAnalysis() {
        guard beatGridTask != nil else { return }
        beatGridGeneration &+= 1
        beatGridTask?.cancel()
        beatGridTask = nil
        beatGridTaskAudio = nil
    }

    private func resetBeatGrid() {
        cancelBeatGridAnalysis()
        beatGridVideo = nil
        beatGridPlace = nil
        beatGridCheckedAudio = nil
        didLookUpBeatGridWithoutAudio = false
        if beatGrid != nil { beatGrid = nil }
    }
}
