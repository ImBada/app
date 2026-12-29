import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

/// A Clips window (VDMX's and Resolume's way of playing): clips laid out in tabs, each played on a
/// deck or mini deck by one press. It knows which clip is open where, downloads those from the web,
/// and takes the window's MIDI, OSC and key inputs, which go to the tab shown. There can be several
/// (`ClipsProfiles`).
@MainActor
final class ClipsModel {
    /// How many clips a Bank has in a row, however wide the window is: the places are mapped to pads,
    /// which stand in rows as well.
    nonisolated static let perRowCounts = 1...16
    nonisolated static let usualPerRow = 4
    /// How wide a Matrix's tiles are.
    nonisolated static let tileWidths: [CGFloat] = [92, 116, 144, 180, 226, 284]
    nonisolated static let usualTileStep = 1
    /// "Clips" and the button for a new tab fit in the header of the smallest, "Clips 12" in the usual one.
    nonisolated static let sidebarWidths: ClosedRange<CGFloat> = 134...260
    nonisolated static let usualSidebarWidth: CGFloat = 150
    nonisolated static let perRowKey = "clipsPerRow"
    nonisolated static let tileStepKey = "clipsTileStep"
    nonisolated static let sidebarHiddenKey = "clipsSidebarHidden"
    nonisolated static let sidebarWidthKey = "clipsSidebarWidth"
    /// The places a Bank shows at least while they are mapped.
    static let mappedPlaces = 16

    let library: ClipLibrary
    /// The other Clips.
    var others: () -> [ClipsModel] = { [] }
    let midi: MIDIViewModel
    let pictures: ClipPictures
    private let downloads: ClipDownloads
    private let files = CueFiles()
    /// Its layers and what is on its decks are shown beside a Matrix too.
    let master: MasterOutputViewModel
    private let defaults: UserDefaults

    /// A clip on a deck, or on its way there.
    struct Open: Equatable {
        let clip: UUID
        let url: URL
        let modified: Date?
    }
    /// By deck or mini deck.
    private(set) var open: [Int: Open] = [:]
    /// What waits for the deck to know its length, or for an answer because of it. What was open
    /// before still is meanwhile, and stays when the answer is no.
    private var asked: [Int: Open] = [:]
    private(set) var decks: [Int: PlayerViewModel] = [:]
    /// The decks that Master Output shows.
    private(set) var decksOnMaster: Set<Int> = []
    /// Sent after anything above changed, the clips, or how the window is set.
    let changes = PassthroughSubject<Void, Never>()
    /// What a press could not do, for the window to say.
    let problems = PassthroughSubject<String, Never>()

    /// The clip whose name is lit, for the Edit menu's shortcuts and Delete.
    private(set) var selectedClip: UUID?
    /// The same for all Banks, as their mappings are.
    private(set) var perRow: Int
    private(set) var tileStep: Int
    private(set) var isSidebarVisible: Bool
    private(set) var sidebarWidth: CGFloat

    /// Its inputs work only while it is: what they do depends on the tab that it shows.
    private(set) var isWindowOpen = false
    /// No file is looked for and nothing downloaded before the window was used.
    private var hasBeenOpen = false

    private var subscriptions: Set<AnyCancellable> = []
    private var deckSubscriptions: Set<AnyCancellable> = []
    private var needsUpdate = false
    private static let queue = DispatchQueue(label: "com.bada.VJDeck.clips", qos: .userInitiated)

