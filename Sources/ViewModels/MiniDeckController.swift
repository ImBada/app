import Combine
import Foundation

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
    /// The file whose levels are read, once effects react to its sound (#131), and what came of
    /// it: `unread` until then. A mini deck draws no waveform, so it has no other use for them.
    private var levels: (file: URL, sound: DeckSound)?
    private var levelsTask: Task<Void, Never>?
    private var needsSoundUpdate = false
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
        midi.onValueRequested = { [weak self] in self?.value(of: $0, afterWait: $1) }
        midi.onSwitchHeld = { [weak self] action, isOn in
            guard let self else { return false }
            guard action == .layerVisible else { return self.player.setHeldSwitch(action, to: isOn) }
            guard let id = self.layer?.id else { return false }
            self.master?.setLayerEnabledNow(id: id, enabled: isOn)
            return true
        }
        AppControls.shared.add(midi)
        player.$playbackState
            .removeDuplicates()
            .sink { [weak self] state in self?.midi.updateFeedback(action: .playPause, isOn: state == .playing) }
            .store(in: &subscriptions)
        let soundChanges: [AnyPublisher<Void, Never>] = [
            player.$needsSound.map { _ in () }.eraseToAnyPublisher(),
            player.$browserInputActive.map { _ in () }.eraseToAnyPublisher(),
            player.webSound.$referenceAudio.map { _ in () }.eraseToAnyPublisher(),
            player.$earlyAudioURL.map { _ in () }.eraseToAnyPublisher(),
            player.$fallbackAudioSourceURL.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(soundChanges)
            .sink { [weak self] in self?.setNeedsSoundUpdate() }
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
        // Where the faders stand and what can be used, besides what has an LED.
        var values: [AnyPublisher<Void, Never>] = [
            player.$volume.map { _ in () }.eraseToAnyPublisher(),
            player.$basePlaybackRate.map { _ in () }.eraseToAnyPublisher(),
            AppSettings.shared.$miniDeckPlaybackRateRangePercent.map { _ in () }.eraseToAnyPublisher(),
            player.$isStillImage.map { _ in () }.eraseToAnyPublisher(),
            player.$isVideoLoaded.map { _ in () }.eraseToAnyPublisher(),
            player.$browserVideoLinked.map { _ in () }.eraseToAnyPublisher(),
        ]
        if let master {
            values.append(master.$layerStack.map { $0.regularLayer(forDeck: number)?.opacity }.removeDuplicates()
                .map { _ in () }.eraseToAnyPublisher())
        }
        Publishers.MergeMany(values)
            .sink { [weak midi] in midi?.valueChanges.send() }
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
        dropLevels()
        player.shownSound = .none
        midi.cancelMapping()
        midi.onAction = nil
        midi.onCCValue = nil
        midi.onFeedbackSyncRequested = nil
        midi.onValueRequested = nil
        midi.onSwitchHeld = nil
        midi.valueChanges.send()
        registry.unregister(number)
        player.cleanup()
        registry.releaseNumber(number)
    }

    // MARK: Sound

    /// `@Published` sends before the value is stored, so the sound is worked out on the next turn.
    private func setNeedsSoundUpdate() {
        guard !needsSoundUpdate else { return }
        needsSoundUpdate = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.needsSoundUpdate = false
            if self.isStarted { self.updateSound() }
        }
    }

    /// What effects hear of the mini deck: a routed tab's audio, or the file's, whose levels are
    /// read, or analyzed when none are saved, only once something reacts to them.
    private func updateSound() {
        guard !player.browserInputActive else {
            dropLevels()
            show(DeckSound(player.webSound.referenceAudio?.levels))
            return
        }
        guard let url = player.earlyAudioURL ?? player.fallbackAudioSourceURL else {
            dropLevels()
            show(.none)
            return
        }
        let file = player.markerSourceURL ?? url
        if levels?.file != file { dropLevels() }
        if levels == nil, player.needsSound {
            levels = (file, .unread)
            levelsTask = Task.detached(priority: .userInitiated) { [weak self] in
                var track = WaveformCache.loadDetail(for: file)
                if track == nil { track = await WaveformViewModel.analyze(url, cacheURL: file)?.detail }
                guard !Task.isCancelled else { return }
                await self?.levelsRead(DeckSound(track), of: file)
            }
        }
        show(levels?.sound ?? .unread)
    }

    private func levelsRead(_ sound: DeckSound, of file: URL) {
        guard levels?.file == file else { return }
        levels = (file, sound)
        setNeedsSoundUpdate()
    }

    private func dropLevels() {
        levelsTask?.cancel()
        levelsTask = nil
        levels = nil
    }

    private func show(_ sound: DeckSound) {
        if !sound.isSame(as: player.shownSound) { player.shownSound = sound }
    }

    // MARK: Layer

    /// The mini deck's Master Layers layer, wherever it is in the tree; nil while it has none.
    var layer: MasterRegularLayer? { master?.regularLayer(forDeck: number) }

    func toggleLayerVisible() {
        guard let master, let id = layer?.id else { return }
        master.pressLayerEnabled(id: id)
    }

    func setLayerOpacity(_ opacity: Float) {
        guard let master, let id = layer?.id else { return }
        master.setLayerOpacity(id: id, opacity: min(1, max(0, opacity)))
    }

    func setLayerBlendMode(_ mode: MasterLayerBlendMode) {
        guard let master, let id = layer?.id else { return }
        master.setLayerBlendMode(id: id, blendMode: mode)
    }

    // MARK: Actions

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
        case .layerVisible: toggleLayerVisible()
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
            setLayerOpacity(value)
        default:
            break
        }
    }

    /// Where a fader stands, 0–1, or whether something is on, 1 or 0.
    func value(of action: MIDIAction, afterWait: Bool = false) -> Float? {
        switch action {
        case .volume: return player.isStillImage ? nil : player.volume
        case .playbackRate: return DeckPlaybackRate.normalizedPosition(for: player.basePlaybackRate, in: player.rateRange)
        case .playPause: return player.canPlay ? (player.showsPlaying ? 1 : 0) : nil
        case .muteToggle: return player.isStillImage ? nil : player.isMuted ? 1 : 0
        case .layerOpacity: return layer?.opacity
        case .layerVisible:
            guard let master, let layer else { return nil }
            let waiting = afterWait ? master.waitingLayerState(id: layer.id) : master.waitingLayerLook(id: layer.id)
            return waiting ?? layer.enabled ? 1 : 0
        default: return nil
        }
    }

    private func syncFeedback() {
        midi.updateFeedback(action: .playPause, isOn: player.playbackState == .playing)
        midi.updateFeedback(action: .muteToggle, isOn: player.isMuted)
        midi.updateFeedback(action: .layerVisible, isOn: layer?.enabled == true)
    }
}
