import Combine
import Foundation
import os

@MainActor
final class WaveformViewModel: ObservableObject {
    @Published var waveformData: WaveformData?
    @Published var isLoading: Bool = false
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: Int = 0
    private var rawWaveformData: WaveformData?
    /// Tracks whose levels could not be saved this session (a full disk): analyzing
    /// them on every load would not save them either, so they draw their peaks.
    private nonisolated static let unsavedLevels = OSAllocatedUnfairLock(initialState: Set<URL>())
    private var settingsObserver: AnyCancellable?
    /// Finds a track's beats when its cache has none; nil where the system has no
    /// analysis, and the deck draws no grid.
    var beatAnalyzer: (any BeatAnalyzing)? = BeatAnalyzers.system
    private var beatTask: Task<Void, Never>?
    /// The loaded track's grid, given to every waveform shown for it.
    private var beatGrid: BeatGrid?
    /// Where `beatGrid` is kept, named when the track loaded.
    private var beatGridFile: URL?
    /// The last save of a halved or doubled tempo: each waits for the one before.
    private var beatGridSave: Task<Void, Never>?

    /// Currently loaded source URL (for marker save)
    private(set) var currentSourceURL: URL?

    /// The file `restoreSaved` read, until `loadWaveform` takes over.
    private var restored: (file: URL, samples: WaveformData?)?

    /// Callback to restore cached markers when waveform is loaded from cache
    var cachedMarkersCallback: (([Double]) -> Void)?

    /// Restores all eight slots, including empty slots, on every media load.
    var cachedHotCuesCallback: (([Double?]) -> Void)?

    /// Callback to restore cached cue point; fires on every load (nil = no saved cue)
    var cachedCueCallback: ((Double?) -> Void)?

    /// Restores the saved playback range on every load (nil = whole file).
    var cachedPlaybackRangeCallback: ((PlaybackRange?) -> Void)?