    init(library: ClipLibrary, master: MasterOutputViewModel, midi: MIDIViewModel, downloads: ClipDownloads? = nil,
         pictures: ClipPictures? = nil, decks: AnyPublisher<[Int: PlayerViewModel], Never>? = nil, defaults: UserDefaults = .standard) {
        self.library = library
        self.master = master
        self.midi = midi
        self.downloads = downloads ?? ClipDownloads()
        self.pictures = pictures ?? ClipPictures()
        self.defaults = defaults
        perRow = Self.perRow(defaults.object(forKey: ClipLibrary.key(Self.perRowKey, library.id)) as? Int)
        tileStep = Self.tileStep(defaults.object(forKey: ClipLibrary.key(Self.tileStepKey, library.id)) as? Int)
        isSidebarVisible = !defaults.bool(forKey: ClipLibrary.key(Self.sidebarHiddenKey, library.id))
        sidebarWidth = Self.sidebarWidth(defaults.object(forKey: ClipLibrary.key(Self.sidebarWidthKey, library.id)) as? Double)

        (decks ?? MiniDeckRegistry.decksAndMiniDecks()).sink { [weak self] in self?.follow($0) }.store(in: &subscriptions)
        library.changes.sink { [weak self] in self?.libraryDidChange() }.store(in: &subscriptions)
        files.changes.sink { [weak self] in
            self?.pictures.retry()
            self?.setNeedsUpdate()
        }.store(in: &subscriptions)
        self.downloads.changes.sink { [weak self] in self?.changes.send() }.store(in: &subscriptions)
        self.downloads.done.sink { [weak self] in self?.didDownload($0.link, to: $0.file, title: $0.title) }.store(in: &subscriptions)
        // Published values are stored after they are sent: what shows is worked out in the next turn.
        Publishers.MergeMany(
            master.$isActive.map { _ in }.eraseToAnyPublisher(),
            master.$layerStack.map { _ in }.eraseToAnyPublisher(),
            master.$deckA.map { _ in }.eraseToAnyPublisher(),
            master.$deckB.map { _ in }.eraseToAnyPublisher(),
            master.$masterOpacity.map { $0 > 0 }.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
            // Not at every step of the fader.
            master.$crossfade.map { $0 <= 0 ? -1 : $0 >= 1 ? 1 : 0 }.removeDuplicates().map { (_: Int) in }.eraseToAnyPublisher()
        )
        .sink { [weak self] in self?.setNeedsUpdate() }
        .store(in: &subscriptions)
        setUpMapping()
        libraryDidChange()
    }

    /// Once for all that changes in one turn of the main thread.
    private func setNeedsUpdate() {
        guard !needsUpdate else { return }
        needsUpdate = true
        DispatchQueue.main.async { [weak self] in self?.update() }
    }

    private func update() {
        needsUpdate = false
        for (number, player) in decks { settle(number, player) }
        decksOnMaster = shownDecks()
        updateDownloads()
        showFeedback()
        changes.send()
    }

    private func libraryDidChange() {
        if let selectedClip, library.tab(of: selectedClip)?.id != library.selectedID { self.selectedClip = nil }
        // The inputs of the other kind of tab rest, and what waited there is out of sight.
        let kind = library.selected.kind
        midi.store.clipKind = kind
        if let waiting = midi.store.pendingClip?.kind, waiting != kind { midi.store.pendingClip = nil }
        if hasBeenOpen { files.follow(Set(library.clips.compactMap(\.file))) }
        downloads.keep(Set(library.clips.filter(\.isWeb).compactMap { $0.file?.path.map { URL(fileURLWithPath: $0).standardizedFileURL } }), for: self)
        updateDownloads()
        showFeedback()
        changes.send()
    }

    // MARK: - The window

    func windowDidOpen() {
        isWindowOpen = true
        if hasBeenOpen { files.read() }
        hasBeenOpen = true
        libraryDidChange()
        setNeedsUpdate()
    }

    func windowDidClose() {
        isWindowOpen = false
        pictures.wantStrip(of: nil, for: self)
        pictures.want([], for: self)
        // Input mapping belongs to the window.
        if midi.isMappingMode { midi.cancelMapping() }
        showFeedback()
    }

    /// The Clips is deleted, and its window closed. Nothing of it is kept.
    func willDelete() {
        midi.cancelMapping()
        (subscriptions, deckSubscriptions) = ([], [])
        downloads.forget(self)
        for key in [Self.perRowKey, Self.tileStepKey, Self.sidebarHiddenKey, Self.sidebarWidthKey] {
            defaults.removeObject(forKey: ClipLibrary.key(key, library.id))
        }
    }

    private static func perRow(_ count: Int?) -> Int { min(max(count ?? usualPerRow, perRowCounts.lowerBound), perRowCounts.upperBound) }
    private static func tileStep(_ step: Int?) -> Int { min(max(step ?? usualTileStep, 0), tileWidths.count - 1) }
    private static func sidebarWidth(_ width: Double?) -> CGFloat {
        min(max(width.map { CGFloat($0) } ?? usualSidebarWidth, sidebarWidths.lowerBound), sidebarWidths.upperBound)
    }

