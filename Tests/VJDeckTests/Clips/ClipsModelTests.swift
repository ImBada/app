import Combine
import QuartzCore
import XCTest

/// Presses on clips, on real decks and Master Output, and what the Clips window's inputs do.
@MainActor
final class ClipsModelTests: XCTestCase {
    private static let suite = "ClipsModelTests"
    private var defaults: UserDefaults!
    private var directory: URL!
    private var restoreMaster: () -> Void = {}
    private var players: [Int: PlayerViewModel] = [:]
    private let decks = CurrentValueSubject<[Int: PlayerViewModel], Never>([:])
    private var master: MasterOutputViewModel!
    private var midi: MIDIViewModel!
    private var library: ClipLibrary!
    private var model: ClipsModel!
    private var problems: [String] = []
    private var subscription: AnyCancellable?
    /// What the web videos give.
    private var downloaded: [URL: Result<String, Error>] = [:]
    private var downloadStarts: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        PlaylistViewModel.shared.activeDecks = [:]
        master = MasterOutputViewModel()
        master.crossfade = 0
        master.masterOpacity = 1
        midi = MIDIViewModel(deck: MIDIMappingStore.clipsDeck, liveInputsEnabled: false)
        midi.store.mappings = [:]
        make()
    }

    override func tearDown() async throws {
        midi.cancelMapping()
        midi.store.mappings = [:]
        subscription = nil
        model = nil
        library = nil
        midi = nil
        master.deactivate()
        master = nil
        decks.send([:])
        for player in players.values { player.cleanup() }
        players = [:]
        MiniDeckRegistry.shared.unregister(101)
        restoreMaster()
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: Self.suite)
        try await super.tearDown()
    }

    private func make(opens: Bool = true) {
        library = ClipLibrary(url: directory.appendingPathComponent("clips.json"), defaults: defaults)
        let downloads = ClipDownloads(cache: WebVideoCache(rootDirectory: directory.appendingPathComponent("Cache"))) { [weak self] url, report in
            let result = try await self?.startDownload(url)
            guard let result else { throw CancellationError() }
            let title = try result.get()
            report(.processing)
            let file = await self!.directory.appendingPathComponent("\(url.lastPathComponent).mp4")
            try? FileManager.default.copyItem(at: TestPaths.fixture("core-red-silent.mp4"), to: file)
            return WebVideoDownloadResult(provider: .web, sourceURL: url, stableID: url.lastPathComponent, title: title, localURL: file, cacheLease: nil)
        }
        model = ClipsModel(library: library, master: master, midi: midi, downloads: downloads, decks: decks.eraseToAnyPublisher(), defaults: defaults)
        subscription = model.problems.sink { [weak self] in self?.problems.append($0) }
        if opens { model.windowDidOpen() }
    }

    private func startDownload(_ url: URL) async throws -> Result<String, Error> {
        downloadStarts.append(url)
        while downloaded[url] == nil { try await Task.sleep(for: .milliseconds(5)) }
        return downloaded[url]!
    }

    // MARK: Helpers

    @discardableResult
    private func openDeck(_ number: Int) -> PlayerViewModel {
        let player = MiniDeckNumbers.isMini(number) ? PlayerViewModel(miniDeckNumber: number, defaults: defaults) : PlayerViewModel(defaults: defaults)
        players[number] = player
        if MiniDeckNumbers.isMini(number) {
            MiniDeckRegistry.shared.register(number, player: player)
        } else {
            PlaylistViewModel.shared.activeDecks[number] = player
        }
        decks.send(players)
        return player
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 5
        while !condition(), CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what)
    }

    /// What was changed is known in the next turn.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(30)) }

    /// Copies, whose file names are their names. Returns the clips in the tab shown.
    @discardableResult
    private func addClips(_ names: [String], _ fixture: String = "core-long-silent.mp4") async throws -> [UUID] {
        let urls = try names.map { name in
            let url = directory.appendingPathComponent("\(name).\((fixture as NSString).pathExtension)")
            try FileManager.default.copyItem(at: TestPaths.fixture(fixture), to: url)
            return url
        }
        let count = library.selected.clips.count
        model.add(urls, to: library.selectedID)
        try await waitUntil("added") { self.library.selected.clips.count == count + names.count }
        let clips = Array(library.selected.clips.suffix(names.count))
        try await waitUntil("found") { clips.allSatisfy { self.model.url(of: $0) != nil } }
        return clips.map(\.id)
    }

    private func isPlaying(_ player: PlayerViewModel, _ name: String) -> Bool {
        player.loadedVideoURL?.deletingPathExtension().lastPathComponent == name && player.isVideoLoaded && player.playbackState == .playing
    }

    private func press(_ number: UInt8, isNote: Bool = true) {
        for (status, value) in [(isNote ? UInt8(0x90) : 0xB0, UInt8(127)), (isNote ? 0x80 : 0xB0, 0)] {
            midi.processMIDIForTesting(MIDIMessageWithSource(status: status, data1: number, data2: value, sourceID: 42, sourceName: "Test",
                                                             receivedAtNanoseconds: DispatchTime.now().uptimeNanoseconds))
        }
    }

    private func map(_ target: ClipMappingTarget, _ note: UInt8) {
        XCTAssertTrue(midi.store.setMapping(MIDIMap(target: .clip(target), channel: 0, noteOrCC: note, isCC: false, deviceID: 0, deviceName: MIDIMap.allDevicesName)))
    }

    // MARK: Playing

    func testAPressPlaysOnTheTabsDeck() async throws {
        let one = openDeck(1)
        let two = openDeck(2)
        let clips = try await addClips(["a", "b"])
        XCTAssertEqual(model.deck(of: library.selected), 1)
        model.press(clips[0])
        XCTAssertEqual(model.decks(with: clips[0]), [1], "At once")
        try await waitUntil("plays") { self.isPlaying(one, "a") }
        XCTAssertTrue(one.isLooping)
        XCTAssertEqual(one.videoTitle, "a")
        XCTAssertEqual(library.selected.deck, 1)

        model.setDeck(2)
        XCTAssertEqual(model.decks(with: clips[0]), [1], "It stays where it is")
        model.press(clips[1])
        try await waitUntil("plays") { self.isPlaying(two, "b") }
        XCTAssertTrue(isPlaying(one, "a"))
        model.press(clips[1], on: 1)
        try await waitUntil("plays") { self.isPlaying(one, "b") }
        XCTAssertEqual(model.decks(with: clips[1]), [1, 2])
        XCTAssertEqual(library.selected.deck, 2)
        XCTAssertEqual(model.presence(of: clips[0]), .none)
        XCTAssertEqual(problems, [])
    }

    func testAPressOnWhatPlaysStartsItAgain() async throws {
        let deck = openDeck(1)
        let clips = try await addClips(["a"], "core-long-gop.mp4")
        model.press(clips[0])
        // Still opening: it plays as soon as it is there, once.
        model.press(clips[0])
        try await waitUntil("plays") { self.isPlaying(deck, "a") }
        try await waitUntil("goes on") { deck.normalizedPosition * deck.durationSeconds > 0.3 }
        XCTAssertGreaterThan(model.progress(on: 1) ?? 0, 0)
        model.press(clips[0])
        try await waitUntil("starts again") { deck.normalizedPosition * deck.durationSeconds < 0.2 }
        XCTAssertTrue(isPlaying(deck, "a"))
        deck.pause()
        model.press(clips[0])
        try await waitUntil("plays again") { self.isPlaying(deck, "a") }
    }

    func testAMiniDeckIsEmptiedByThePressThatFilledIt() async throws {
        let mini = openDeck(101)
        let clips = try await addClips(["a", "b"])
        XCTAssertEqual(model.deck(of: library.selected), 101)
        model.press(clips[0])
        try await waitUntil("plays") { self.isPlaying(mini, "a") }
        model.press(clips[1])
        try await waitUntil("plays") { self.isPlaying(mini, "b") }
        model.press(clips[1])
        try await waitUntil("empty") { !mini.isVideoLoaded }
        try await settle()
        XCTAssertEqual(model.open, [:])
        // One that is still on its way too.
        model.press(clips[0])
        model.press(clips[0])
        try await settle()
        try await settle()
        XCTAssertFalse(mini.isVideoLoaded)
        XCTAssertEqual(model.open, [:])
    }

    func testAClipIsGoneFromADeckThatOpensSomethingElse() async throws {
        let deck = openDeck(1)
        let clips = try await addClips(["a"])
        model.press(clips[0])
        try await waitUntil("plays") { self.isPlaying(deck, "a") }
        XCTAssertTrue(deck.loadVideo(url: TestPaths.fixture("core-red-silent.mp4")))
        try await waitUntil("gone") { self.model.open.isEmpty }
        model.press(clips[0])
        try await waitUntil("plays") { self.isPlaying(deck, "a") }
        model.eject(1)
        try await waitUntil("gone") { self.model.open.isEmpty }
        XCTAssertFalse(deck.isVideoLoaded)
        model.press(clips[0])
        try await waitUntil("plays") { self.isPlaying(deck, "a") }
        decks.send([:])
        XCTAssertEqual(model.open, [:], "With its deck")
    }

    func testAClipWhoseFileChangedOpensTheNewOne() async throws {
        let deck = openDeck(1)
        let mini = openDeck(101)
        let clips = try await addClips(["a", "b"])
        model.press(clips[0], on: 1)
        model.press(clips[0], on: 101)
        try await waitUntil("plays") { self.isPlaying(deck, "a") && self.isPlaying(mini, "a") }
        // Moved while it is open: it is the same clip, so a mini deck drops it.
        let moved = directory.appendingPathComponent("moved.mp4")
        try FileManager.default.moveItem(at: directory.appendingPathComponent("a.mp4"), to: moved)
        model.windowDidOpen()
        try await waitUntil("found") { self.model.url(of: self.library.clip(clips[0])!)?.lastPathComponent == "moved.mp4" }
        XCTAssertEqual(model.decks(with: clips[0]), [1, 101])
        model.press(clips[0], on: 1)
        try await waitUntil("plays the moved one") { self.isPlaying(deck, "moved") }
        model.press(clips[0], on: 101)
        try await waitUntil("empty") { !mini.isVideoLoaded }

        // Replaced, it is not what the decks have.
        model.press(clips[1], on: 1)
        model.press(clips[1], on: 101)
        try await waitUntil("plays") { self.isPlaying(deck, "b") && self.isPlaying(mini, "b") }
        model.setFile(moved, of: clips[1], keepsName: false)
        try await waitUntil("replaced") { self.model.url(of: self.library.clip(clips[1])!)?.lastPathComponent == "moved.mp4" }
        XCTAssertEqual(model.decks(with: clips[1]), [])
        model.press(clips[1], on: 1)
        model.press(clips[1], on: 101)
        try await waitUntil("plays the new one") { self.isPlaying(deck, "moved") && self.isPlaying(mini, "moved") }
        XCTAssertEqual(model.decks(with: clips[1]), [1, 101])
    }

    func testAFileThatWasSavedAgainOpensAgain() async throws {
        let deck = openDeck(1)
        let clip = try await addClips(["a"])[0]
        model.press(clip)
        try await waitUntil("plays") { self.isPlaying(deck, "a") }
        let (length, picture) = (deck.durationSeconds, model.pictureKey(of: library.clip(clip)!))
        let file = directory.appendingPathComponent("a.mp4")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: TestPaths.fixture("core-red-silent.mp4"), to: file)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        model.windowDidOpen()
        try await waitUntil("seen") { self.model.pictureKey(of: self.library.clip(clip)!) != picture }
        XCTAssertEqual(model.decks(with: clip), [1], "The old one goes on")
        model.press(clip)
        try await waitUntil("plays the new one") { self.isPlaying(deck, "a") && deck.durationSeconds < length - 1 }
        model.press(clip)
        XCTAssertTrue(deck.isVideoLoaded, "Now it only starts again")

        // One that the deck asks about is not there after a no: it asks again.
        let last = model.pictureKey(of: library.clip(clip)!)
        try Data(repeating: 7, count: 4000).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: file.path)
        model.windowDidOpen()
        try await waitUntil("seen") { self.model.pictureKey(of: self.library.clip(clip)!) != last }
        for _ in 0..<2 {
            model.press(clip)
            try await waitUntil("asks") { deck.mediaLoadPreflight.needsConfirmation }
            deck.mediaLoadPreflight.cancel()
            try await settle()
        }
    }

    private func key(_ character: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
    }

    func testKeysAreLearnedOnlyWhereTheyAreMeant() throws {
        midi.toggleMappingMode()
        midi.selectClipForMapping(.place(.bank(0)))
        press(36)
        XCTAssertEqual(midi.store.pendingClip, .place(.bank(1)))
        // Typed in another window.
        midi.learnsKeys = { false }
        XCTAssertFalse(midi.processKeyboardEventForTesting(try key("i", 34)))
        midi.learnsKeys = { true }
        // For the menu: nobody picked this place for it.
        XCTAssertFalse(midi.processKeyboardEventForTesting(try key("p", 35, .command)))
        XCTAssertEqual(midi.store.pendingClip, .place(.bank(1)))
        XCTAssertFalse(midi.store.hasMapping(for: .clip(.place(.bank(1)))))
        midi.processKeyboardEventForTesting(try key("i", 34))
        XCTAssertTrue(midi.store.hasMapping(for: .clip(.place(.bank(1)))))
        midi.selectClipForMapping(.place(.bank(5)))
        midi.processKeyboardEventForTesting(try key("p", 35, .command))
        XCTAssertTrue(midi.store.hasMapping(for: .clip(.place(.bank(5)))))
    }

    /// A file without a length asks as a long one does.
    func testWhatTheDeckAsksAboutIsNotThereYet() async throws {
        let deck = openDeck(1)
        let clips = try await addClips(["a"])
        let unknown = directory.appendingPathComponent("unknown.mp4")
        try Data(repeating: 7, count: 4000).write(to: unknown)
        model.add([unknown], to: library.selectedID)
        try await waitUntil("found") { self.library.selected.clips.last.flatMap { self.model.url(of: $0) } == unknown.standardizedFileURL
            || self.library.selected.clips.last.flatMap { self.model.url(of: $0) }?.lastPathComponent == "unknown.mp4" }
        let long = library.selected.clips[1].id
        model.setLooping(long, false)
        model.press(clips[0])
        try await waitUntil("plays") { self.isPlaying(deck, "a") }

        model.press(long)
        try await waitUntil("asks") { deck.mediaLoadPreflight.needsConfirmation }
        model.press(long)
        try await settle()
        XCTAssertTrue(deck.mediaLoadPreflight.needsConfirmation, "It asks once")
        XCTAssertEqual(model.decks(with: clips[0]), [1])
        XCTAssertEqual(model.decks(with: long), [])
        XCTAssertTrue(deck.isLooping)
        deck.mediaLoadPreflight.cancel()
        try await settle()
        XCTAssertTrue(isPlaying(deck, "a"))
        XCTAssertEqual(model.decks(with: clips[0]), [1])
        XCTAssertTrue(deck.isLooping)

        model.press(long)
        try await waitUntil("asks") { deck.mediaLoadPreflight.needsConfirmation }
        // Something else comes instead.
        XCTAssertTrue(deck.loadVideo(url: TestPaths.fixture("core-red-silent.mp4")))
        try await waitUntil("gone") { self.model.open.isEmpty && deck.isVideoLoaded }
        XCTAssertTrue(deck.isLooping)

        model.press(long)
        try await waitUntil("asks") { deck.mediaLoadPreflight.needsConfirmation }
        var wasThere = false
        let marks = model.changes.sink { [weak self] in if self?.model.decks(with: long) == [1] { wasThere = true } }
        deck.mediaLoadPreflight.confirm()
        try await waitUntil("there, though it cannot be opened") { wasThere && self.model.open.isEmpty }
        XCTAssertFalse(deck.isLooping)
        marks.cancel()
    }

    func testLoopIsTheClips() async throws {
        let deck = openDeck(1)
        let clips = try await addClips(["a", "b"])
        model.setLooping(clips[0], false)
        model.press(clips[0])
        try await waitUntil("plays") { self.isPlaying(deck, "a") }
        XCTAssertFalse(deck.isLooping)
        model.setLooping(clips[0], true)
        XCTAssertTrue(deck.isLooping, "On the deck that has it now")
        model.setLooping(clips[1], false)
        XCTAssertTrue(deck.isLooping)
        model.press(clips[1])
        XCTAssertFalse(deck.isLooping)
    }

    func testWhatCannotBePlayedSaysWhy() async throws {
        let clips = try await addClips(["a", "b"])
        model.press(clips[0])
        XCTAssertEqual(problems, ["No deck is open"])
        XCTAssertNil(library.selected.deck)
        openDeck(101)
        library.setDeck(2, of: library.selectedID)
        model.press(clips[0])
        XCTAssertEqual(problems.last, "Deck 2 is closed", "Not on another one, which may be on Master")
        library.setDeck(101, of: library.selectedID)
        let image = directory.appendingPathComponent("still.png")
        try XCTUnwrap(NSImage(size: NSSize(width: 8, height: 8), flipped: false) { _ in true }.tiffRepresentation).write(to: image)
        model.add([image], to: library.selectedID)
        try await waitUntil("added") { self.library.selected.clips.count == 3 && self.model.url(of: self.library.selected.clips[2]) != nil }
        model.press(library.selected.clips[2].id)
        XCTAssertEqual(problems.last, "Mini decks play videos only")

        try FileManager.default.removeItem(at: directory.appendingPathComponent("a.mp4"))
        model.windowDidOpen()
        try await waitUntil("missing") { self.model.state(of: self.library.selected.clips[0]) == .missing }
        model.press(clips[0])
        XCTAssertEqual(problems.last, "“a” is missing")
        XCTAssertEqual(model.open, [:])
        // Found again it keeps its name; another file brings its own.
        model.setFile(directory.appendingPathComponent("b.mp4"), of: clips[0], keepsName: true)
        try await waitUntil("found") { self.model.url(of: self.library.selected.clips[0]) != nil }
        XCTAssertEqual(library.selected.clips[0].name, "a")
        model.setFile(directory.appendingPathComponent("b.mp4"), of: clips[0], keepsName: false)
        try await waitUntil("replaced") { self.library.selected.clips[0].name == "b" }
    }

    func testTheMarksFollowMasterOutput() async throws {
        let one = openDeck(1)
        openDeck(2)
        let clips = try await addClips(["a"])
        master.deckA = 1
        master.deckB = 2
        model.press(clips[0])
        try await waitUntil("plays") { self.isPlaying(one, "a") }
        XCTAssertEqual(model.presence(of: clips[0]), .open, "Master Output is closed")
        master.activate()
        try await settle()
        XCTAssertEqual(model.presence(of: clips[0]), .onMaster)
        XCTAssertEqual(model.presence(of: library.selected), .onMaster)
        master.crossfade = 0.5
        try await settle()
        XCTAssertEqual(model.decksOnMaster, [1, 2])
        master.crossfade = 1
        try await settle()
        XCTAssertEqual(model.presence(of: library.selected), .open)
        master.crossfade = 0
        master.masterOpacity = 0
        try await settle()
        XCTAssertEqual(model.decksOnMaster, [])
    }

    // MARK: Web videos

    func testWebVideosAreDownloadedAheadTwoAtATime() async throws {
        make(opens: false)
        let deck = openDeck(1)
        let links = (0..<3).map { URL(string: "https://example.com/v\($0)")! }
        model.add(links, to: library.selectedID)
        try await waitUntil("added") { self.library.selected.clips.count == 3 }
        try await settle()
        XCTAssertEqual(downloadStarts, [], "Not before the window is used")
        model.windowDidOpen()
        try await waitUntil("two") { self.downloadStarts.count == 2 }
        try await settle()
        XCTAssertEqual(downloadStarts, Array(links.prefix(2)))
        let clips = library.selected.clips
        model.press(clips[0].id)
        XCTAssertEqual(problems, ["“example.com” is still downloading"])

        downloaded[links[0]] = .success("Neon")
        try await waitUntil("third") { self.downloadStarts.count == 3 }
        try await waitUntil("there") { self.model.url(of: self.library.selected.clips[0]) != nil }
        XCTAssertEqual(library.selected.clips[0].name, "Neon")
        model.press(clips[0].id)
        try await waitUntil("plays") { self.isPlaying(deck, "v0") }

        downloaded[links[1]] = .failure(URLError(.timedOut))
        try await waitUntil("failed") { if case .failed = self.model.state(of: clips[1]) { true } else { false } }
        model.press(clips[1].id)
        XCTAssertEqual(problems.last, "“example.com” could not be downloaded")
        downloaded[links[1]] = .success("Rain")
        model.retryDownload(of: clips[1])
        try await waitUntil("there") { self.library.selected.clips[1].name == "Rain" }

        library.remove(clips[2].id)
        XCTAssertEqual(downloadStarts.count, 4)
        // The same link again is there at once.
        model.add([links[0]], to: library.selectedID)
        try await waitUntil("again") { self.library.selected.clips.last?.name == "Neon" }
    }

    // MARK: Pasteboard

    func testClipsAreCopiedCutAndDragged() async throws {
        let pasteboard = NSPasteboard(name: .init("ClipsModelTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let clips = try await addClips(["a", "b", "c"])
        let tab = library.selectedID
        func names() -> [String] { library.selected.clips.map(\.name) }
        model.copy(clips[0], to: pasteboard)
        XCTAssertEqual(pasteboard.deckMediaURL?.lastPathComponent, "a.mp4", "For decks and Finder")
        XCTAssertTrue(model.paste(pasteboard, to: tab))
        XCTAssertEqual(names(), ["a", "b", "c", "a"])
        XCTAssertNotEqual(library.selected.clips[3].id, clips[0])
        library.remove(clips[0])
        XCTAssertTrue(model.paste(pasteboard, to: tab, at: library.selected.place(of: clips[2])))
        XCTAssertEqual(names(), ["b", "a", "c", "a"])
        XCTAssertEqual(library.selected.clips[1].id, clips[0], "Cut and pasted it is the same")
        XCTAssertTrue(model.paste(pasteboard, moving: true, to: tab, at: library.selected.place(of: clips[1])))
        XCTAssertEqual(names(), ["a", "b", "c", "a"])
        let other = library.addTab()
        XCTAssertTrue(model.paste(pasteboard, moving: true, to: other))
        XCTAssertEqual(names(), ["a"])
        XCTAssertEqual(library.tab(tab)?.clips.map(\.name), ["b", "c", "a"])

        // Files and folders from Finder, what cannot be a clip left out.
        let text = directory.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: text)
        let folder = directory.appendingPathComponent("Folder/Inner", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["y.mp4", "z.asf", "z.txt"] { try Data("x".utf8).write(to: folder.appendingPathComponent(name)) }
        try Data("x".utf8).write(to: folder.deletingLastPathComponent().appendingPathComponent("x.mkv"))
        pasteboard.clearContents()
        pasteboard.writeObjects([text as NSURL, folder.deletingLastPathComponent() as NSURL, directory.appendingPathComponent("b.mp4") as NSURL])
        XCTAssertTrue(model.paste(pasteboard, to: other, at: library.selected.place(of: clips[0])))
        try await waitUntil("added") { names() == ["x", "y", "z", "b", "a"] }
        pasteboard.clearContents()
        pasteboard.writeObjects([text as NSURL])
        XCTAssertTrue(model.paste(pasteboard, to: other))
        try await waitUntil("told") { self.problems == ["Clips are videos, images and PDFs"] }
        pasteboard.clearContents()
        pasteboard.setString("hello", forType: .string)
        XCTAssertFalse(model.paste(pasteboard, to: other))
        XCTAssertEqual(problems.last, "No clips, files or links to add")
        pasteboard.clearContents()
        XCTAssertFalse(model.canPaste(pasteboard))
        pasteboard.setString("https://example.com/watch look at this", forType: .string)
        XCTAssertFalse(model.paste(pasteboard, to: other), "A text, not a link")
        // A link that was copied as text.
        pasteboard.clearContents()
        pasteboard.setString("https://example.com/watch", forType: .string)
        XCTAssertTrue(model.paste(pasteboard, to: other))
        try await waitUntil("added") { self.library.selected.clips.last?.webURL?.absoluteString == "https://example.com/watch" }
        pasteboard.clearContents()
        pasteboard.setString("https://example.com/1\nhttps://example.com/2\n", forType: .string)
        XCTAssertTrue(model.paste(pasteboard, to: other))
        try await waitUntil("added") { self.library.selected.clips.suffix(2).map { $0.webURL?.lastPathComponent } == ["1", "2"] }
    }

    // MARK: Inputs

    func testInputsActOnTheTabShown() async throws {
        let one = openDeck(1)
        let two = openDeck(2)
        try await addClips(["a", "b"])
        let first = library.selectedID
        let second = library.addTab()
        try await addClips(["x"])
        library.setDeck(2, of: second)
        map(.place(.bank(0)), 36)
        map(.place(.bank(1)), 37)
        map(.nextTab, 38)
        map(.tab(first), 39)
        map(.deck(2), 40)
        model.windowDidClose()
        press(36)
        try await settle()
        XCTAssertEqual(model.open, [:], "Its window is closed")
        model.windowDidOpen()
        press(36)
        try await waitUntil("plays") { self.isPlaying(two, "x") }
        press(37)
        XCTAssertEqual(model.open.count, 1, "An empty place")
        press(39)
        XCTAssertEqual(library.selectedID, first)
        press(37)
        try await waitUntil("plays") { self.isPlaying(one, "b") }
        press(40)
        XCTAssertEqual(library.selected.deck, 2)
        press(38)
        XCTAssertEqual(library.selectedID, second)
        model.windowDidClose()
        press(38)
        XCTAssertEqual(library.selectedID, second)
    }

    func testTheNextPlaceWaitsAfterEachPad() async throws {
        map(.place(.bank(2)), 50)
        midi.toggleMappingMode()
        midi.selectClipForMapping(.place(.bank(0)))
        press(36)
        XCTAssertEqual(midi.store.pendingClip, .place(.bank(1)))
        press(37)
        XCTAssertEqual(midi.store.pendingClip, .place(.bank(3)), "Past the one that has an input")
        XCTAssertNil(model.takenInput)

        // One that is used here goes only when told to.
        press(36)
        XCTAssertEqual(midi.store.pendingClip, .place(.bank(3)))
        XCTAssertEqual(model.takenInput?.map.text(usedBy: model.takenInput?.users ?? []), "Note 36: Clips · Bank · 1 uses it")
        XCTAssertTrue(midi.store.hasMapping(for: .clip(.place(.bank(0)))))
        model.moveTakenInput()
        XCTAssertFalse(midi.store.hasMapping(for: .clip(.place(.bank(0)))))
        XCTAssertTrue(midi.store.hasMapping(for: .clip(.place(.bank(3)))))
        XCTAssertEqual(midi.store.pendingClip, .place(.bank(4)))
        XCTAssertNil(model.takenInput)

        midi.selectClipForMapping(.place(.bank(3)))
        model.clearWaitingInputs()
        XCTAssertFalse(midi.store.hasMapping(for: .clip(.place(.bank(3)))))
        XCTAssertEqual(midi.store.pendingClip, .place(.bank(3)))
        midi.cancelMapping()
        XCTAssertNil(midi.store.pendingClip)
        XCTAssertEqual(model.open, [:], "Nothing played meanwhile")
    }

    func testAnInputOfAnotherWindowIsAskedFor() throws {
        let other = MIDIMappingStore.forDeck(MIDIMappingStore.timecodeDeck)
        let before = other.mappings
        defer { other.mappings = before }
        XCTAssertTrue(other.setMapping(MIDIMap(action: .playPause, channel: 0, noteOrCC: 60, isCC: false, deviceID: 0, deviceName: MIDIMap.allDevicesName)))
        midi.toggleMappingMode()
        midi.selectClipForMapping(.nextTab)
        press(60)
        XCTAssertEqual(model.takenInput?.users.count, 1)
        XCTAssertFalse(midi.store.hasMapping(for: .clip(.nextTab)))
        model.moveTakenInput()
        XCTAssertTrue(midi.store.hasMapping(for: .clip(.nextTab)))
        XCTAssertTrue(other.mappings(for: .playPause).isEmpty)
        XCTAssertNil(midi.store.pendingClip, "No other tab button after it")
    }

    func testTheLEDsShowTheTab() async throws {
        openDeck(1)
        let clips = try await addClips(["a", "b"])
        let first = library.selectedID
        let second = library.addTab()
        library.select(first)
        map(.place(.bank(0)), 36)
        map(.place(.bank(1)), 37)
        map(.tab(first), 38)
        map(.tab(second), 39)
        map(.deck(1), 40)
        var lit: [UInt8: UInt8] = [:]
        midi.feedbackSenderForTesting = {
            lit[$0.data1] = $0.data2
            return true
        }
        func on() -> [UInt8] { lit.filter { $0.value > 0 }.keys.sorted() }
        model.windowDidClose()
        model.windowDidOpen()
        try await settle()
        XCTAssertEqual(on(), [38, 40])
        model.press(clips[1])
        XCTAssertEqual(on(), [37, 38, 40])
        library.select(second)
        XCTAssertEqual(on(), [39, 40])
        library.select(first)
        XCTAssertEqual(on(), [37, 38, 40])
        model.windowDidClose()
        XCTAssertEqual(on(), [])
    }

    func testATabTakesItsInputWithIt() {
        let first = library.selectedID
        library.addTab()
        map(.tab(first), 36)
        model.deleteTab(first)
        XCTAssertEqual(midi.store.mappings.count, 0)
        // One that waits for its input does not wait on.
        let second = library.addTab()
        midi.toggleMappingMode()
        midi.selectClipForMapping(.tab(second))
        model.deleteTab(second)
        press(41)
        XCTAssertNil(midi.store.pendingClip)
        XCTAssertEqual(midi.store.mappings.count, 0)
    }

    // MARK: Matrix

    /// Copies in the row of a deck, from its first column.
    private func fill(_ deck: Int, _ names: [String]) async throws -> [UUID] {
        let urls = try names.map { name in
            let url = directory.appendingPathComponent("\(name).mp4")
            try FileManager.default.copyItem(at: TestPaths.fixture("core-long-silent.mp4"), to: url)
            return url
        }
        model.add(urls, to: library.selectedID, at: .matrix(deck: deck, column: 0))
        func clips() -> [Clip] { names.indices.compactMap { library.selected.clip(at: .matrix(deck: deck, column: $0)) } }
        try await waitUntil("found") { clips().count == names.count && clips().allSatisfy { self.model.url(of: $0) != nil } }
        return clips().map(\.id)
    }

    func testAMatrixPlaysEachRowOnItsDeck() async throws {
        let one = openDeck(1)
        let mini = openDeck(101)
        model.addTab(.matrix)
        XCTAssertEqual(library.selected.rows.map(\.deck), [101, 1], "Those that are open")
        let bottom = try await fill(1, ["a", "b"])
        let top = try await fill(101, ["m", "n"])
        model.press(bottom[0])
        model.press(top[0])
        try await waitUntil("plays") { self.isPlaying(one, "a") && self.isPlaying(mini, "m") }
        XCTAssertEqual(model.decks(with: library.selected), [1, 101])
        XCTAssertNil(library.selected.deck)

        // A column takes nothing off: it starts again what is there.
        try await waitUntil("goes on") { mini.normalizedPosition * mini.durationSeconds > 0.3 }
        model.pressColumn(0)
        try await waitUntil("starts again") { mini.normalizedPosition * mini.durationSeconds < 0.2 }
        XCTAssertTrue(isPlaying(one, "a") && isPlaying(mini, "m"))
        library.clear([.matrix(deck: 1, column: 1)], of: library.selectedID)
        model.pressColumn(1)
        try await waitUntil("plays") { self.isPlaying(mini, "n") }
        XCTAssertTrue(isPlaying(one, "a"), "An empty place leaves its deck alone")
        model.pressColumn(5)
        XCTAssertEqual(problems, [])

        model.press(top[1])
        try await waitUntil("off") { !mini.isVideoLoaded }
        // On the deck of its row, wherever it is moved.
        library.move(top[1], to: library.selectedID, at: .matrix(deck: 1, column: 3))
        model.press(top[1])
        try await waitUntil("plays") { self.isPlaying(one, "n") }
        model.eject(1)
        try await waitUntil("empty") { !one.isVideoLoaded }

        players.removeValue(forKey: 1)?.cleanup()
        PlaylistViewModel.shared.activeDecks[1] = nil
        decks.send(players)
        model.press(top[1])
        XCTAssertEqual(problems, ["Deck 1 is closed"])
        try FileManager.default.removeItem(at: directory.appendingPathComponent("m.mp4"))
        model.windowDidOpen()
        try await waitUntil("missing") { self.model.state(of: self.library.clip(top[0])!) == .missing }
        library.move(bottom[0], to: library.selectedID, at: .matrix(deck: 1, column: 0))
        model.pressColumn(0)
        XCTAssertEqual(problems.last, "“m” is missing · Deck 1 is closed")
    }

    /// The pads of the Banks play a Matrix too: only the tab shown takes them.
    func testABankAndAMatrixShareInputs() async throws {
        let one = openDeck(1)
        try await addClips(["bank"])
        let bank = library.selectedID
        let matrix = model.addTab(.matrix)
        _ = try await fill(1, ["matrix"])
        map(.place(.bank(0)), 36)
        midi.toggleMappingMode()
        midi.selectClipForMapping(.place(.matrix(deck: 1, column: 0)))
        press(36)
        XCTAssertNil(model.takenInput)
        XCTAssertTrue(midi.store.hasMapping(for: .clip(.place(.matrix(deck: 1, column: 0)))))
        XCTAssertTrue(midi.store.hasMapping(for: .clip(.place(.bank(0)))))
        XCTAssertEqual(midi.store.pendingClip, .place(.matrix(deck: 1, column: 1)), "The next one in the row")
        // A tab's is there with both.
        map(.tab(bank), 38)
        press(38)
        XCTAssertNotNil(model.takenInput)
        library.select(bank)
        XCTAssertNil(midi.store.pendingClip, "It is out of sight")
        midi.cancelMapping()

        press(36)
        try await waitUntil("plays") { self.isPlaying(one, "bank") }
        library.select(matrix)
        press(36)
        try await waitUntil("plays") { self.isPlaying(one, "matrix") }
        XCTAssertEqual(midi.store.mappings(for: .clip(.place(.bank(0)))).count, 1)

        // One place of a Matrix cannot have another's.
        midi.toggleMappingMode()
        midi.selectClipForMapping(.column(0))
        press(36)
        XCTAssertEqual(model.takenInput?.users.count, 1)
        press(50)
        XCTAssertEqual(midi.store.pendingClip, .column(1))
        midi.cancelMapping()
        one.pause()
        press(50)
        try await waitUntil("the column plays") { self.isPlaying(one, "matrix") }
    }

    func testKeysAndOSCAreSharedToo() async throws {
        let one = openDeck(1)
        try await addClips(["bank"])
        let bank = library.selectedID
        let matrix = model.addTab(.matrix)
        _ = try await fill(1, ["matrix"])
        for (tab, target) in [(bank, ClipMappingTarget.place(.bank(0))), (matrix, .place(.matrix(deck: 1, column: 0)))] {
            library.select(tab)
            midi.toggleMappingMode()
            midi.selectClipForMapping(target)
            midi.processKeyboardEventForTesting(try key("i", 34))
            midi.cancelMapping()
            XCTAssertTrue(midi.store.setMapping(MIDIMap(target: .clip(target), oscAddress: "/clip")), target.name)
        }
        for (tab, name) in [(bank, "bank"), (matrix, "matrix")] {
            library.select(tab)
            midi.processKeyboardEventForTesting(try key("i", 34))
            midi.processKeyboardEventForTesting(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "i", charactersIgnoringModifiers: "i", isARepeat: false, keyCode: 34)))
            try await waitUntil("by key") { self.isPlaying(one, name) }
            model.eject(1)
            try await waitUntil("empty") { self.model.open.isEmpty }
            midi.processOSCForTesting(OSCInputMessage(address: "/clip", arguments: [.int32(1)]))
            midi.processOSCForTesting(OSCInputMessage(address: "/clip", arguments: [.int32(0)]))
            try await waitUntil("by OSC") { self.isPlaying(one, name) }
        }
    }

    func testTheLEDsOfAMatrix() async throws {
        openDeck(1)
        try await addClips(["a"])
        map(.place(.bank(0)), 36)
        map(.deck(1), 40)
        model.addTab(.matrix)
        let clip = try await fill(1, ["m"])[0]
        map(.place(.matrix(deck: 1, column: 0)), 37)
        map(.tab(library.selectedID), 38)
        var lit: [UInt8: UInt8] = [:]
        midi.feedbackSenderForTesting = {
            lit[$0.data1] = $0.data2
            return true
        }
        model.windowDidClose()
        model.windowDidOpen()
        try await settle()
        XCTAssertEqual(lit.filter { $0.value > 0 }.keys.sorted(), [38])
        model.press(clip)
        XCTAssertEqual(lit.filter { $0.value > 0 }.keys.sorted(), [37, 38])
        library.select(offset: 1)
        XCTAssertEqual(lit.filter { $0.value > 0 }.keys.sorted(), [40])
    }

    func testClipsAreCutAndDraggedInAMatrix() async throws {
        let pasteboard = NSPasteboard(name: .init("ClipsModelTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        openDeck(1)
        let matrix = model.addTab(.matrix)
        let clips = try await fill(1, ["a", "b"])
        func names() -> [String?] { library.selected.rows[0].clips.prefix(4).map { $0?.name } }
        model.copy(clips[0], to: pasteboard)
        XCTAssertTrue(model.paste(pasteboard, moving: true, to: matrix, at: .matrix(deck: 1, column: 1)))
        XCTAssertEqual(names(), ["b", "a", nil, nil])
        XCTAssertTrue(model.paste(pasteboard, to: matrix, at: .matrix(deck: 1, column: 3)))
        XCTAssertEqual(names(), ["b", "a", nil, "a"])
        XCTAssertNotEqual(library.selected.clip(at: .matrix(deck: 1, column: 3))?.id, clips[0])
        pasteboard.clearContents()
        pasteboard.writeObjects(["a", "b"].map { directory.appendingPathComponent("\($0).mp4") as NSURL })
        XCTAssertTrue(model.paste(pasteboard, to: matrix, at: .matrix(deck: 1, column: 2)))
        try await waitUntil("added") { names()[2] == "a" && self.library.selected.clip(at: .matrix(deck: 1, column: 4))?.name == "b" }
    }

    /// Files are read off the main thread: the place can have another clip by then.
    func testFilesThatComeLateTakeNoOtherClipsPlace() async throws {
        openDeck(1)
        let matrix = model.addTab(.matrix)
        let clips = try await fill(1, ["a", "b", "c", "d"])
        for id in clips { library.remove(id) }
        func file(_ name: String) -> URL { directory.appendingPathComponent("\(name).mp4") }
        func names() -> [String?] { library.selected.rows[0].clips.map { $0?.name } }
        model.add(["a", "b", "c"].map(file), to: matrix, at: .matrix(deck: 1, column: 1))
        model.add([file("d")], to: matrix, at: .matrix(deck: 1, column: 2))
        try await waitUntil("added") { self.library.selected.allClips.count == 4 }
        XCTAssertEqual(names(), [nil, "a", "b", "c", "d", nil])

        // A column comes before the empty place, and before the clip that is replaced.
        model.add([file("a")], to: matrix, at: .matrix(deck: 1, column: 0))
        library.addColumn(to: matrix, at: 0)
        model.add([file("d")], to: matrix, at: .matrix(deck: 1, column: 2))
        library.addColumn(to: matrix, at: 0)
        try await waitUntil("added") { self.library.selected.allClips.count == 5 && names()[3] == "d" }
        XCTAssertEqual(names(), ["a", nil, nil, "d", "b", "c", "d", nil])
    }

    // MARK: Layouts

    func testALayoutBringsEverythingBack() async throws {
        try await addClips(["a", "b"])
        let first = library.selectedID
        library.setDeck(2, of: first)
        let matrix = library.addTab(.matrix, rows: [1, 101])
        library.add([Clip(name: "m", file: nil)], to: matrix, at: .matrix(deck: 101, column: 7))
        library.select(first)
        model.setPerRow(8)
        model.setTileStep(4)
        model.setSidebarVisible(false)
        model.setSidebarWidth(200)
        let tabs = library.tabs
        let saved = try JSONDecoder().decode(LayoutState.Clips.self, from: JSONEncoder().encode(model.layoutState))
        library.deleteTab(first)
        model.setPerRow(2)
        model.setTileStep(0)
        model.setSidebarVisible(true)
        model.setSidebarWidth(120)
        model.restore(saved)
        XCTAssertEqual(library.tabs, tabs)
        XCTAssertEqual(library.selectedID, first)
        XCTAssertEqual([model.perRow, model.tileStep], [8, 4])
        XCTAssertFalse(model.isSidebarVisible)
        XCTAssertEqual(model.sidebarWidth, 200)
        FXStorage.flush()
        make()
        XCTAssertEqual(model.layoutState, saved, "After a relaunch too")
    }
}
