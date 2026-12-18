import SwiftUI
import Combine

enum MasterBlendMode: Int32, CaseIterable, Identifiable {
    case cut = 0
    case crossfade = 1
    case addition = 2
    case wipe = 3
    case glitch = 4
    case prism = 5
    case shatter = 6
    case bloom = 7
    case echoTrail = 8
    case filmBurn = 9
    case datamosh = 10
    case lumaMelt = 12
    case lumaMeltVertical = 20
    case venetian = 13
    case liquidGlass = 14
    case strobeCut = 15
    case projection = 21
    case pixelSort = 17
    case solarize = 18
    case tunnel = 19
    case panelSnap = 26
    case panelSlide = 29
    case impactCut = 27

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .cut:       return "Cut"
        case .crossfade: return "Crossfade"
        case .addition:  return "Addition"
        case .wipe:      return "Wipe"
        case .glitch:    return "Glitch"
        case .prism:     return "Prism"
        case .shatter:   return "Shatter"
        case .bloom:     return "Bloom"
        case .echoTrail: return "Echo Trail"
        case .filmBurn:  return "Film Burn"
        case .datamosh:  return "Datamosh"
        case .lumaMelt:  return "Luma Melt"
        case .lumaMeltVertical: return "Luma Melt V"
        case .venetian:  return "Venetian"
        case .liquidGlass: return "Liquid Glass"
        case .strobeCut: return "Strobe Cut"
        case .projection: return "Projection Sorcery"
        case .pixelSort: return "Pixel Sort"
        case .solarize:  return "Solarize"
        case .tunnel:    return "Tunnel"
        case .panelSnap: return "Panel Snap"
        case .panelSlide: return "Panel Slide"
        case .impactCut: return "Impact Cut"
        }
    }
}

@MainActor
final class MasterOutputViewModel: ObservableObject {
    struct RenderSnapshot {
        let crossfade: Float
        let transitionDirection: Float
        let transitionOrigin: Float
        let blendMode: Int32
        let masterOpacity: Float
        let fxChain: FXChain
        let playerA: PlayerViewModel?
        let playerB: PlayerViewModel?
        let layerStack: MasterLayerStack
        let layerPlayers: [Int: PlayerViewModel]
    }

    private struct RenderState {
        var crossfade: Float = 0.5
        var transitionDirection: Float = 1.0
        var transitionOrigin: Float = 0.5
        var blendMode: Int32 = MasterBlendMode.crossfade.rawValue
        var masterOpacity: Float = 1.0
        var fxChain = FXChain()
        var playerA: PlayerViewModel?
        var playerB: PlayerViewModel?
        var layerStack = MasterLayerStack()
        var layerPlayers: [Int: PlayerViewModel] = [:]
    }

    private static let deckAKey = "masterOutputDeckA"
    private static let deckBKey = "masterOutputDeckB"
    private static let crossfadeKey = "masterOutputCrossfade"
    private static let blendModeKey = "masterOutputBlendMode"
    private static let layerStackKey = "masterOutputLayerStack"

    /// Saved deck numbers to apply once decks register (survives Picker resets)
    private var pendingDeckA: Int?
    private var pendingDeckB: Int?

    @Published var deckA: Int? {
        didSet {
            if deckA != nil { pendingDeckA = nil }
            UserDefaults.standard.set(deckA ?? 0, forKey: Self.deckAKey)
        }
    }
    @Published var deckB: Int? {
        didSet {
            if deckB != nil { pendingDeckB = nil }
            UserDefaults.standard.set(deckB ?? 0, forKey: Self.deckBKey)
        }
    }
    @Published var crossfade: Float = 0.5 {
        didSet {
            let now = Date().timeIntervalSinceReferenceDate
            updateRenderState { state in
                if crossfade > oldValue {
                    if state.transitionDirection < 0.0 || now - lastCrossfadeChangeTime > Self.transitionGestureResetInterval {
                        state.transitionOrigin = oldValue
                    }
                    state.transitionDirection = 1.0
                } else if crossfade < oldValue {
                    if state.transitionDirection > 0.0 || now - lastCrossfadeChangeTime > Self.transitionGestureResetInterval {
                        state.transitionOrigin = oldValue
                    }
                    state.transitionDirection = -1.0
                }
                state.crossfade = crossfade
            }
            if crossfade != oldValue {
                lastCrossfadeChangeTime = now
            }
            debounceCrossfadeSave()
        }
    }
    @Published var blendMode: MasterBlendMode = .crossfade {
        didSet {
            updateRenderState { $0.blendMode = blendMode.rawValue }
            UserDefaults.standard.set(blendMode.rawValue, forKey: Self.blendModeKey)
        }
    }
    @Published var masterOpacity: Float = 1.0 {
        didSet { updateRenderState { $0.masterOpacity = masterOpacity } }
    }
    @Published var isActive: Bool = false
    @Published private(set) var layerStack: MasterLayerStack = MasterLayerStack()
    /// Live display subtitle per open deck (loaded file, Syphon server, Browser title, or "Empty"),
    /// so Layers UI reads everything from this view model without touching `PlaylistViewModel.shared`.
    @Published private(set) var deckSubtitles: [Int: String] = [:]