    func setPerRow(_ count: Int) {
        let count = Self.perRow(count)
        guard count != perRow else { return }
        perRow = count
        defaults.set(count, forKey: ClipLibrary.key(Self.perRowKey, library.id))
        changes.send()
    }

    func setTileStep(_ step: Int) {
        let step = Self.tileStep(step)
        guard step != tileStep else { return }
        tileStep = step
        defaults.set(step, forKey: ClipLibrary.key(Self.tileStepKey, library.id))
        changes.send()
    }

    func setSidebarVisible(_ isVisible: Bool) {
        guard isVisible != isSidebarVisible else { return }
        isSidebarVisible = isVisible
        defaults.set(!isVisible, forKey: ClipLibrary.key(Self.sidebarHiddenKey, library.id))
        changes.send()
    }

    func setSidebarWidth(_ width: CGFloat) {
        let width = Self.sidebarWidth(Double(width))
        guard width != sidebarWidth else { return }
        sidebarWidth = width
        defaults.set(Double(width), forKey: ClipLibrary.key(Self.sidebarWidthKey, library.id))
        changes.send()
    }

    func select(_ clip: UUID?) {
        guard clip != selectedClip else { return }
        selectedClip = clip
        changes.send()
    }

    // MARK: - Decks

    private func follow(_ decks: [Int: PlayerViewModel]) {
        for (number, player) in self.decks where decks[number] !== player { (open[number], asked[number]) = (nil, nil) }
        self.decks = decks
        deckSubscriptions = []
        for player in decks.values {
            Publishers.MergeMany(
                player.$loadedVideoURL.map { _ in }.eraseToAnyPublisher(),
                player.$isOpeningFile.map { _ in }.eraseToAnyPublisher(),
                player.$browserInputActive.map { _ in }.eraseToAnyPublisher(),
                player.$syphonInputActive.map { _ in }.eraseToAnyPublisher(),
                player.mediaLoadPreflight.$state.map { _ in }.eraseToAnyPublisher()
            )
            .sink { [weak self] in self?.setNeedsUpdate() }
            .store(in: &deckSubscriptions)
        }
        setNeedsUpdate()
    }

    /// The clip is not on the deck any more once something else is, or its file could not be opened.
    private func settle(_ number: Int, _ player: PlayerViewModel) {
        if let clip = asked[number], !player.mediaLoadPreflight.isActive {
            asked[number] = nil
            // The deck opens it now: the answer was yes, and nothing else came instead.
            if player.isOpeningFile, player.markerSourceURL == clip.url { didOpen(clip, on: number, player) }
        }
        guard let clip = open[number], !Self.has(clip.url, player) else { return }
        let isOnItsWay = player.isOpeningFile || player.mediaLoadPreflight.isActive
        if !isOnItsWay || player.isLiveExternalInputActive { open[number] = nil }
    }

    private func didOpen(_ clip: Open, on number: Int, _ player: PlayerViewModel) {
        open[number] = clip
        for other in others() { other.anotherOpened(on: number) }
        if let isLooping = library.clip(clip.clip)?.isLooping { player.isLooping = isLooping }
    }

    /// Another Clips has a clip on the deck now, maybe of the same file.
    private func anotherOpened(on number: Int) {
        asked[number] = nil
        if open.removeValue(forKey: number) != nil { setNeedsUpdate() }
    }

    /// Whether the file is open there and seen.
    private static func has(_ url: URL, _ player: PlayerViewModel) -> Bool {
        !player.isLiveExternalInputActive && player.loadedVideoURL?.standardizedFileURL == url.standardizedFileURL
    }

    private func shownDecks() -> Set<Int> {
        guard master.isActive, master.masterOpacity > 0 else { return [] }
        let visibility = BeatClockSourceRules.visibility(
            layersEnabled: master.isLayersModeEnabled, stack: master.layerStack, deckA: master.deckA, deckB: master.deckB,
            crossfade: Double(master.crossfade), openDecks: Set(decks.keys))
        return Set(visibility.filter { $0.value.weight > 0 }.keys)
    }

    /// The decks the clip is open on, in order.
    func decks(with clip: UUID) -> [Int] { open.filter { $0.value.clip == clip }.keys.sorted() }

    /// The decks that clips of the tab are open on, in order.
    func decks(with tab: ClipTab) -> [Int] {
        guard !open.isEmpty else { return [] }
        let clips = Set(tab.allClips.map(\.id))
        return open.filter { clips.contains($0.value.clip) }.keys.sorted()
    }

