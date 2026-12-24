import Combine
import Foundation

/// A routed Web Browser tab's sound as its Deck shows it and syncs with it: the waveform with its
/// beat grid, and the reference audio. The player feeds it each state of its link to the tab.
@MainActor
final class DeckWebSound {
    /// In-memory waveform for a routed <=10-minute web video (never saved to disk).
    @Published private(set) var waveformData: WaveformData?
    @Published private(set) var isWaveformLoading = false
    /// The routed video's decoded audio, registered with `AudioUtils` under this synthetic URL so
    /// Auto Sync prepares it like a file's. Nil until the tab has decoded it.
    @Published private(set) var syncAudioURL: URL?
    @Published private(set) var referenceAudio: WebBrowserReferenceAudio?
    #if DEBUG
    @Published private(set) var waveformDebugSource: String?
    #endif
    private var rawWaveformData: WaveformData?
    /// The routed video's beat grid, put on `waveformData`.
    private var beatGrid: BeatGrid?
    private var appliedWaveformRevision: Int = -1
    private var normalizeObserver: AnyCancellable?

    func apply(_ state: WebBrowserDeckLink.State) {
        if appliedWaveformRevision != state.waveformRevision || beatGrid !== state.beatGrid {
            appliedWaveformRevision = state.waveformRevision
            rawWaveformData = state.waveformData
            beatGrid = state.beatGrid
            let nextWaveform = state.waveformData.map { Self.normalizedWaveform($0, beatGrid: state.beatGrid) }
            if nextWaveform != nil || waveformData != nil {
                waveformData = nextWaveform
            }
            if state.waveformData != nil && normalizeObserver == nil {
                normalizeObserver = AppSettings.shared.$normalizeAudio
                    .dropFirst()
                    .sink { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, let raw = self.rawWaveformData else { return }
                            self.waveformData = Self.normalizedWaveform(raw, beatGrid: self.beatGrid)
                        }
                    }
            }
        }
        if isWaveformLoading != state.isLoadingWaveform {
            isWaveformLoading = state.isLoadingWaveform
        }
        setReferenceAudio(state.referenceAudio)
        #if DEBUG
        if waveformDebugSource != state.waveformDebugSource {
            waveformDebugSource = state.waveformDebugSource
        }
        #endif
    }

    /// The link is ending: nothing syncs with the tab's audio any more. `clearWaveform()` follows
    /// once the tab is let go.
    func dropReferenceAudio() {
        setReferenceAudio(nil)
    }

    func clearWaveform() {
        rawWaveformData = nil
        beatGrid = nil
        appliedWaveformRevision = -1
        if waveformData != nil { waveformData = nil }
        if isWaveformLoading { isWaveformLoading = false }
        #if DEBUG
        if waveformDebugSource != nil { waveformDebugSource = nil }
        #endif
        normalizeObserver?.cancel()
        normalizeObserver = nil
    }

    /// Registers the routed video's audio for Auto Sync under a fresh synthetic URL, dropping the
    /// previous one's PCM. Several Decks showing one tab share the samples' storage.
    private func setReferenceAudio(_ audio: WebBrowserReferenceAudio?) {
        guard audio !== referenceAudio else { return }
        referenceAudio = audio
        if let previous = syncAudioURL {
            AudioUtils.clearPCMCache(for: previous)
        }
        guard let audio else {
            syncAudioURL = nil
            return
        }
        let url = URL(string: "vjdeck-audio:///browser-\(UUID().uuidString)")!
        AudioUtils.putCachedPCM(audio.samples, for: url)
        syncAudioURL = url
    }

    private static func normalizedWaveform(_ data: WaveformData, beatGrid: BeatGrid?) -> WaveformData {
        let clamped = data.samples.map { min(abs($0), 1.0) }
        var samples = clamped
        if AppSettings.shared.normalizeAudio,
           let peak = clamped.max(), peak > 1e-6, peak < 1.0 - 1e-6 {
            let scale = 1.0 / peak
            samples = clamped.map { $0 * scale }
        }
        var waveform = WaveformData(
            samples: samples,
            bands: data.bands,
            sampleRate: data.sampleRate,
            duration: data.duration
        )
        waveform.beatGrid = beatGrid
        return waveform
    }
}