    var isLayersModeEnabled: Bool {
        layerStack.isEnabled
    }

    /// Render-thread state — written from main, snapshotted by the display-link queue.
    nonisolated(unsafe) private var renderState = RenderState()
    private let renderStateLock = NSLock()

    private static let transitionGestureResetInterval: TimeInterval = 0.18
    private var lastCrossfadeChangeTime: TimeInterval = 0
    private var cancellables = Set<AnyCancellable>()
    private var deckSubtitleCancellables = Set<AnyCancellable>()
    private var crossfadeSaveWork: DispatchWorkItem?
    private var layerStackSaveWork: DispatchWorkItem?
    private var knownDecks = Set<Int>()
    /// Tracks decks in the order they were opened so newly created decks append at the bottom.
    private var deckCreationOrder: [Int] = []
    /// Remembers layer settings/group when a deck temporarily enters A/B or closes.
    private var rememberedRegularLayers: [Int: MasterRememberedDeckLayer] = [:]
    private struct WeakRenderer { weak var value: MasterMixerRenderer? }
    private var fxRenderers: [WeakRenderer] = []

    var playerA: PlayerViewModel? {
        guard let a = deckA else { return nil }
        return PlaylistViewModel.shared.activeDecks[a]
    }

    var playerB: PlayerViewModel? {
        guard let b = deckB else { return nil }
        return PlaylistViewModel.shared.activeDecks[b]
    }

    @Published private(set) var availableDeckNumbers: [Int] = []

    init() {
        // Read saved values — store as pending until decks actually register
        let savedA = UserDefaults.standard.integer(forKey: Self.deckAKey)
        let savedB = UserDefaults.standard.integer(forKey: Self.deckBKey)
        // Deck numbers start at 1. A pre-release build saved its removed Browser source as -1.
        pendingDeckA = savedA > 0 ? savedA : 1
        pendingDeckB = savedB > 0 ? savedB : 2

        let savedCrossfade = UserDefaults.standard.object(forKey: Self.crossfadeKey) != nil
            ? UserDefaults.standard.float(forKey: Self.crossfadeKey)
            : 0.5
        self.crossfade = savedCrossfade.isFinite
            ? max(0, min(1, savedCrossfade))
            : 0.5
        self.blendMode = UserDefaults.standard.object(forKey: Self.blendModeKey) != nil
            ? MasterBlendMode(rawValue: Int32(UserDefaults.standard.integer(forKey: Self.blendModeKey))) ?? .crossfade
            : .crossfade

        if let data = UserDefaults.standard.data(forKey: Self.layerStackKey),
           let decoded = try? JSONDecoder().decode(MasterLayerStack.self, from: data) {
            self.layerStack = decoded
        } else {
            self.layerStack = MasterLayerStack()
        }

        updateRenderState { state in
            state.crossfade = crossfade
            state.transitionOrigin = crossfade
            state.blendMode = blendMode.rawValue
            state.masterOpacity = masterOpacity
            state.layerStack = layerStack
        }

        // Watch deck registration — apply pending assignments when decks appear
        PlaylistViewModel.shared.$activeDecks
            .sink { [weak self] decks in
                guard let self else { return }
                let current = Set(decks.keys)
                let removed = self.knownDecks.subtracting(current)
                let added = current.subtracting(self.knownDecks).sorted()
                self.knownDecks = current
                self.deckCreationOrder.removeAll { !current.contains($0) }
                self.deckCreationOrder.append(contentsOf: added)

                // Clear A/B only for decks that were registered then removed
                if let a = self.deckA, removed.contains(a) {
                    self.deckA = nil
                }
                if let b = self.deckB, removed.contains(b) {
                    self.deckB = nil
                }

                // Apply pending assignments when their deck registers
                if let pa = self.pendingDeckA, current.contains(pa) {
                    self.deckA = pa
                    self.pendingDeckA = nil
                }
                if let pb = self.pendingDeckB, current.contains(pb) {
                    self.deckB = pb
                    self.pendingDeckB = nil
                }

                // Use the sink's decks param — activeDecks hasn't updated yet (@Published uses willSet)
                self.availableDeckNumbers = decks.keys.sorted()
                self.observeDeckSubtitles(decks)
                self.syncLayerStackWithDecks(decks, persist: false)
                self.syncLivePlayers(from: decks)
            }
            .store(in: &cancellables)
    }