    /// How far playback of the clip is on a deck, 0–1; nil while it is not there yet or has no length.
    func progress(on number: Int) -> Double? {
        guard let open = open[number], let player = decks[number], Self.has(open.url, player), player.hasPlayableTimeline,
              player.durationSeconds > 0 else { return nil }
        return min(max(player.normalizedPosition, 0), 1)
    }

    enum Presence { case none, open, onMaster }

    func presence(of clip: UUID) -> Presence {
        let numbers = decks(with: clip)
        return numbers.isEmpty ? .none : numbers.contains(where: decksOnMaster.contains) ? .onMaster : .open
    }

    func presence(of tab: ClipTab) -> Presence {
        let numbers = decks(with: tab)
        return numbers.isEmpty ? .none : numbers.contains(where: decksOnMaster.contains) ? .onMaster : .open
    }

    /// The deck that a Bank's clips play on. Not another one in place of one that is closed: that
    /// could be on Master now.
    func deck(of tab: ClipTab) -> Int? { tab.deck ?? decks.keys.min() }

    /// Has the Bank shown play on that deck from now on. Its clips stay where they are open.
    func setDeck(_ number: Int) { library.setDeck(number, of: library.selectedID) }

    /// Empties a deck.
    func eject(_ number: Int) {
        guard let player = decks[number] else { return }
        if player.syphonInputActive { player.disconnectSyphonInput() }
        if player.browserInputActive { player.disconnectBrowserInput() }
        player.unloadVideo()
    }

    // MARK: - Playing

    /// How a clip is, as its tile shows it.
    enum State: Equatable {
        /// Being looked for, or there.
        case ready
        case missing
        /// 0–1; nil when it is not known.
        case downloading(Double?)
        case failed(String)
    }

    func state(of clip: Clip) -> State {
        if let link = clip.webURL {
            switch downloads.states[link] {
            case .downloading(let progress)?: return .downloading(progress.fractionCompleted)
            case .validating?, .processing?, .idle?: return .downloading(nil)
            case .failed(let reason)?: return .failed(reason)
            case nil: break
            }
            guard clip.file != nil else { return .downloading(nil) }
        }
        guard let info = clip.file.flatMap({ files.infos[$0] }) else { return .ready }
        return info.url == nil ? .missing : .ready
    }

    /// Where the clip's file is; nil while it is not known or gone.
    func url(of clip: Clip) -> URL? { clip.file.flatMap { files.infos[$0]?.url } }

    func pictureKey(of clip: Clip) -> ClipPictures.Key? {
        guard var key = stripKey(of: clip) else { return nil }
        key.time = clip.pictureTime
        return key
    }

    func stripKey(of clip: Clip) -> ClipPictures.Key? {
        guard let info = clip.file.flatMap({ files.infos[$0] }), let url = info.url else { return nil }
        return .init(url: url, modified: info.modified)
    }

    func isStill(_ clip: Clip) -> Bool { clip.file.flatMap { files.infos[$0]?.isStill } ?? false }

    /// A press on a clip: it plays from its start on its tab's deck, or its row's, or on `deck`. On a mini
    /// deck, which lies over the picture, a press on what is there already takes it off.
    func press(_ id: UUID, on deck: Int? = nil) {
        if let problem = play(id, on: deck, takesOff: true) { problems.send(problem) }
    }

    /// Plays every clip in a column of the Matrix shown, each on its row's deck. None is taken off.
    func pressColumn(_ column: Int) {
        let failed = library.selected.placedClips.compactMap { place, clip -> String? in
            guard case .matrix(deck: _, column: column) = place else { return nil }
            return play(clip.id, takesOff: false)
        }
        if !failed.isEmpty { problems.send(failed.joined(separator: " · ")) }
    }

