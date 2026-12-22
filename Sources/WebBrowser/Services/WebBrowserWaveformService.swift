import CryptoKit
import Foundation

/// Analyzes waveforms for <=10-minute web browser videos in RAM. Only the finished waveform and
/// beat grid are saved to disk (`diskStore`), so a video opened again after a relaunch shows them
/// at once; the fetched media and decoded audio never touch the disk.
///
/// Strategy order:
/// 1. Browser-first (CEF observed HLS/DASH manifests, direct `<video src>`, Bilibili play-info
///    JSON), using the tab's in-memory zero-cache fetcher so logged-in / `yt-dlp`-unsupported
///    sites work quickly.
/// 2. Bundled `yt-dlp` + `deno` low-bitrate audio-only stdout pipe fallback for proprietary
///    streaming platforms (e.g. YouTube SABR) or oversized direct MP4s.
final class WebBrowserWaveformService: @unchecked Sendable {
    #if VJDECK_TESTING
    /// Tests that save pass their own store, so suites never restore each other's cues.
    static let shared = WebBrowserWaveformService()
    #else
    static let shared = WebBrowserWaveformService(diskStore: .shared)
    #endif

    static let maxDurationSeconds: Double = 600.0
    static let maxAudioPayloadBytes: Int = 50 * 1024 * 1024
    static let maxDirectMediaPayloadBytes: Int = 128 * 1024 * 1024
    static let maxManifestBytes: Int = 2 * 1024 * 1024
    static let maxConcurrentSegmentFetches: Int = 3
    static let targetSampleCount: Int = 5_000
    static let maxSessionCacheEntries: Int = 32
    /// Decoded audio is ~10 MB a minute, so only the most recent videos keep theirs.
    static let maxReferenceAudioCacheEntries: Int = 2

    /// Posted (on the clearing thread, object = the service) after `clearSessionCache()` so open
    /// tabs and Decks drop waveforms that were derived from the cleared session or disk.
    static let cacheDidClearNotification = Notification.Name("WebBrowserWaveformService.cacheDidClear")

    /// Wall-clock budget for one in-memory fetch: a base allowance plus ~2 MiB/s for the payload cap,
    /// so a stalled request cannot pin an analysis forever while large direct files still finish.
    static func inMemoryFetchTimeoutSeconds(forMaxBytes maxBytes: Int) -> Double {
        let payloadSeconds = Double(max(0, maxBytes)) / Double(2 * 1024 * 1024)
        return min(120.0, 15.0 + payloadSeconds)
    }

    typealias YTDLPAudioFetcher = @Sendable (_ pageURL: URL, _ maxBytes: Int) async -> Data?

    fileprivate struct CacheKey: Hashable {
        let pageURL: String
        let mediaSrc: String
        let activeSourceID: Int
        let roundedDuration: Int
    }

    private let cacheLock = NSLock()
    private var cache: [CacheKey: WaveformData] = [:]
    private var cacheOrder: [CacheKey] = []
    private var referenceAudioCache: [CacheKey: WebBrowserReferenceAudio] = [:]
    private var referenceAudioCacheOrder: [CacheKey] = []
    /// Beat grids looked up or analyzed this session (`.grid` or `.noRhythm`), with the
    /// fingerprint of the audio each was found in.
    /// With the key the grid is saved under on disk, if it is.
    private var beatGridCache: [CacheKey: (result: BeatGridCacheResult, audioFingerprint: String, diskKey: String?)] = [:]
    private var beatGridCacheOrder: [CacheKey] = []
    /// Where each cached waveform with audio was saved: the beat grid analyzed from that audio is
    /// saved under the same key, so it is kept only where the waveform is.
    private var diskKeys: [CacheKey: String] = [:]
    /// Bumped by `clearSessionCache()`; analyses that started before a clear never store results.
    private var cacheGeneration: UInt64 = 0

    private let ytDLPFetcher: YTDLPAudioFetcher
    let targetSampleCount: Int
    /// Where waveforms (and the tabs' cue state) are saved; nil keeps everything in RAM.
    let diskStore: WebBrowserVideoStore?

