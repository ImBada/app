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
    private static let unsavedLevels = OSAllocatedUnfairLock(initialState: Set<URL>())
    private var settingsObserver: AnyCancellable?

    /// Currently loaded source URL (for marker save)
    private(set) var currentSourceURL: URL?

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
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        waveformData = nil
        rawWaveformData = nil
        isLoading = false
        currentSourceURL = nil
    }

    /// Load waveform from audio/video URL; cacheKey is the original file URL for cache lookup
    func loadWaveform(from url: URL, cacheKey originalURL: URL? = nil) {
        let cacheURL = originalURL ?? url
        // The same track again, its audio now from another file: its levels stay.
        let loadedLevels = currentSourceURL == cacheURL ? rawWaveformData?.detail : nil
        print("[Waveform] loadWaveform called for: \(url.lastPathComponent) (cache key: \(cacheURL.lastPathComponent))")
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        loadTask = nil
        waveformData = nil
        rawWaveformData = nil
        isLoading = true
        currentSourceURL = cacheURL

        // Cues and peaks come from the cache at once; the strip's levels follow
        // from their own file, read off the main thread.
        let cachedWaveform = WaveformCache.loadIncludingPendingMetadata(for: cacheURL)
        let cachedSamples = cachedWaveform.entry?.waveform
        if let cached = cachedWaveform.entry {
            print("[Waveform] cache hit: samples=\(cached.waveform.samples.count), markers=\(cached.markers.count)")
            cachedMarkersCallback?(cached.markers)
            cachedHotCuesCallback?(cached.hotCues)
            cachedCueCallback?(cached.cuePoint)
            cachedPlaybackRangeCallback?(cached.playbackRange)
            var peaks = cached.waveform
            peaks.detail = loadedLevels
            peaks.detailPending = loadedLevels == nil
            rawWaveformData = peaks
            waveformData = applyNormalize(peaks)
            if loadedLevels != nil {
                isLoading = false
                return
            }
        } else {
            if let markers = cachedWaveform.pending.markers {
                cachedMarkersCallback?(markers)
            }
            cachedHotCuesCallback?(cachedWaveform.pending.hotCues ?? HotCueSlots.empty)
            cachedCueCallback?(cachedWaveform.pending.hasCuePoint ? cachedWaveform.pending.cuePoint : nil)
            cachedPlaybackRangeCallback?(
                cachedWaveform.pending.hasPlaybackRange ? cachedWaveform.pending.playbackRange : nil
            )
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
            let extractor = WaveformExtractor()
            let data = await extractor.extract(from: url, targetSampleCount: 5000)
            guard !Task.isCancelled else { return }
            print("[Waveform] extract result: \(data == nil ? "nil" : "samples=\(data!.samples.count)")")

            // Save to cache (using original file URL as key)
            if let data = data {
                WaveformCache.saveWaveform(data, for: cacheURL)
                if let detail = data.detail, !WaveformCache.saveDetail(detail, for: cacheURL) {
                    WaveformViewModel.unsavedLevels.withLock { _ = $0.insert(cacheURL) }
                    print("[Waveform] could not save levels; the track draws its peaks until relaunch")
                }
            }

            // Synthetic PCM URLs are shared in-memory handles for waveform, sync,
            // and player audio. The player owns their lifetime and evicts them
            // during cleanup; waveform must not remove them after its own read.
            if !AudioUtils.isSyntheticPCMURL(url) {
                AudioUtils.clearPCMCache(for: url)
            }

            guard let shown = data ?? cachedSamples else {
                await self?.show(nil, generation: generation, cacheURL: cacheURL, finished: true)
                return
            }
            await self?.show(shown, generation: generation, cacheURL: cacheURL, finished: true)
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
                                detailPending: data.detailPending)
        }
        return WaveformData(samples: clamped, bands: data.bands, sampleRate: data.sampleRate, duration: data.duration,
                            detail: data.detail, detailGain: detailGain, detailPending: data.detailPending)
    }
}