    /// Returns why it could not.
    private func play(_ id: UUID, on deck: Int? = nil, takesOff: Bool) -> String? {
        guard let tab = library.tab(of: id), let place = tab.place(of: id), let clip = tab.clip(at: place) else { return nil }
        switch state(of: clip) {
        case .ready: break
        case .missing: return "“\(clip.title)” is missing"
        case .downloading: return "“\(clip.title)” is still downloading"
        case .failed: return "“\(clip.title)” could not be downloaded"
        }
        let own = if case .matrix(let row, _) = place { Optional(row) } else { self.deck(of: tab) }
        guard let number = deck ?? own else { return "No deck is open" }
        guard let player = decks[number] else { return "\(MiniDeckNumbers.title(for: number)) is closed" }
        // A press right after the clip came, before its file was looked for.
        guard let file = clip.file, let info = files.infos[file], let url = info.url else { return nil }
        // The first deck that a Bank's clips play on stays it.
        if deck == nil, tab.kind == .bank, tab.deck == nil { library.setDeck(number, of: tab.id) }

        // The deck asks about it.
        if asked[number]?.clip == id, player.mediaLoadPreflight.isActive { return nil }
        if let open = open[number], open.clip == id {
            if takesOff, MiniDeckNumbers.isMini(number) {
                player.unloadVideo()
                return nil
            }
            // Still on its way, it plays as soon as it is there. A file that was moved or saved again
            // since opens again.
            if open.url == url, open.modified == info.modified, !Self.has(url, player) { return nil }
        }
        guard !player.isMiniDeck || !info.isStill else { return "Mini decks play videos only" }
        let clipOnDeck = Open(clip: id, url: url, modified: info.modified)
        let isOld = open[number].map { $0.url == url && $0.modified != info.modified } ?? false
        if Self.has(url, player), !isOld {
            player.returnToStart()
            if !player.isStillImage { player.playForCue() }
            didOpen(clipOnDeck, on: number, player)
        } else {
            // Its length is known already. Reading it again would only take longer.
            guard player.loadVideo(url: url, displayTitle: clip.title, checksLength: info.asksBeforeOpening, plays: true,
                                   webSourceURL: clip.webURL) else {
                return "\(MiniDeckNumbers.title(for: number))’s media is locked"
            }
            asked[number] = nil
            if player.mediaLoadPreflight.isActive {
                asked[number] = clipOnDeck
                // It asks about this one instead.
                for other in others() { other.asked[number] = nil }
            } else {
                didOpen(clipOnDeck, on: number, player)
            }
        }
        setNeedsUpdate()
        showFeedback()
        changes.send()
        return nil
    }

    /// Also on the decks that it plays on now.
    func setLooping(_ id: UUID, _ isLooping: Bool) {
        library.editClip(id) { $0.isLooping = isLooping }
        for number in decks(with: id) { decks[number]?.isLooping = isLooping }
    }

    // MARK: - Files