    init(
        ytDLPFetcher: YTDLPAudioFetcher? = nil,
        targetSampleCount: Int = WebBrowserWaveformService.targetSampleCount,
        diskStore: WebBrowserVideoStore? = nil
    ) {
        self.ytDLPFetcher = ytDLPFetcher ?? { pageURL, maxBytes in
            await Self.defaultYTDLPFetcher(pageURL: pageURL, maxBytes: maxBytes)
        }
        self.targetSampleCount = targetSampleCount
        self.diskStore = diskStore
    }

    static func isEligible(duration: Double, isLive: Bool, isAdPlaying: Bool, isVideo: Bool) -> Bool {
        isVideo && !isLive && !isAdPlaying && duration.isFinite && duration > 0 && duration <= maxDurationSeconds
    }

    static func isDurationCompatible(decoded: Double, browser: Double) -> Bool {
        guard decoded.isFinite, browser.isFinite, decoded > 0, browser > 0 else { return false }
        let tolerance = max(2.5, browser * 0.06)
        return abs(decoded - browser) <= tolerance
    }

    static func cacheKey(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        activeSourceID: Int = 0
    ) -> String {
        let normalizedPage = stripFragment(from: pageURL).absoluteString
        let isHTTPMedia = directHTTPMediaURL(from: mediaSrc) != nil
        let normalizedSrc = isHTTPMedia ? stripFragment(from: mediaSrc ?? "") : ""
        let scopedSourceID = isHTTPMedia ? 0 : activeSourceID
        let roundedDuration = safeRoundedDuration(duration)
        if scopedSourceID != 0 {
            return "\(normalizedPage)|\(normalizedSrc)|src:\(scopedSourceID)|\(roundedDuration)"
        }
        return "\(normalizedPage)|\(normalizedSrc)|\(roundedDuration)"
    }

    func cachedWaveform(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        activeSourceID: Int = 0
    ) -> WaveformData? {
        guard duration.isFinite, duration > 0 else { return nil }
        let key = makeCacheKey(
            pageURL: pageURL,
            mediaSrc: mediaSrc,
            duration: duration,
            activeSourceID: activeSourceID
        )
        return lookupCache(key)
    }

    /// The waveform saved on disk in an earlier session (or this one), also kept in RAM from then
    /// on. Reads the disk: call it off the main thread.
    func storedWaveform(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        activeSourceID: Int = 0,
        sourceCount: Int = 1
    ) -> WaveformData? {
        guard let diskStore,
              let identity = WebBrowserVideoIdentity(
                pageURL: pageURL,
                mediaSrc: mediaSrc,
                duration: duration,
                sourceCount: sourceCount
              ) else {
            return nil
        }
        let generation = currentCacheGeneration()
        guard let waveform = diskStore.waveform(forKeys: identity.lookupKeys, duration: duration) else { return nil }
        let key = makeCacheKey(
            pageURL: pageURL,
            mediaSrc: mediaSrc,
            duration: duration,
            activeSourceID: activeSourceID
        )
        cacheLock.lock()
        defer { cacheLock.unlock() }
        // Read before a clear finished removing it.
        guard generation == cacheGeneration else { return nil }
        if cache[key] == nil {
            insertWaveformLocked(waveform, for: key)
        }
        return waveform
    }

    /// The decoded audio of a cached waveform, while it is still kept (see
    /// `maxReferenceAudioCacheEntries`).
    func cachedReferenceAudio(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        activeSourceID: Int = 0
    ) -> WebBrowserReferenceAudio? {
        guard duration.isFinite, duration > 0 else { return nil }
        let key = makeCacheKey(
            pageURL: pageURL,
            mediaSrc: mediaSrc,
            duration: duration,
            activeSourceID: activeSourceID
        )
        return lookupReferenceAudio(key)
    }