    private func observeDeckSubtitles(_ decks: [Int: PlayerViewModel]) {
        deckSubtitleCancellables.removeAll()
        refreshDeckSubtitles(from: decks)
        for (number, player) in decks {
            let update: (Any) -> Void = { [weak self, weak player] _ in
                guard let self, let player else { return }
                let next = Self.subtitle(for: player)
                if self.deckSubtitles[number] != next {
                    self.deckSubtitles[number] = next
                }
            }
            player.$videoTitle.dropFirst().sink(receiveValue: update).store(in: &deckSubtitleCancellables)
            player.$syphonInputActive.dropFirst().sink(receiveValue: update).store(in: &deckSubtitleCancellables)
            player.$syphonInputServerName.dropFirst().sink(receiveValue: update).store(in: &deckSubtitleCancellables)
            player.$browserInputActive.dropFirst().sink(receiveValue: update).store(in: &deckSubtitleCancellables)
            player.$browserInputTitle.dropFirst().sink(receiveValue: update).store(in: &deckSubtitleCancellables)
            player.$isVideoLoaded.dropFirst().sink(receiveValue: update).store(in: &deckSubtitleCancellables)
        }
    }

    private func refreshDeckSubtitles(from decks: [Int: PlayerViewModel]) {
        var next: [Int: String] = [:]
        for (number, player) in decks {
            next[number] = Self.subtitle(for: player)
        }
        if deckSubtitles != next {
            deckSubtitles = next
        }
    }

    private static func subtitle(for player: PlayerViewModel) -> String {
        if player.syphonInputActive {
            return "[Syphon] \(player.syphonInputServerName ?? "")"
        }
        if player.browserInputActive {
            return player.browserInputTitle.isEmpty ? "[Browser]" : "[Browser] \(player.browserInputTitle)"
        }
        if player.isVideoLoaded && !player.videoTitle.isEmpty {
            return player.videoTitle
        }
        return "Empty"
    }

    var fxChain: FXChain { renderState.fxChain }

    #if VJDECK_TESTING
    /// Chains received, so tests can tell one replacement from several.
    private(set) var fxChainSetCount = 0
    #endif

    /// Every edit also reaches each Master renderer's processor, like a deck's
    /// `setChain`, so bypass resets Feedback trails and Strobe phase even while
    /// Master draws nothing.
    func setFXChain(_ chain: FXChain) {
        #if VJDECK_TESTING
        fxChainSetCount += 1
        #endif
        updateRenderState { $0.fxChain = chain }
        for renderer in fxRenderers { renderer.value?.prepareFX(for: chain) }
    }

    /// The preview and fullscreen renderers each keep their own FX history.
    func attachFXRenderer(_ renderer: MasterMixerRenderer) {
        fxRenderers.removeAll { $0.value == nil || $0.value === renderer }
        fxRenderers.append(WeakRenderer(value: renderer))
        renderer.prepareFX(for: fxChain, always: true)
    }

    func setDeckA(_ number: Int?) {
        pendingDeckA = nil
        deckA = number
        syncLayerStackWithDecks(PlaylistViewModel.shared.activeDecks, persist: true)
        syncLivePlayers()
    }

    func setDeckB(_ number: Int?) {
        pendingDeckB = nil
        deckB = number
        syncLayerStackWithDecks(PlaylistViewModel.shared.activeDecks, persist: true)
        syncLivePlayers()
    }

    // MARK: - Master Layers

    func setLayersModeEnabled(_ enabled: Bool) {
        guard layerStack.isEnabled != enabled else { return }
        var updated = layerStack
        updated.isEnabled = enabled
        applyLayerStack(updated, debounceSave: false)
    }