    init() {
        settingsObserver = AppSettings.shared.$normalizeAudio
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let raw = self.rawWaveformData else { return }
                    self.waveformData = self.applyNormalize(raw)
                }
            }
    }

    func clear() {
        restored = nil
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        beatTask?.cancel()
        beatTask = nil
        beatGrid = nil
        beatGridFile = nil
        waveformData = nil
        rawWaveformData = nil
        isLoading = false
        currentSourceURL = nil
    }

    /// Restores what the cache has kept of `file`, its cues and its waveform, as soon as its video
    /// can be played. `loadWaveform` follows once its audio is there.
    func restoreSaved(for file: URL) {
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        loadTask = nil
        beatTask?.cancel()
        beatTask = nil
        beatGrid = nil
        beatGridFile = nil
        isLoading = true
        currentSourceURL = file
        var saved = readSaved(for: file)
        restored = (file, saved)
        saved?.detailPending = true
        rawWaveformData = saved
        waveformData = saved.map(applyNormalize)
        guard let saved else { return }
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let detail = WaveformCache.loadDetail(for: file), !Task.isCancelled else { return }
            var shown = saved
            shown.detail = detail
            shown.detailPending = false
            await self?.show(shown, generation: generation, cacheURL: file, finished: true)
        }
    }

    /// Reads the saved waveform of `file`, and hands on its cues.
    private func readSaved(for file: URL) -> WaveformData? {
        let cached = WaveformCache.loadIncludingPendingMetadata(for: file)
        if let entry = cached.entry {
            print("[Waveform] cache hit: samples=\(entry.waveform.samples.count), markers=\(entry.markers.count)")
            cachedMarkersCallback?(entry.markers)
            cachedHotCuesCallback?(entry.hotCues)
            cachedCueCallback?(entry.cuePoint)
            cachedPlaybackRangeCallback?(entry.playbackRange)
            return entry.waveform
        }
        let pending = cached.pending
        if let markers = pending.markers { cachedMarkersCallback?(markers) }
        cachedHotCuesCallback?(pending.hotCues ?? HotCueSlots.empty)
        cachedCueCallback?(pending.hasCuePoint ? pending.cuePoint : nil)
        cachedPlaybackRangeCallback?(pending.hasPlaybackRange ? pending.playbackRange : nil)
        return nil
    }

    /// Load waveform from audio/video URL; cacheKey is the original file URL for cache lookup
    func loadWaveform(from url: URL, cacheKey originalURL: URL? = nil) {
        let cacheURL = originalURL ?? url
        // The same track again, its audio now from another file: its levels stay.
        let loadedLevels = currentSourceURL == cacheURL ? rawWaveformData?.detail : nil
        let loadedGrid = currentSourceURL == cacheURL ? beatGrid : nil
        let loadedGridFile = loadedGrid == nil ? nil : beatGridFile
        print("[Waveform] loadWaveform called for: \(url.lastPathComponent) (cache key: \(cacheURL.lastPathComponent))")
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        loadTask = nil
        beatTask?.cancel()
        beatTask = nil
        beatGrid = loadedGrid
        beatGridFile = loadedGridFile
        waveformData = nil
        rawWaveformData = nil
        isLoading = true
        currentSourceURL = cacheURL

        // Cues and peaks come from the cache at once; the strip's levels follow
        // from their own file, read off the main thread.
        // Those restored when the video was ready are not read, or handed on, again:
        // the cues may have been edited since.
        let cachedSamples: WaveformData?
        if let restored, restored.file == cacheURL {
            cachedSamples = restored.samples
        } else {
            cachedSamples = readSaved(for: cacheURL)
        }
        restored = nil
        if var peaks = cachedSamples {
            peaks.detail = loadedLevels
            peaks.detailPending = loadedLevels == nil
            rawWaveformData = peaks
            waveformData = applyNormalize(peaks)
            if loadedLevels != nil {
                isLoading = false
                loadBeatGrid(from: url, cacheURL: cacheURL, generation: generation, after: nil)
                return
            }
        }

        loadTask = Task.detached(priority: .userInitiated) { [weak self, url, cacheURL, generation] in
            if var cached = cachedSamples, let detail = WaveformCache.loadDetail(for: cacheURL) {
                cached.detail = detail
                await self?.show(cached, generation: generation, cacheURL: cacheURL, finished: true)
                return
            }
            // No levels yet, or from an older analysis: show the cached peaks while
            // the audio is analyzed again. The cues stay in the cache entry.
            if let cachedSamples {
                let unsaved = WaveformViewModel.unsavedLevels.withLock { $0.contains(cacheURL) }
                await self?.show(cachedSamples, generation: generation, cacheURL: cacheURL, finished: unsaved)
                if unsaved { return }
            }
            let data = await WaveformViewModel.analyze(url, cacheURL: cacheURL)
            guard !Task.isCancelled else { return }

            guard let shown = data ?? cachedSamples else {
                await self?.show(nil, generation: generation, cacheURL: cacheURL, finished: true)
                return
            }
            await self?.show(shown, generation: generation, cacheURL: cacheURL, finished: true)
        }
        loadBeatGrid(from: url, cacheURL: cacheURL, generation: generation, after: loadTask)
    }

    /// Analyzes the audio and saves its waveform and levels under the original file. Nil when it
    /// was cancelled or found no audio.
    nonisolated static func analyze(_ url: URL, cacheURL: URL) async -> WaveformData? {
        let data = await WaveformExtractor().extract(from: url, targetSampleCount: 5000)
        guard !Task.isCancelled else { return nil }
        print("[Waveform] extract result: \(data == nil ? "nil" : "samples=\(data!.samples.count)")")

        // Save to cache (using original file URL as key)
        if let data {
            WaveformCache.saveWaveform(data, for: cacheURL)
            if let detail = data.detail, !WaveformCache.saveDetail(detail, for: cacheURL) {
                unsavedLevels.withLock { _ = $0.insert(cacheURL) }
                print("[Waveform] could not save levels; the track draws its peaks until relaunch")
            }
        }

        // Synthetic PCM URLs are shared in-memory handles for waveform, sync,
        // and player audio. The player owns their lifetime and evicts them
        // during cleanup; waveform must not remove them after its own read.
        if !AudioUtils.isSyntheticPCMURL(url) {
            AudioUtils.clearPCMCache(for: url)
        }
        return data
    }

    /// Reads the track's beats from the cache, or finds them once its levels are
    /// done: the two read the same decoded audio, and the levels come first.
    private func loadBeatGrid(from url: URL, cacheURL: URL, generation: Int, after levels: Task<Void, Never>?) {
        guard let analyzer = beatAnalyzer, beatGrid == nil else { return }
        beatTask = Task.detached(priority: .utility) { [weak self, url, cacheURL, generation] in
            let file = WaveformCache.beatGridFile(for: cacheURL)
            switch WaveformCache.loadBeatGrid(from: file) {
            case .grid(let grid):
                await self?.showBeatGrid(grid, file: file, generation: generation, cacheURL: cacheURL)
                return
            case .noRhythm:
                return
            case .missing:
                break
            }
            await levels?.value
            guard !Task.isCancelled, let audio = await AudioUtils.analysisAudio(from: url) else { return }
            let record = try? await BeatGridAnalysis.record(for: audio, analyzer: analyzer)
            // As after the levels: only the player evicts a synthetic URL's PCM.
            if !AudioUtils.isSyntheticPCMURL(url) {
                AudioUtils.clearPCMCache(for: url)
            }
            // A failed analysis is not saved, so the next load tries again.
            guard let record, !Task.isCancelled else { return }
            // Another deck may have found the same track's beats meanwhile and had its tempo
            // halved or doubled: that grid stays.
            if case .grid(let kept) = WaveformCache.loadBeatGrid(from: file) {
                await self?.showBeatGrid(kept, file: file, generation: generation, cacheURL: cacheURL)
                return
            }
            WaveformCache.saveBeatGrid(record, to: file)
            guard let grid = BeatGrid(record) else { return }
            print("[Waveform] beat grid: \(String(format: "%.2f", grid.bpm)) BPM, \(grid.times.count) lines")
            await self?.showBeatGrid(grid, file: file, generation: generation, cacheURL: cacheURL)
        }
    }

    private func showBeatGrid(_ grid: BeatGrid, file: URL, generation: Int, cacheURL: URL) {
        guard loadGeneration == generation, currentSourceURL == cacheURL else { return }
        beatGrid = grid
        beatGridFile = file
        beatTask = nil
        if let raw = rawWaveformData {
            waveformData = applyNormalize(raw)
        }
    }

    /// Halves or doubles the loaded track's tempo and grid, for a track the analysis heard at
    /// twice or half its tempo, and keeps the change with its beats.
    func stepBeatGridTempo(doubling: Bool) {
        guard let file = beatGridFile, let next = beatGrid?.steppingTempo(doubling: doubling),
              let record = next.record else { return }
        beatGrid = next
        if let raw = rawWaveformData {
            waveformData = applyNormalize(raw)
        }
        let previous = beatGridSave
        beatGridSave = Task.detached(priority: .utility) {
            await previous?.value
            WaveformCache.saveBeatGrid(record, to: file)
        }
    }

    private func show(_ data: WaveformData?, generation: Int, cacheURL: URL, finished: Bool) {
        guard loadGeneration == generation, currentSourceURL == cacheURL else { return }
        rawWaveformData = data
        waveformData = data.map(applyNormalize)
        if finished {
            isLoading = false
            loadTask = nil
        }
    }

    /// Clamp to [0,1] and optionally peak-normalize waveform samples
    private func applyNormalize(_ data: WaveformData) -> WaveformData {
        let clamped = data.samples.map { min(abs($0), 1.0) }
        let normalize = AppSettings.shared.normalizeAudio
        var detailGain: Float = 1
        if normalize, let peak = data.detail?.peak, peak > 1e-6, peak < 1.0 - 1e-6 {
            detailGain = 1 / peak
        }
        if normalize, let peak = clamped.max(), peak > 1e-6, peak < 1.0 - 1e-6 {
            let scale = 1.0 / peak
            return WaveformData(samples: clamped.map { $0 * scale }, bands: data.bands, sampleRate: data.sampleRate,
                                duration: data.duration, detail: data.detail, detailGain: detailGain,
                                detailPending: data.detailPending, beatGrid: beatGrid)
        }
        return WaveformData(samples: clamped, bands: data.bands, sampleRate: data.sampleRate, duration: data.duration,
                            detail: data.detail, detailGain: detailGain, detailPending: data.detailPending,
                            beatGrid: beatGrid)
    }
}