    /// What can be a clip: a video, image or PDF, or what the system does not know. Reads the disk.
    private nonisolated static func canBeClip(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey]) else { return true }
        guard values.isDirectory != true else { return false }
        guard let type = values.contentType, !type.isDynamic else { return true }
        return [.movie, .video, .image, .pdf].contains { type.conforms(to: $0) } || !type.isDeclared || type == .data
    }

    /// Adds files, the media files in folders, and links to web videos to a tab, as `ClipLibrary.add` does,
    /// once they were read off the main thread.
    func add(_ urls: [URL], to tab: UUID, at place: ClipPlace? = nil) {
        // Before that clip in a Bank, instead of it in a Matrix. It can have moved on by then, and another
        // one can be at that place of a Matrix, which stays.
        let there = place.flatMap { library.tab(tab)?.clip(at: $0)?.id }
        let place = if case .bank? = place { ClipPlace?.none } else { place }
        Self.queue.async { [weak self] in
            let clips = MediaFolders.expand(urls, accepts: { !$0.isFileURL || Self.canBeClip($0) }).compactMap { url -> Clip? in
                guard url.isFileURL else {
                    return (try? WebVideoURLValidator.validate(url.absoluteString)).map { Clip(webURL: $0.sourceURL) }
                }
                return Clip(file: url)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard !clips.isEmpty else { return self.problems.send("Clips are videos, images and PDFs") }
                    guard let now = self.library.tab(tab) else { return }
                    self.library.add(clips, to: tab, at: there.flatMap(now.place) ?? now.freePlace(from: place))
                }
            }
        }
    }

    /// Gives the clip another file. `keepsName`: it is the same one, found again.
    func setFile(_ url: URL, of id: UUID, keepsName: Bool) {
        Self.queue.async { [weak self] in
            let found = Clip(file: url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // What the decks have is not the clip any more.
                    if !keepsName {
                        self.open = self.open.filter { $0.value.clip != id }
                        self.asked = self.asked.filter { $0.value.clip != id }
                    }
                    self.library.editClip(id) { clip in
                        clip.file = found.file
                        clip.webURL = nil
                        guard !keepsName else { return }
                        clip.name = found.name
                        clip.pictureTime = nil
                    }
                }
            }
        }
    }

    /// Downloads a web video again that failed or is gone.
    func retryDownload(of clip: Clip) {
        guard let link = clip.webURL else { return }
        downloads.forgetFailure(of: link)
        updateDownloads()
    }

    private func updateDownloads() {
        guard hasBeenOpen else { return }
        var links: [URL] = []
        for clip in library.clips {
            guard let link = clip.webURL, !links.contains(link) else { continue }
            // Gone from the cache, it comes again.
            let isThere = clip.file.map { file in files.infos[file].map { $0.url != nil } ?? true } ?? false
            if !isThere { links.append(link) }
        }
        downloads.want(links, for: self)
    }

    private func didDownload(_ link: URL, to file: URL, title: String) {
        for clip in library.clips where clip.webURL == link {
            library.editClip(clip.id) { clip in
                // By its path: the cache puts it at the same one when it is downloaded again.
                clip.file = CueFile(missing: file)
                if clip.name.isEmpty { clip.name = title }
            }
        }
        // The same path was looked at before it was there.
        files.read()
    }

    // MARK: - Layouts

    var layoutState: LayoutState.Clips {
        .init(id: library.id, name: library.name, tabs: library.records, selected: library.selectedID, perRow: perRow, tileStep: tileStep,
              isSidebarVisible: isSidebarVisible, sidebarWidth: Double(sidebarWidth))
    }

    /// All but its name (`ClipLibraries.arrange`).
    func restore(_ saved: LayoutState.Clips) {
        if let perRow = saved.perRow { setPerRow(perRow) }
        setTileStep(saved.tileStep)
        setSidebarVisible(saved.isSidebarVisible)
        setSidebarWidth(CGFloat(saved.sidebarWidth))
        library.replaceAll(with: saved.tabs, selecting: saved.selected)
    }

    /// The same tabs as another Clips has, with clips of its own, and the same look.
    func show(copyOf other: ClipsModel) {
        setPerRow(other.perRow)
        setTileStep(other.tileStep)
        setSidebarVisible(other.isSidebarVisible)
        setSidebarWidth(other.sidebarWidth)
        library.replaceAll(withCopyOf: other.library)
    }

    // MARK: - Mapping

    /// An input that something else uses. It moves to what waits only when told to.
    struct TakenInput {
        let map: MIDIMap
        let users: [MIDIMappingStore.InputUser]
        /// Where it would go: the window's own store, or a mini deck's.
        fileprivate let store: MIDIMappingStore
    }
    private(set) var takenInput: TakenInput?
    /// How many places the window has room for, for the next one that waits.
    var shownPlaces = ClipsModel.mappedPlaces {
        didSet {
            // One that is not there any more would learn an input out of sight.
            if case .place(.bank(let index))? = midi.store.pendingClip, index >= shownPlaces { midi.store.pendingClip = nil }
        }
    }

    private func setUpMapping() {
        midi.isInputActive = { [weak self] in self?.isWindowOpen ?? false }
        midi.onClip = { [weak self] in self?.perform($0) }
        midi.onFeedbackSyncRequested = { [weak self] in self?.showFeedback(again: true) }
        midi.canLearn = { [weak self] in self?.canLearn($0, in: self?.midi.store) ?? true }
        midi.onLearned = { [weak self] in self?.waitForNext(after: $0) }
        let store = midi.store
        store.$pendingClip.removeDuplicates().dropFirst().sink { [weak self] _ in self?.takenInput = nil }.store(in: &subscriptions)
        store.$mappings.dropFirst().sink { [weak self] _ in self?.setNeedsUpdate() }.store(in: &subscriptions)
    }

    /// The mini decks whose own inputs are mapped here too, together with the window's. They ask
    /// before they take an input, as the window's own do. The window says which keys they learn.
    var mappedMinis: [MIDIViewModel] = [] {
        didSet {
            // One window maps at a time. The one before may not know yet, and would end this one's too.
            if !mappedMinis.isEmpty { for other in others() where !other.mappedMinis.isEmpty { other.mappedMinis = [] } }
            for midi in oldValue {
                midi.canLearn = nil
                midi.learnsKeys = { true }
            }
            // What asked does not wait any more.
            if let store = takenInput?.store, store !== midi.store, !mappedMinis.contains(where: { $0.store === store }) { takenInput = nil }
            miniSubscriptions = mappedMinis.map { mini in
                mini.canLearn = { [weak self, weak mini] in self?.canLearn($0, in: mini?.store) ?? true }
                return mini.store.$pendingAction.removeDuplicates().dropFirst().sink { [weak self] _ in self?.takenInput = nil }
            }
        }
    }
    private var miniSubscriptions: [AnyCancellable] = []

    /// A press of a mapped input. It means what the window shows, so it does nothing without it.
    func perform(_ target: ClipMappingTarget) {
        guard isWindowOpen else { return }
        switch target {
        case .place(let place):
            if let clip = library.selected.clip(at: place) { press(clip.id) }
        case .column(let index): pressColumn(index)
        case .tab(let id): library.select(id)
        case .previousTab: library.select(offset: -1)
        case .nextTab: library.select(offset: 1)
        case .deck(let number):
            if library.selected.kind == .bank, decks[number] != nil { setDeck(number) }
        }
    }

    /// The mapped LEDs: the clips of the tab shown that are open, that tab, and a Bank's deck.
    private func showFeedback(again: Bool = false) {
        var lit: Set<ClipMappingTarget> = []
        if isWindowOpen {
            let tab = library.selected
            lit.insert(.tab(tab.id))
            if tab.kind == .bank, let number = deck(of: tab), decks[number] != nil { lit.insert(.deck(number)) }
            let clips = Set(open.values.map(\.clip))
            for (place, clip) in tab.placedClips where clips.contains(clip.id) { lit.insert(.place(place)) }
        }
        midi.showClipFeedback(for: lit, again: again, beside: others().map(\.midi))
    }

    private func canLearn(_ map: MIDIMap, in store: MIDIMappingStore?) -> Bool {
        guard let store else { return true }
        let own = store.sortedMappings.filter { $0.target != map.target && $0.conflicts(with: map) }
            .map { MIDIMappingStore.InputUser(deck: store.deck, map: $0) }
        let users = own + store.otherUsers(of: map)
        takenInput = users.isEmpty ? nil : TakenInput(map: map, users: users, store: store)
        changes.send()
        return users.isEmpty
    }

    /// Takes the input from what used it.
    func moveTakenInput() {
        guard let taken = takenInput, taken.store.setMapping(taken.map) else { return }
        takenInput = nil
        taken.store.clearPendingTargets()
        waitForNext(after: taken.map)
    }

    /// Takes every input from what waits, and goes on waiting.
    func clearWaitingInputs() {
        if let store = mappedMinis.map(\.store).first(where: { $0.pendingAction != nil }), let action = store.pendingAction {
            for map in store.mappings(for: action) { store.removeMapping(for: action, kind: map.kind) }
        }
        guard let target = midi.store.pendingClip else { return }
        takenInput = nil
        clearInputs(of: target)
    }

    func clearInputs(of target: ClipMappingTarget) {
        for map in midi.store.mappings(for: .clip(target)) { midi.store.removeMapping(for: .clip(target), kind: map.kind) }
        changes.send()
    }

    /// After an input was learned the next one without any waits, so that a row of pads takes a press each.
    private func waitForNext(after map: MIDIMap) {
        guard let target = map.clip, let next = nextFree(after: target) else { return }
        midi.goOnMapping(with: next)
    }

    func nextFree(after target: ClipMappingTarget) -> ClipMappingTarget? {
        let all: [ClipMappingTarget]
        switch target {
        case .place(.bank): all = (0..<shownPlaces).map { .place(.bank($0)) }
        case .place(.matrix):
            let tab = library.selected
            all = tab.rows.flatMap { row in (0..<tab.columns).map { .place(.matrix(deck: row.deck, column: $0)) } }
        case .column: all = (0..<library.selected.columns).map(ClipMappingTarget.column)
        case .tab: all = library.tabs.map { .tab($0.id) }
        case .previousTab, .nextTab: all = [.previousTab, .nextTab]
        case .deck: all = decks.keys.sorted().map(ClipMappingTarget.deck)
        }
        guard let index = all.firstIndex(of: target) else { return nil }
        return all[(index + 1)...].first { !midi.store.hasMapping(for: .clip($0)) }
    }

    /// A new Matrix has a row for every deck and mini deck that is open now, with no clips yet.
    @discardableResult
    func addTab(_ kind: ClipTab.Kind) -> UUID { library.addTab(kind, rows: kind == .matrix ? decks.keys.sorted() : []) }

    /// A tab that is gone keeps no inputs.
    func deleteTab(_ id: UUID) {
        midi.store.removeClipTabMappings(of: id)
        if midi.store.pendingClip == .tab(id) { midi.store.pendingClip = nil }
        library.deleteTab(id)
    }
}