    func toggleLayersMode() {
        setLayersModeEnabled(!layerStack.isEnabled)
    }

    @discardableResult
    func addGroupLayer(intoGroup groupID: UUID? = nil) -> UUID {
        var updated = layerStack
        let id = updated.addGroupLayer(intoGroup: groupID)
        applyLayerStack(updated, debounceSave: false)
        return id
    }

    /// Removes a group layer by promoting its children back into the parent list.
    /// Live deck layers and the A-B Mixer layer are never deleted here (close a deck window to remove it).
    @discardableResult
    func removeGroupLayer(id: UUID) -> Bool {
        guard case .group = layerStack.node(for: id) else { return false }
        var updated = layerStack
        guard updated.remove(id: id, deleteChildren: false) else { return false }
        applyLayerStack(updated, debounceSave: false)
        return true
    }

    @discardableResult
    func moveLayer(id: UUID, to destination: MasterLayerStack.MoveDestination) -> Bool {
        var updated = layerStack
        guard updated.move(id: id, destination: destination) else { return false }
        applyLayerStack(updated, debounceSave: false)
        return true
    }

    func setLayerEnabled(id: UUID, enabled: Bool) {
        updateLayer(id: id, debounceSave: false) { $0.enabled = enabled }
    }

    func toggleLayerEnabled(id: UUID) {
        updateLayer(id: id, debounceSave: false) { $0.enabled.toggle() }
    }

    func setLayerOpacity(id: UUID, opacity: Float) {
        updateLayer(id: id, debounceSave: true) { $0.opacity = opacity }
    }

    func setLayerBlendMode(id: UUID, blendMode: MasterLayerBlendMode) {
        updateLayer(id: id, debounceSave: false) { $0.blendMode = blendMode }
    }

    func setLayerAlphaMode(id: UUID, alphaMode: MasterLayerAlphaMode) {
        updateLayer(id: id, debounceSave: false) { $0.alphaMode = alphaMode }
    }

    func toggleLayerAlphaMode(id: UUID) {
        updateLayer(id: id, debounceSave: false) { $0.alphaMode = $0.alphaMode.toggled }
    }

    func toggleGroupExpanded(id: UUID) {
        var updated = layerStack
        guard updated.toggleGroupExpanded(id: id) else { return }
        applyLayerStack(updated, debounceSave: false)
    }

    @discardableResult
    func renameLayer(id: UUID, to name: String) -> Bool {
        var updated = layerStack
        guard updated.rename(id: id, to: name) else { return false }
        applyLayerStack(updated, debounceSave: false)
        return true
    }

    func replaceLayerStack(_ stack: MasterLayerStack) {
        var normalized = stack
        normalized.ensureABLayerExists()
        let decks = PlaylistViewModel.shared.activeDecks
        let ordered = deckCreationOrder.isEmpty ? decks.keys.sorted() : deckCreationOrder
        normalized.syncDecks(
            openDecks: ordered,
            abDecks: activeABDeckNumbers(for: normalized),
            remembered: &rememberedRegularLayers
        )
        applyLayerStack(normalized, decks: decks, debounceSave: false)
    }

    private func activeABDeckNumbers(for stack: MasterLayerStack) -> Set<Int> {
        guard stack.isABMixerEnabled else { return [] }
        var abDecks = Set<Int>()
        if let a = deckA { abDecks.insert(a) }
        if let b = deckB { abDecks.insert(b) }
        return abDecks
    }

    private func syncLayerStackWithDecks(_ decks: [Int: PlayerViewModel], persist: Bool) {
        let ordered = deckCreationOrder.isEmpty ? decks.keys.sorted() : deckCreationOrder
        var updated = layerStack
        let changed = updated.syncDecks(
            openDecks: ordered,
            abDecks: activeABDeckNumbers(for: updated),
            remembered: &rememberedRegularLayers
        )
        guard changed else { return }
        layerStack = updated
        let players = Self.resolvedLayerPlayers(for: updated, from: decks)
        updateRenderState { state in
            state.layerStack = updated
            state.layerPlayers = players
        }
        if persist {
            saveLayerStackNow()
        }
    }

