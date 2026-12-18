import Combine
import Foundation

/// The open mini decks by number, for Master Layers. Numbers are taken when a mini deck window
/// is made, before its deck registers, so two windows never share one.
@MainActor
final class MiniDeckRegistry: ObservableObject {
    static let shared = MiniDeckRegistry()

    /// Registered (started) mini decks.
    @Published private(set) var decks: [Int: PlayerViewModel] = [:]
    /// Numbers held by mini deck windows, registered or not yet.
    private(set) var reservedNumbers = Set<Int>()

    var canOpenMore: Bool { reservedNumbers.count < MiniDeckNumbers.count }

    /// Takes `preferred` when it is a free mini deck number, else the lowest free one; nil when
    /// every number is taken.
    func reserveNumber(preferred: Int? = nil) -> Int? {
        if let preferred, MiniDeckNumbers.isMini(preferred), !reservedNumbers.contains(preferred) {
            reservedNumbers.insert(preferred)
            return preferred
        }
        guard let number = MiniDeckNumbers.all.first(where: { !reservedNumbers.contains($0) }) else { return nil }
        reservedNumbers.insert(number)
        return number
    }

    func releaseNumber(_ number: Int) {
        reservedNumbers.remove(number)
    }

    func register(_ number: Int, player: PlayerViewModel) {
        decks[number] = player
    }

    func unregister(_ number: Int) {
        decks.removeValue(forKey: number)
    }
}

/// One mini deck's models: a player that only shows video and plays its audio, and its own
/// input mappings for play, restart, rate, mute, volume and its Master Layers layer's opacity
/// and show/hide. The window starts it and stops it.
@MainActor
final class MiniDeckController {
    let number: Int
    let player: PlayerViewModel
    let midi: MIDIViewModel
    /// Holds the mini deck's layer; the window sets it before the deck starts.
    weak var master: MasterOutputViewModel?
    private let registry: MiniDeckRegistry
    private var subscriptions: Set<AnyCancellable> = []
    private var savedMarkersTask: Task<Void, Never>?
    private(set) var isStarted = false
    private var isReleased = false

    /// `number` must be reserved in `registry`; the controller gives it back when it stops.
    init(number: Int, registry: MiniDeckRegistry? = nil, player: PlayerViewModel? = nil, midi: MIDIViewModel? = nil) {
        self.number = number
        self.registry = registry ?? .shared
        self.player = player ?? PlayerViewModel(miniDeckNumber: number)
        self.midi = midi ?? MIDIViewModel(deck: number)
    }

    func start() {
        guard !isStarted, !isReleased else { return }
        isStarted = true
        registry.register(number, player: player)
        midi.onAction = { [weak self] in self?.perform($0) }
        midi.onCCValue = { [weak self] in self?.setValue($1, for: $0) }
        midi.onFeedbackSyncRequested = { [weak self] in self?.syncFeedback() }
        player.$playbackState
            .removeDuplicates()
            .sink { [weak self] state in self?.midi.updateFeedback(action: .playPause, isOn: state == .playing) }
            .store(in: &subscriptions)
        // A deck reads a file's saved markers and playback range with its waveform; a mini deck
        // has none, so it reads them here. Without them its marker and range edits, saved per
        // file, would wipe the deck's.
        player.$loadedVideoURL
            .removeDuplicates()
            .sink { [weak self] url in if url != nil { self?.restoreSavedMarkers() } }
            .store(in: &subscriptions)
        player.$isMuted
            .removeDuplicates()
            .sink { [weak self] muted in self?.midi.updateFeedback(action: .muteToggle, isOn: muted) }
            .store(in: &subscriptions)
        let number = number
        master?.$layerStack
            // The layer's own show/hide, so a press shows on the LED even while Master Layers is off.
            .map { $0.regularLayer(forDeck: number)?.enabled == true }
            .removeDuplicates()
            .sink { [weak self] shown in self?.midi.updateFeedback(action: .layerVisible, isOn: shown) }
            .store(in: &subscriptions)
        AppSettings.shared.$normalizeAudio.dropFirst()
            .sink { [weak self] in self?.player.setNormalize($0) }
            .store(in: &subscriptions)
        AppSettings.shared.$masterTempo.dropFirst()
            .sink { [weak self] in self?.player.setMasterTempo($0) }
            .store(in: &subscriptions)
    }

    /// Lets go of the media, the mappings' handlers and the number; the window is closing.
    func stop() {
        guard isStarted else { return }
        isStarted = false
        isReleased = true
        subscriptions.removeAll()
        savedMarkersTask?.cancel()
        savedMarkersTask = nil
        midi.cancelMapping()
        midi.onAction = nil
        midi.onCCValue = nil
        midi.onFeedbackSyncRequested = nil
        registry.unregister(number)
        player.cleanup()
        registry.releaseNumber(number)
    }

    /// Reads the loaded file's saved markers and playback range off the main thread and shows them.
    private func restoreSavedMarkers() {
        savedMarkersTask?.cancel()
        guard let source = player.markerSourceURL else { return }
        savedMarkersTask = Task { [weak self] in
            let saved = await Task.detached(priority: .userInitiated) { () -> SavedMarkers in
                let cached = WaveformCache.loadIncludingPendingMetadata(for: source)
                if let entry = cached.entry {
                    return SavedMarkers(markers: entry.markers, playbackRange: entry.playbackRange)
                }
                return SavedMarkers(markers: cached.pending.markers ?? [],
                                    playbackRange: cached.pending.hasPlaybackRange ? cached.pending.playbackRange : nil)
            }.value
            guard let self, !Task.isCancelled, self.player.markerSourceURL == source else { return }
            self.player.restoreMarkers(saved.markers)
            self.player.restorePlaybackRange(saved.playbackRange)
        }
    }

    private struct SavedMarkers: Sendable {
        let markers: [Double]
        let playbackRange: PlaybackRange?
    }

    /// Back to the start of the playback range (or the file), playing on if it was playing.
    func restart() {
        guard player.hasPlayableTimeline else { return }
        _ = player.seek(toNormalized: player.playbackRange?.start ?? 0)
    }

    func perform(_ action: MIDIAction) {
        switch action {
        case .playPause: player.togglePlayPause()
        case .restart: restart()
        case .playbackRateReset: player.setBasePlaybackRate(DeckPlaybackRate.defaultRate)
        case .loopToggle: if !player.isStillImage { player.isLooping.toggle() }
        case .muteToggle: if !player.isStillImage { player.isMuted.toggle() }
        case .layerVisible:
            if let master, let id = master.regularLayer(forDeck: number)?.id { master.toggleLayerEnabled(id: id) }
        default: break
        }
    }

    func setValue(_ value: Float, for action: MIDIAction) {
        switch action {
        case .volume where !player.isStillImage:
            player.volume = value
        case .playbackRate:
            player.setBasePlaybackRate(
                DeckPlaybackRate.rate(forNormalizedPosition: value, in: player.rateRange)
            )
        case .layerOpacity:
            if let master, let id = master.regularLayer(forDeck: number)?.id {
                master.setLayerOpacity(id: id, opacity: min(1, max(0, value)))
            }
        default:
            break
        }
    }

    private func syncFeedback() {
        midi.updateFeedback(action: .playPause, isOn: player.playbackState == .playing)
        midi.updateFeedback(action: .muteToggle, isOn: player.isMuted)
        midi.updateFeedback(action: .layerVisible,
                            isOn: master?.layerStack.regularLayer(forDeck: number)?.enabled == true)
    }
}