// MARK: - Pasteboard

extension NSPasteboard.PasteboardType {
    /// Clips with their settings, for the Clips window itself.
    static let clips = NSPasteboard.PasteboardType("com.bada.vjdeck.clips")
}

extension ClipsModel {
    /// The clip for a pasteboard or a drag: itself, and its file, or its link, for decks, the Playlist
    /// and Finder.
    func pasteboardItem(for clip: Clip) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        if let data = try? JSONEncoder().encode([clip]) { item.setData(data, forType: .clips) }
        if let link = clip.webURL {
            item.setString(link.absoluteString, forType: .URL)
        } else if let url = url(of: clip) {
            item.setString(url.absoluteString, forType: .fileURL)
        }
        return item
    }

    static func clips(on pasteboard: NSPasteboard) -> [Clip] {
        guard let data = pasteboard.data(forType: .clips) else { return [] }
        return (try? JSONDecoder().decode([Clip].self, from: data)) ?? []
    }

    /// The files and links to web videos on it, in order.
    static func media(on pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        guard urls.isEmpty else {
            return urls.filter { $0.isFileURL || (try? WebVideoURLValidator.validate($0.absoluteString)) != nil }
        }
        // Copy Link leaves only its text. Not a text that only has links in it.
        let words = pasteboard.string(forType: .string)?.split(whereSeparator: \.isWhitespace) ?? []
        let links = words.compactMap { try? WebVideoURLValidator.validate(String($0)).sourceURL }
        return links.count == words.count ? links : []
    }

    func copy(_ id: UUID, to pasteboard: NSPasteboard = .general) {
        guard let clip = library.clip(id) else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects([pasteboardItem(for: clip)])
    }

    /// Only by its types: macOS may ask the user before an app reads what another one copied, and
    /// that is not for opening a menu.
    func canPaste(_ pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.availableType(from: [.clips, .fileURL, .URL, .string]) != nil
    }

    /// Moves a clip here from another Clips. It stays on the decks that it is open on.
    private func take(_ id: UUID, from other: ClipsModel, to tab: UUID, at place: ClipPlace?) {
        guard library.tab(tab)?.hasRoom(at: place) == true, let clip = other.library.clip(id) else { return }
        let decks = other.open.filter { $0.value.clip == id }
        library.add([clip], to: tab, at: place)
        for (number, clip) in decks { (open[number], other.open[number]) = (clip, nil) }
        other.library.remove(id)
        setNeedsUpdate()
    }

    /// Puts what is on it into a tab, as `ClipLibrary.add` does: clips, `moving` those that are in a tab
    /// already, else files and links. Whether there was any.
    @discardableResult
    func paste(_ pasteboard: NSPasteboard = .general, moving: Bool = false, to tab: UUID, at place: ClipPlace? = nil) -> Bool {
        let clips = Self.clips(on: pasteboard)
        guard clips.isEmpty else {
            if moving, let clip = clips.first, library.clip(clip.id) != nil {
                library.move(clip.id, to: tab, at: place)
            } else if moving, let clip = clips.first, let other = others().first(where: { $0.library.clip(clip.id) != nil }) {
                take(clip.id, from: other, to: tab, at: place)
            } else {
                // One that was cut is still the same.
                let isThere = { [library, others] id in library.clip(id) != nil || others().contains { $0.library.clip(id) != nil } }
                library.add(clips.map { isThere($0.id) ? $0.copy : $0 }, to: tab, at: place)
            }
            return true
        }
        let urls = Self.media(on: pasteboard)
        guard !urls.isEmpty else {
            problems.send("No clips, files or links to add")
            return false
        }
        add(urls, to: tab, at: place)
        return true
    }
}