    private func updateLayer(id: UUID, debounceSave: Bool, _ mutate: (inout MasterLayerNode) -> Void) {
        var updated = layerStack
        guard updated.update(id: id, mutate) else { return }
        if updated.isABMixerEnabled != layerStack.isABMixerEnabled {
            let decks = PlaylistViewModel.shared.activeDecks
            let ordered = deckCreationOrder.isEmpty ? decks.keys.sorted() : deckCreationOrder
            updated.syncDecks(
                openDecks: ordered,
                abDecks: activeABDeckNumbers(for: updated),
                remembered: &rememberedRegularLayers
            )
        }
        applyLayerStack(updated, debounceSave: debounceSave)
    }

    private func applyLayerStack(
        _ updated: MasterLayerStack,
        decks: [Int: PlayerViewModel]? = nil,
        debounceSave: Bool
    ) {
        layerStack = updated
        let d = decks ?? PlaylistViewModel.shared.activeDecks
        let players = Self.resolvedLayerPlayers(for: updated, from: d)
        updateRenderState { state in
            state.layerStack = updated
            state.layerPlayers = players
        }
        if debounceSave {
            debounceLayerStackSave()
        } else {
            saveLayerStackNow()
        }
    }

    private static func resolvedLayerPlayers(
        for stack: MasterLayerStack,
        from decks: [Int: PlayerViewModel]
    ) -> [Int: PlayerViewModel] {
        guard stack.isEnabled else { return [:] }
        var result: [Int: PlayerViewModel] = [:]
        for number in stack.activeRegularDeckNumbers() {
            if let player = decks[number] {
                result[number] = player
            }
        }
        return result
    }

    @Published var availableScreens: [NSScreen] = NSScreen.screens
    @Published var fullscreenDisplayID: CGDirectDisplayID? = nil

    var isFullscreen: Bool { fullscreenDisplayID != nil }

    func refreshScreens() {
        availableScreens = NSScreen.screens
    }

    func activate() {
        isActive = true
        syncLivePlayers()
    }

    func deactivate() {
        isActive = false
        updateRenderState { state in
            state.playerA = nil
            state.playerB = nil
            state.layerPlayers = [:]
        }
    }

    func savePersistentState() {
        crossfadeSaveWork?.cancel()
        crossfadeSaveWork = nil
        layerStackSaveWork?.cancel()
        layerStackSaveWork = nil
        UserDefaults.standard.set(deckA ?? 0, forKey: Self.deckAKey)
        UserDefaults.standard.set(deckB ?? 0, forKey: Self.deckBKey)
        UserDefaults.standard.set(crossfade, forKey: Self.crossfadeKey)
        UserDefaults.standard.set(blendMode.rawValue, forKey: Self.blendModeKey)
        saveLayerStackNow()
    }

    // MARK: - Private

    nonisolated private func updateRenderState(_ update: (inout RenderState) -> Void) {
        renderStateLock.lock()
        defer { renderStateLock.unlock() }
        update(&renderState)
    }

    nonisolated func renderSnapshot() -> RenderSnapshot {
        renderStateLock.lock()
        defer { renderStateLock.unlock() }
        let state = renderState
        return RenderSnapshot(
            crossfade: state.crossfade,
            transitionDirection: state.transitionDirection,
            transitionOrigin: state.transitionOrigin,
            blendMode: state.blendMode,
            masterOpacity: state.masterOpacity,
            fxChain: state.fxChain,
            playerA: state.playerA,
            playerB: state.playerB,
            layerStack: state.layerStack,
            layerPlayers: state.layerPlayers
        )
    }

    /// Sync live player refs. Pass `from:` inside $activeDecks sink (willSet timing).
    private func syncLivePlayers(from decks: [Int: PlayerViewModel]? = nil) {
        let d = decks ?? PlaylistViewModel.shared.activeDecks
        let players = Self.resolvedLayerPlayers(for: layerStack, from: d)
        updateRenderState { state in
            state.playerA = deckA.flatMap { d[$0] }
            state.playerB = deckB.flatMap { d[$0] }
            state.layerPlayers = players
        }
    }

    private func debounceCrossfadeSave() {
        crossfadeSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(self.crossfade, forKey: Self.crossfadeKey)
        }
        crossfadeSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func debounceLayerStackSave() {
        layerStackSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.saveLayerStackNow()
        }
        layerStackSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func saveLayerStackNow() {
        layerStackSaveWork?.cancel()
        layerStackSaveWork = nil
        if let data = try? JSONEncoder().encode(layerStack) {
            UserDefaults.standard.set(data, forKey: Self.layerStackKey)
        }
    }
}