    func clearSessionCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheOrder.removeAll()
        referenceAudioCache.removeAll()
        referenceAudioCacheOrder.removeAll()
        beatGridCache.removeAll()
        beatGridCacheOrder.removeAll()
        diskKeys.removeAll()
        cacheGeneration &+= 1
        // Under the lock: a waveform stored just before the clear is queued ahead of the removal.
        diskStore?.removeAll()
        cacheLock.unlock()
        NotificationCenter.default.post(name: Self.cacheDidClearNotification, object: self)
    }

    /// A video's beat grid: the one kept this session or saved on disk, or else one analyzed from
    /// `audio` (the video's reference audio) and kept. With audio, only a grid found in the same
    /// audio counts: the video's identity can also name another video the page played before.
    /// `.missing` when none is kept and there is no audio, or the analysis failed or was
    /// cancelled. `willAnalyze` runs when none is kept for `audio`, before it is analyzed.
    /// Reads the disk: call it off the main thread.
    func beatGrid(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        activeSourceID: Int = 0,
        sourceCount: Int = 1,
        audio: WebBrowserReferenceAudio?,
        analyzer: any BeatAnalyzing,
        willAnalyze: (@Sendable () async -> Void)? = nil
    ) async -> BeatGridCacheResult {
        guard duration.isFinite, duration > 0 else { return .missing }
        let generation = currentCacheGeneration()
        let key = makeCacheKey(
            pageURL: pageURL,
            mediaSrc: mediaSrc,
            duration: duration,
            activeSourceID: activeSourceID
        )
        let fingerprint = audio.map(Self.audioFingerprint)
        if let kept = lookupBeatGrid(key), fingerprint == nil || kept.audioFingerprint == fingerprint {
            return kept.result
        }
        if let diskStore,
           let identity = WebBrowserVideoIdentity(
            pageURL: pageURL,
            mediaSrc: mediaSrc,
            duration: duration,
            sourceCount: sourceCount
           ),
           let (diskKey, stored) = diskStore.keyedBeatGrid(forKeys: identity.lookupKeys, audioFingerprint: fingerprint) {
            let result = BeatGrid(stored.record).map(BeatGridCacheResult.grid) ?? .noRhythm
            storeBeatGrid(result, audioFingerprint: stored.audioFingerprint, savedUnder: diskKey, for: key,
                          generation: generation)
            return result
        }
        guard let audio, let fingerprint, !Task.isCancelled else { return .missing }
        await willAnalyze?()
        guard !Task.isCancelled,
              let record = try? await BeatGridAnalysis.record(
                for: AnalysisAudio(mono: audio.samples),
                analyzer: analyzer
              ) else {
            return .missing
        }
        let result = BeatGrid(record).map(BeatGridCacheResult.grid) ?? .noRhythm
        return storeBeatGrid(result, audioFingerprint: fingerprint, saving: record, for: key, generation: generation)
    }

    /// Names decoded audio by its content. Every 64th sample and the length are enough to tell
    /// two videos' audio apart; the same decode gives the same name.
    static func audioFingerprint(_ audio: WebBrowserReferenceAudio) -> String {
        let samples = audio.samples
        var hasher = SHA256()
        withUnsafeBytes(of: UInt64(samples.count).littleEndian) { hasher.update(bufferPointer: $0) }
        let strided = stride(from: 0, to: samples.count, by: 64).map { samples[$0] }
        strided.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func analyze(_ request: WebBrowserWaveformRequest) async -> WebBrowserWaveformAnalysisResult? {
        guard !Task.isCancelled,
              request.browserDuration.isFinite,
              request.browserDuration > 0,
              request.browserDuration <= Self.maxDurationSeconds else {
            return nil
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let generation = currentCacheGeneration()
        let key = makeCacheKey(
            pageURL: request.pageURL,
            mediaSrc: request.mediaSrc,
            duration: request.browserDuration,
            activeSourceID: request.activeSourceID
        )
        // Where the analyzed waveform is saved (see `WebBrowserVideoIdentity`).
        let diskKey = diskStore == nil ? nil : WebBrowserVideoIdentity(
            pageURL: request.pageURL,
            mediaSrc: request.mediaSrc,
            duration: request.browserDuration,
            sourceCount: request.sourceCount
        )?.storageKey
        // Manifests, play-info and yt-dlp describe the page, not one of its videos: with several
        // on it, the audio may be another video's (a muted preview of the same length), so only
        // the selected video's own file is saved.
        let pageAudioDiskKey = request.sourceCount > 1 ? nil : diskKey
        // A waveform whose audio was evicted is analyzed again, for Auto Sync.
        if let cached = lookupCache(key), let audio = lookupReferenceAudio(key) {
            return WebBrowserWaveformAnalysisResult(
                waveform: cached,
                referenceAudio: audio,
                source: .cache,
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
            )
        }

        var sawDRMManifest = false

        // Strategy B-1: Observed standard HLS / DASH manifests from CEF.
        if let fetcher = request.fetcher, !request.observedManifests.isEmpty {
            let outcome = await tryObservedManifests(
                request.observedManifests,
                browserDuration: request.browserDuration,
                fetcher: fetcher
            )
            switch outcome {
            case .success(let result):
                storeCache(result.waveform, audio: result.referenceAudio, for: key, diskKey: pageAudioDiskKey, generation: generation)
                return WebBrowserWaveformAnalysisResult(
                    waveform: result.waveform,
                    referenceAudio: result.referenceAudio,
                    source: result.source,
                    elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                )
            case .drmProtected:
                sawDRMManifest = true
            case .unavailable:
                break
            }
        }
        guard !Task.isCancelled else { return nil }

        // Strategy B-2: Direct HTTP(S) <video src="https://..."> within payload cap.
        // Still try direct media even if an observed manifest reported DRM (e.g., unrelated ad/preview).
        if let fetcher = request.fetcher,
           let directURL = Self.directHTTPMediaURL(from: request.mediaSrc) {
            if let analyzed = await tryDirectMedia(
                url: directURL,
                referer: request.pageURL,
                browserDuration: request.browserDuration,
                fetcher: fetcher
            ) {
                storeCache(analyzed, for: key, diskKey: diskKey, generation: generation)
                return WebBrowserWaveformAnalysisResult(
                    analyzed: analyzed,
                    source: .browserDirectMedia,
                    elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                )
            }
        }
        guard !Task.isCancelled else { return nil }

        // Strategy B-3: Bilibili play-info JSON (`window.__playinfo__` / captured `playurl` API).
        if let fetcher = request.fetcher, !request.observedPlayInfos.isEmpty,
           let analyzed = await tryBilibiliPlayInfo(
               request.observedPlayInfos,
               pageURL: request.pageURL,
               browserDuration: request.browserDuration,
               fetcher: fetcher
           ) {
            storeCache(analyzed, for: key, diskKey: pageAudioDiskKey, generation: generation)
            return WebBrowserWaveformAnalysisResult(
                analyzed: analyzed,
                source: .browserBilibili,
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
            )
        }
        guard !Task.isCancelled else { return nil }

        // Confirmed DRM on a duration-compatible manifest: skip yt-dlp fallback.
        if sawDRMManifest {
            return nil
        }

        // Strategy A: Bundled yt-dlp + deno low-bitrate audio-only stdout pipe fallback.
        if let scheme = request.pageURL.scheme?.lowercased(),
           scheme == "https" || scheme == "http",
           let audioData = await ytDLPFetcher(request.pageURL, Self.maxAudioPayloadBytes),
           !Task.isCancelled {
            if let analyzed = decodeAndBuildWaveform(
                from: audioData,
                browserDuration: request.browserDuration
            ) {
                storeCache(analyzed, for: key, diskKey: pageAudioDiskKey, generation: generation)
                return WebBrowserWaveformAnalysisResult(
                    analyzed: analyzed,
                    source: .ytDLPFallback,
                    elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                )
            }
        }

        return nil
    }

    // MARK: - Decoding & Waveform Extraction

    func decodeAndBuildWaveform(from data: Data, browserDuration: Double) -> WebBrowserAnalyzedAudio? {
        guard !Task.isCancelled,
              let decoded = try? InMemoryAudioDecoder.decodeMonoPCM(from: data),
              !Task.isCancelled,
              Self.isDurationCompatible(decoded: decoded.duration, browser: browserDuration) else {
            return nil
        }
        return analyzedAudio(from: decoded)
    }

    /// Keeps the decoded samples next to the waveform drawn from them, with the levels that
    /// effects react to (#131): the waveform's few bins span too much of a long video for a hit.
    func analyzedAudio(from decoded: InMemoryAudioDecoder.DecodedAudio) -> WebBrowserAnalyzedAudio? {
        guard let waveform = WaveformExtractor().generateWaveform(
            from: decoded.samples,
            duration: decoded.duration,
            targetSampleCount: targetSampleCount
        ) else {
            return nil
        }
        let levels = WaveformExtractor().generateDetail(from: decoded.samples, duration: decoded.duration)
        // Cut short by a cancel, it has no levels, and must not be cached as a sound without any.
        guard !Task.isCancelled else { return nil }
        return WebBrowserAnalyzedAudio(
            waveform: waveform,
            referenceAudio: WebBrowserReferenceAudio(samples: decoded.samples, levels: levels)
        )
    }

    // MARK: - Session Cache

    static func stripFragment(from url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url
        }
        components.fragment = nil
        return components.url ?? url
    }

    static func stripFragment(from urlString: String) -> String {
        if let url = URL(string: urlString) {
            return stripFragment(from: url).absoluteString
        }
        if let hashIndex = urlString.firstIndex(of: "#") {
            return String(urlString[..<hashIndex])
        }
        return urlString
    }

    private static func safeRoundedDuration(_ duration: Double) -> Int {
        guard duration.isFinite else { return -1 }
        let clamped = max(Double(Int.min / 2), min(Double(Int.max / 2), duration.rounded()))
        return Int(clamped)
    }

    private func makeCacheKey(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        activeSourceID: Int = 0
    ) -> CacheKey {
        let normalizedPage = Self.stripFragment(from: pageURL).absoluteString
        let isHTTPMedia = Self.directHTTPMediaURL(from: mediaSrc) != nil
        let normalizedSrc = isHTTPMedia ? Self.stripFragment(from: mediaSrc ?? "") : ""
        let scopedSourceID = isHTTPMedia ? 0 : activeSourceID
        return CacheKey(
            pageURL: normalizedPage,
            mediaSrc: normalizedSrc,
            activeSourceID: scopedSourceID,
            roundedDuration: Self.safeRoundedDuration(duration)
        )
    }

    private func lookupCache(_ key: CacheKey) -> WaveformData? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let value = cache[key] else { return nil }
        if let idx = cacheOrder.firstIndex(of: key) {
            cacheOrder.remove(at: idx)
            cacheOrder.append(key)
        }
        return value
    }

    private func currentCacheGeneration() -> UInt64 {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cacheGeneration
    }

    private func lookupReferenceAudio(_ key: CacheKey) -> WebBrowserReferenceAudio? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let value = referenceAudioCache[key] else { return nil }
        if let idx = referenceAudioCacheOrder.firstIndex(of: key) {
            referenceAudioCacheOrder.remove(at: idx)
            referenceAudioCacheOrder.append(key)
        }
        return value
    }

    /// Caller holds `cacheLock`.
    private func insertWaveformLocked(_ waveform: WaveformData, for key: CacheKey) {
        cache[key] = waveform
        if let idx = cacheOrder.firstIndex(of: key) {
            cacheOrder.remove(at: idx)
        }
        cacheOrder.append(key)
        while cacheOrder.count > Self.maxSessionCacheEntries {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
            referenceAudioCache.removeValue(forKey: evicted)
            referenceAudioCacheOrder.removeAll { $0 == evicted }
            diskKeys.removeValue(forKey: evicted)
        }
    }

    /// Where a video's beat grid is kept: its entry this session, and the key it is saved under
    /// on disk, if it is, with the fingerprint of the audio it was found in.
    struct BeatGridPlace: Equatable, Sendable {
        fileprivate let cacheKey: CacheKey
        let diskKey: String?
        let audioFingerprint: String
    }

    /// Where the grid `beatGrid(...)` last kept for the video is. Nil when none is kept.
    func beatGridPlace(pageURL: URL, mediaSrc: String?, duration: Double, activeSourceID: Int = 0) -> BeatGridPlace? {
        let key = makeCacheKey(pageURL: pageURL, mediaSrc: mediaSrc, duration: duration, activeSourceID: activeSourceID)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let kept = beatGridCache[key] else { return nil }
        return BeatGridPlace(cacheKey: key, diskKey: kept.diskKey, audioFingerprint: kept.audioFingerprint)
    }

    /// Keeps `grid`, a grid kept at `place` with its tempo halved or doubled, in place of every
    /// grid of the same analysis kept there this session, also under another address of the same
    /// video. The last step wins, as the tab that took it shows. Returns what to save under
    /// `place.diskKey`, even when the session no longer keeps it; nil for a grid kept only this session.
    func stepBeatGrid(to grid: BeatGrid, at place: BeatGridPlace) -> WebBrowserVideoStore.StoredBeatGrid? {
        guard let record = grid.record else { return nil }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        for (key, kept) in beatGridCache {
            let samePlace = key == place.cacheKey
                || (place.diskKey != nil && kept.diskKey == place.diskKey && kept.audioFingerprint == place.audioFingerprint)
            guard samePlace, case .grid(let keptGrid) = kept.result, let keptRecord = keptGrid.record,
                  keptRecord.isSameAnalysis(as: record) else { continue }
            beatGridCache[key] = (.grid(grid), kept.audioFingerprint, kept.diskKey)
        }
        guard place.diskKey != nil else { return nil }
        return WebBrowserVideoStore.StoredBeatGrid(audioFingerprint: place.audioFingerprint, record: record)
    }

    /// Saves a grid `stepBeatGrid` handed back. Encodes it: call it off the main thread.
    func saveBeatGrid(_ grid: WebBrowserVideoStore.StoredBeatGrid, forKey diskKey: String) {
        diskStore?.saveBeatGrid(grid, forKey: diskKey)
    }

    private func lookupBeatGrid(_ key: CacheKey) -> (result: BeatGridCacheResult, audioFingerprint: String)? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let value = beatGridCache[key] else { return nil }
        if let idx = beatGridCacheOrder.firstIndex(of: key) {
            beatGridCacheOrder.remove(at: idx)
            beatGridCacheOrder.append(key)
        }
        return (value.result, value.audioFingerprint)
    }

    /// Keeps a beat grid in RAM, and saves an analyzed one (`record`) where the waveform drawn
    /// from the same audio was saved; `savedUnder` names the key of one read from disk. Returns
    /// the grid to show: an analysis that ends after another tab's for the same audio keeps that
    /// one, whose tempo may have been halved or doubled meanwhile.
    @discardableResult
    private func storeBeatGrid(
        _ result: BeatGridCacheResult,
        audioFingerprint: String,
        saving record: BeatGridRecord? = nil,
        savedUnder savedKey: String? = nil,
        for key: CacheKey,
        generation: UInt64
    ) -> BeatGridCacheResult {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard generation == cacheGeneration else { return result }
        let diskKey = record == nil ? savedKey : diskKeys[key]
        var result = result
        var record = record
        // Another tab's analysis of the same audio, here or under another address of the video,
        // ended first and may have been stepped since: it stays.
        if record != nil, let kept = beatGridCache.first(where: { entry in
            guard entry.value.audioFingerprint == audioFingerprint, case .grid = entry.value.result else { return false }
            return entry.key == key || (diskKey != nil && entry.value.diskKey == diskKey)
        })?.value {
            result = kept.result
            record = nil
        }
        beatGridCache[key] = (result, audioFingerprint, diskKey)
        if let idx = beatGridCacheOrder.firstIndex(of: key) {
            beatGridCacheOrder.remove(at: idx)
        }
        beatGridCacheOrder.append(key)
        while beatGridCacheOrder.count > Self.maxSessionCacheEntries {
            beatGridCache.removeValue(forKey: beatGridCacheOrder.removeFirst())
        }
        if let record, let diskKey {
            diskStore?.saveBeatGrid(
                WebBrowserVideoStore.StoredBeatGrid(audioFingerprint: audioFingerprint, record: record),
                forKey: diskKey
            )
        }
        return result
    }

    private func storeCache(
        _ analyzed: WebBrowserAnalyzedAudio,
        for key: CacheKey,
        diskKey: String?,
        generation: UInt64
    ) {
        storeCache(analyzed.waveform, audio: analyzed.referenceAudio, for: key, diskKey: diskKey, generation: generation)
    }

    private func storeCache(
        _ waveform: WaveformData,
        audio: WebBrowserReferenceAudio?,
        for key: CacheKey,
        diskKey: String?,
        generation: UInt64
    ) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        // A clear happened while this analysis ran: its result belongs to the cleared session.
        guard generation == cacheGeneration else { return }
        insertWaveformLocked(waveform, for: key)
        if let diskKey {
            diskStore?.saveWaveform(waveform, forKey: diskKey)
        }

        guard let audio else { return }
        diskKeys[key] = diskKey
        referenceAudioCache[key] = audio
        if let idx = referenceAudioCacheOrder.firstIndex(of: key) {
            referenceAudioCacheOrder.remove(at: idx)
        }
        referenceAudioCacheOrder.append(key)
        while referenceAudioCacheOrder.count > Self.maxReferenceAudioCacheEntries {
            referenceAudioCache.removeValue(forKey: referenceAudioCacheOrder.removeFirst())
        }
    }
}
