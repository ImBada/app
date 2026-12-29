import AppKit
import Combine
import QuartzCore
import XCTest

/// Several Clips: their files, their inputs and their windows.
@MainActor
final class ClipsProfilesTests: XCTestCase {
    private static let suite = "ClipsProfilesTests"
    private let first = MIDIMappingStore.clipsDeck
    private var defaults: UserDefaults!
    private var directory: URL!
    private var restoreMaster: () -> Void = {}
    private var players: [Int: PlayerViewModel] = [:]
    private var minis: [Int: MiniDeckController] = [:]
    private let decks = CurrentValueSubject<[Int: PlayerViewModel], Never>([:])
    private var master: MasterOutputViewModel!
    private var downloads: ClipDownloads!
    private var downloadStarts: [URL] = []
    private var finishes = false
    private var libraries: ClipLibraries!
    private var clips: ClipsProfiles!
    private var windows: ClipsWindows!

    override func setUp() async throws {
        try await super.setUp()
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        PlaylistViewModel.shared.activeDecks = [:]
        resetStores()
        removeWindowKeys()
        master = MasterOutputViewModel()
        launch()
    }

    override func tearDown() async throws {
        for id in windows.open { windows.controller(id).window?.close() }
        clips.handlers.forEach { $0.cancelMapping() }
        weak var closedMaster = master
        (windows, clips, libraries, downloads) = (nil, nil, nil, nil)
        master.deactivate()
        master = nil
        decks.send([:])
        for mini in minis.values {
            mini.midi.cancelMapping()
            mini.midi.store.mappings = [:]
        }
        minis = [:]
        for player in players.values { player.cleanup() }
        players = [:]
        MiniDeckRegistry.shared.unregister(101)
        // A save still to come would write after the keys are gone.
        try await Task.sleep(for: .milliseconds(Int(WindowStateRecorder.settleDelay * 1000) + 100))
        XCTAssertNil(closedMaster, "Nothing of a Clips stays")
        AppTermination.hasBegun = false
        removeWindowKeys()
        resetStores()
        restoreMaster()
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: Self.suite)
        try await super.tearDown()
    }

    private func resetStores() {
        for number in MIDIMappingStore.shared.keys where MIDIMappingStore.isClips(number) && number != first { MIDIMappingStore.removeProfile(number) }
        // The test that deletes the first one took its store too.
        MIDIMappingStore.addProfiles([first])
        for store in MIDIMappingStore.shared.values { store.mappings = [:] }
        MIDIViewModel.activeMappingDeck = nil
    }

    private func removeWindowKeys() {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("clips") { UserDefaults.standard.removeObject(forKey: key) }
    }

    private func launch() {
        libraries = ClipLibraries(directory: directory, defaults: defaults)
        downloads = ClipDownloads(cache: WebVideoCache(rootDirectory: directory.appendingPathComponent("Cache"))) { [weak self] url, _ in
            await MainActor.run { self?.downloadStarts.append(url) }
            while await self?.finishes != true { try await Task.sleep(for: .milliseconds(5)) }
            let file = await self!.directory.appendingPathComponent("\(url.lastPathComponent).mp4")
            try? FileManager.default.copyItem(at: TestPaths.fixture("core-red-silent.mp4"), to: file)
            return WebVideoDownloadResult(provider: .web, sourceURL: url, stableID: "", title: "Neon", localURL: file, cacheLease: nil)
        }
        let pictures = ClipPictures()
        clips = ClipsProfiles(libraries: libraries, defaults: defaults) { [master, decks, defaults, downloads] library in
            ClipsModel(library: library, master: master!, midi: MIDIViewModel(deck: library.id, liveInputsEnabled: false), downloads: downloads,
                       pictures: pictures, decks: decks.eraseToAnyPublisher(), defaults: defaults!)
        }
        windows = ClipsWindows(clips: clips, miniDeck: { [weak self] in self?.minis[$0] })
    }

    /// Ends this run and starts the next, with the windows that were open.
    private func relaunch() {
        AppTermination.hasBegun = true
        windows.saveState()
        for id in windows.open { windows.controller(id).window?.close() }
        AppTermination.hasBegun = false
        FXStorage.flush()
        for number in MIDIMappingStore.shared.keys where MIDIMappingStore.isClips(number) { MIDIMappingStore.forDeck(number).reloadForTesting() }
        launch()
        windows.restore()
    }

    // MARK: Helpers

    private func model(_ id: Int) -> ClipsModel { clips.model(id) }
    private func library(_ id: Int) -> ClipLibrary { clips.model(id).library }
    private func window(_ id: Int) throws -> NSWindow { try XCTUnwrap(windows.controller(id).openWindow) }
    private func view(_ id: Int) throws -> ClipsWindowView { try XCTUnwrap(window(id).contentView as? ClipsWindowView) }
    private func names(_ id: Int) -> [String] { library(id).selected.clips.map(\.name) }
    private func notes(_ id: Int) -> [UInt8] { MIDIMappingStore.forDeck(id).sortedMappings.map(\.noteOrCC).sorted() }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 5
        while !condition(), CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what)
    }

    /// What was changed is known in the next turn.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(30)) }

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

    /// Files with these names, made once, in the Bank shown.
    @discardableResult
    private func addClips(_ names: [String], to id: Int) async throws -> [UUID] {
        let urls = names.map { directory.appendingPathComponent("\($0).mp4") }
        for url in urls where !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.copyItem(at: TestPaths.fixture("core-long-silent.mp4"), to: url)
        }
        let count = library(id).selected.clips.count
        model(id).add(urls, to: library(id).selectedID)
        try await waitUntil("added") { self.library(id).selected.clips.count == count + names.count }
        let added = library(id).selected.clips.suffix(names.count)
        if model(id).isWindowOpen { try await waitUntil("found") { added.allSatisfy { self.model(id).url(of: $0) != nil } } }
        return added.map(\.id)
    }

    private func input(_ target: MappingTarget, _ note: UInt8) -> MIDIMap {
        MIDIMap(target: target, channel: 0, noteOrCC: note, isCC: false, deviceID: 0, deviceName: MIDIMap.allDevicesName)
    }

    private func map(_ place: Int, _ note: UInt8, in id: Int) {
        XCTAssertTrue(MIDIMappingStore.forDeck(id).setMapping(input(.clip(.place(.bank(place))), note)))
    }

    /// A pad, as `MIDIService` sends it to every handler.
    private func press(_ note: UInt8) {
        for id in libraries.all.map(\.id) {
            for (status, value) in [(UInt8(0x90), UInt8(127)), (0x80, 0)] {
                model(id).midi.processMIDIForTesting(MIDIMessageWithSource(status: status, data1: note, data2: value, sourceID: 42, sourceName: "Test",
                                                                           receivedAtNanoseconds: DispatchTime.now().uptimeNanoseconds))
            }
        }
    }

    private func menuItem(_ title: String, in id: Int) throws -> NSMenuItem { try XCTUnwrap(windows.makeMenu(for: id).item(withTitle: title), title) }

    private func choose(_ title: String, in id: Int) throws {
        let item = try menuItem(title, in: id)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    private func json(_ name: String) throws -> [String: Any] {
        FXStorage.flush()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(name))) as? [String: Any])
    }

    // MARK: Files

    /// Before there could be more, there was one: its clips, look, window and inputs go on in the first.
    func testTheClipsFromBeforeAreTheFirst() throws {
        var tab = ClipTab(name: "Loops")
        tab.put([Clip(name: "a", file: nil)], at: nil)
        let before = ClipLibrary(url: directory.appendingPathComponent("clips.json"), defaults: defaults)
        before.replaceAll(with: [try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(tab))], selecting: tab.id)
        FXStorage.flush()
        XCTAssertEqual(defaults.string(forKey: "clipsSelectedTab"), tab.id.uuidString)
        defaults.set(3, forKey: "clipsTileStep")
        UserDefaults.standard.set(try JSONEncoder().encode([input(.clip(.place(.bank(0))), 36)]), forKey: "ClipMappings")
        UserDefaults.standard.set([100, 100, 500, 300], forKey: "clipsWindowState")
        MIDIMappingStore.forDeck(13).reloadForTesting()
        launch()
        windows.restore()

        XCTAssertEqual(libraries.all.map(\.id), [13])
        XCTAssertEqual(libraries.all.map(\.title), ["Clips"])
        XCTAssertEqual(library(13).tabs, [tab])
        XCTAssertEqual([model(13).perRow, model(13).tileStep], [ClipsModel.usualPerRow, 3])
        XCTAssertEqual(notes(13), [36])
        XCTAssertEqual(windows.open, [13])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("clips-windows.json").path), "Nothing changed yet")
        // The build before still finds its clips.
        XCTAssertEqual(clips.add(), 1001)
        XCTAssertEqual((try json("clips.json")["tabs"] as? [[String: Any]])?.map { $0["name"] as? String }, ["Loops"])
    }

    func testNamesOrderAndFilesAndNoNumberComesTwice() async throws {
        let a = clips.add(), b = clips.add()
        XCTAssertEqual([a, b], [1001, 1002])
        XCTAssertEqual(libraries.all.map(\.name), ["Clips", "Clips 2", "Clips 3"])
        clips.rename(a, to: " Logos ")
        XCTAssertEqual(libraries.library(a)?.title, "Clips · Logos")
        clips.rename(b, to: "LOGOS")
        XCTAssertEqual(libraries.library(b)?.name, "Clips 3", "Each needs a name of its own")
        try await addClips(["x"], to: a)
        model(a).setPerRow(8)
        model(a).setTileStep(4)
        clips.delete(b)
        let record = try json("clips-windows.json")
        XCTAssertEqual((record["clips"] as? [[String: Any]])?.map { $0["id"] as? Int }, [13, 1001])

        relaunch()
        XCTAssertEqual(libraries.all.map(\.name), ["Clips", "Logos"])
        XCTAssertEqual([names(first), names(a)], [[], ["x"]])
        XCTAssertEqual([model(first).perRow, model(a).perRow], [ClipsModel.usualPerRow, 8])
        XCTAssertEqual([model(first).tileStep, model(a).tileStep], [ClipsModel.usualTileStep, 4])
        XCTAssertEqual(clips.add(), 1003)

        // Also with all of them gone.
        for id in [first, a, 1003] { windows.delete(id) }
        FXStorage.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("clips") }, ["clips-windows.json"])
        XCTAssertEqual(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("clips") }, [ClipsProfiles.recentKey])
        launch()
        XCTAssertEqual(libraries.all.map(\.id), [])
        windows.showFront()
        XCTAssertEqual(libraries.all.map(\.name), ["Clips"])
        XCTAssertEqual(windows.open, [1004])
    }

    /// Such as a later build's. One with another number would take that window's inputs.
    func testOneThisBuildCannotReadStaysInTheFile() throws {
        try Data("""
        {"formatVersion": 2, "nextID": 1030, "clips": [
          {"id": 1020, "name": "Logos"}, {"id": 1021, "title": "Later"}, {"id": 201, "name": "Dashboard"}, {"id": 1020, "name": "Again"}]}
        """.utf8).write(to: directory.appendingPathComponent("clips-windows.json"))
        launch()
        XCTAssertEqual(libraries.all.map(\.name), ["Logos"])
        XCTAssertEqual(clips.add(), 1030)
        XCTAssertEqual((try json("clips-windows.json")["clips"] as? [[String: Any]])?.map { $0["id"] as? Int }, [1020, 1030, 1021, 201, 1020])
    }

    func testAFileThatCannotBeReadLeavesTheOnesInItAlone() throws {
        let old = clips.add()
        XCTAssertEqual(old, 1001)
        _ = library(old).addTab()
        FXStorage.flush()
        try Data("{".utf8).write(to: directory.appendingPathComponent("clips-windows.json"))
        launch()
        XCTAssertEqual(libraries.all.map(\.name), ["Clips"])
        // Without the list the next time.
        launch()
        XCTAssertEqual(clips.add(), 1002, "Not the tabs of the old one")
    }

    // MARK: Inputs

    /// The same pad plays one clip in one window and another in the next. With anything else an input still
    /// has one target.
    func testTheSameInputWorksInEveryWindowThatIsOpen() async throws {
        openDeck(1)
        openDeck(2)
        let other = clips.add()
        for (id, deck) in [(first, 1), (other, 2)] {
            windows.show(id)
            library(id).setDeck(deck, of: library(id).selectedID)
            map(0, 36, in: id)
        }
        XCTAssertEqual([notes(first), notes(other)], [[36], [36]])
        try await addClips(["a"], to: first)
        try await addClips(["b"], to: other)
        press(36)
        try await waitUntil("both") { [1, 2].map { self.players[$0]?.loadedVideoURL?.lastPathComponent } == ["a.mp4", "b.mp4"] }

        players[1]?.unloadVideo()
        players[2]?.unloadVideo()
        try await settle()
        try window(first).close()
        press(36)
        try await waitUntil("one") { self.players[2]?.isVideoLoaded == true }
        XCTAssertNil(players[1]?.loadedVideoURL, "Its inputs rest without its window")

        let deck = MIDIMappingStore.forDeck(1)
        XCTAssertFalse(deck.isInputFree(input(.action(.playPause), 36)))
        XCTAssertTrue(deck.setMapping(input(.action(.playPause), 36)))
        XCTAssertEqual([notes(first), notes(other)], [[], []], "A deck takes it from both")
        // Also from a mapping that came to be in two places.
        UserDefaults.standard.set(try JSONEncoder().encode([36, 37].map { input(.clip(.place(.bank(Int($0)))), $0) }), forKey: "ClipMappings_1001")
        MIDIMappingStore.forDeck(other).reloadForTesting()
        map(1, 37, in: first)
        MIDIMappingStore.addProfiles([])
        XCTAssertEqual([notes(1), notes(first), notes(other)], [[36], [37], [37]])
    }

    func testAPadStaysLitWhileOneOfThemLightsIt() async throws {
        openDeck(1)
        openDeck(2)
        let other = clips.add()
        var lit: UInt8 = 0
        var ids: [Int: UUID] = [:]
        for (id, deck) in [(first, 1), (other, 2)] {
            windows.show(id)
            library(id).setDeck(deck, of: library(id).selectedID)
            map(0, 36, in: id)
            ids[id] = try await addClips(["a"], to: id)[0]
            model(id).midi.feedbackSenderForTesting = {
                if $0.data1 == 36 { lit = $0.data2 }
                return true
            }
        }
        model(first).press(ids[first]!)
        model(other).press(ids[other]!)
        XCTAssertEqual(lit, 127)
        try await waitUntil("there") { self.players.values.allSatisfy(\.isVideoLoaded) }
        model(first).eject(1)
        try await settle()
        XCTAssertEqual(lit, 127, "The other one's clip is still open")
        model(other).eject(2)
        try await settle()
        XCTAssertEqual(lit, 0)
    }

    /// A build without that window does not know the inputs of added ones, so another mapping can get them.
    func testAMappingMadeWithoutThemKeepsItsInput() throws {
        let other = clips.add()
        let effects = MIDIMappingStore.effects
        MIDIMappingStore.addProfiles([MIDIMappingStore.dashboardDeck])
        let dashboard = MIDIMappingStore.forDeck(MIDIMappingStore.dashboardDeck)
        defer { MIDIMappingStore.removeProfile(MIDIMappingStore.dashboardDeck) }
        XCTAssertTrue(effects.setMapping(input(.effect(FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .on)), 36)))
        XCTAssertTrue(dashboard.setMapping(input(.dashboard(DashboardMappingTarget(id: UUID(), isButton: true)), 37)))
        UserDefaults.standard.set(try JSONEncoder().encode([36, 37, 38].map { input(.clip(.place(.bank(Int($0)))), $0) }), forKey: "ClipMappings_1001")
        MIDIMappingStore.forDeck(other).reloadForTesting()
        MIDIMappingStore.addProfiles([])
        XCTAssertEqual([effects.sortedMappings.map(\.noteOrCC), dashboard.sortedMappings.map(\.noteOrCC), notes(other)], [[36], [37], [38]])
    }

    /// A mini deck's own inputs are mapped in the window that shows its row, one after another.
    func testAMiniDeckIsMappedInTheWindowThatStartedLast() async throws {
        let player = openDeck(101)
        let mini = MiniDeckController(number: 101, player: player, midi: MIDIViewModel(deck: 101, liveInputsEnabled: false))
        mini.master = master
        minis[101] = mini
        try await settle()
        let other = clips.add()
        for id in [first, other] {
            model(id).addTab(.matrix)
            windows.show(id)
        }
        try await settle()
        for id in [first, other, first] {
            try view(id).mappingButton.performClick(nil)
            try await settle()
            try await settle()
            XCTAssertEqual([first, other].map { model($0).midi.isMappingMode }, [id == first, id == other])
            XCTAssertTrue(mini.midi.isMappingMode)
            XCTAssertNotNil(mini.midi.canLearn)
            XCTAssertEqual([first, other].map { model($0).mappedMinis.count }, [id == first ? 1 : 0, id == other ? 1 : 0])
        }
        model(first).midi.cancelMapping()
        try await settle()
        XCTAssertFalse(mini.midi.isMappingMode)
        XCTAssertNil(mini.midi.canLearn)
    }

    // MARK: Clips

    /// Both know the file: only the one that was pressed last is on the deck.
    func testADeckHasTheClipOfOneOfThem() async throws {
        let deck = openDeck(1)
        windows.show(first)
        let a = try await addClips(["a"], to: first)[0]
        try choose("Duplicate “Clips”", in: first)
        let copy = libraries.all[1].id
        let b = try XCTUnwrap(library(copy).selected.clips.first).id
        XCTAssertNotEqual(a, b)
        try await waitUntil("found") { self.model(copy).url(of: self.library(copy).selected.clips[0]) != nil }
        model(first).press(a)
        try await waitUntil("there") { deck.isVideoLoaded }
        XCTAssertEqual([model(first).decks(with: a), model(copy).decks(with: b)], [[1], []])
        model(copy).press(b)
        try await settle()
        XCTAssertEqual([model(first).decks(with: a), model(copy).decks(with: b)], [[], [1]])
        XCTAssertEqual(deck.playbackState, .playing)
    }

    func testAClipIsDraggedToAnotherWindow() async throws {
        let pasteboard = NSPasteboard(name: .init("ClipsProfilesTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        openDeck(1)
        let other = clips.add()
        windows.show(first)
        windows.show(other)
        let a = try await addClips(["a", "b"], to: first)[0]
        try await addClips(["c"], to: other)
        model(first).press(a)
        try await waitUntil("there") { self.players[1]?.isVideoLoaded == true }

        model(first).copy(a, to: pasteboard)
        XCTAssertTrue(model(other).paste(pasteboard, moving: true, to: library(other).selectedID, at: .bank(0)))
        XCTAssertEqual([names(first), names(other)], [["b"], ["a", "c"]])
        XCTAssertEqual(library(other).selected.clips[0].id, a)
        try await settle()
        XCTAssertEqual([model(first).open.count, model(other).decks(with: a).count], [0, 1], "It stays on its deck")

        // With ⌥ it is another one. A Matrix needs a place.
        model(other).copy(a, to: pasteboard)
        model(first).paste(pasteboard, to: library(first).selectedID)
        XCTAssertEqual([names(first), names(other)], [["b", "a"], ["a", "c"]])
        XCTAssertNotEqual(library(first).selected.clips[1].id, a)
        let matrix = library(first).addTab(.matrix, rows: [1])
        model(first).paste(pasteboard, moving: true, to: matrix)
        XCTAssertEqual(names(other), ["a", "c"])
    }

    /// The same video comes once, for all that have it, and is stopped once none does.
    func testDownloadsAreShared() async throws {
        let link = try XCTUnwrap(URL(string: "https://example.com/1"))
        let other = clips.add(), third = clips.add()
        for id in [first, other] {
            windows.show(id)
            library(id).add([Clip(webURL: link)], to: library(id).selectedID)
        }
        try await waitUntil("started") { !self.downloadStarts.isEmpty }
        library(first).remove(library(first).selected.clips[0].id)
        XCTAssertNotNil(downloads.states[link], "The other one still wants it")
        windows.show(third)
        library(third).add([Clip(webURL: link)], to: library(third).selectedID)
        finishes = true
        try await waitUntil("there") { self.names(other) == ["Neon"] && self.names(third) == ["Neon"] }
        XCTAssertEqual(downloadStarts, [link])
        try await waitUntil("found") { [other, third].allSatisfy { self.model($0).url(of: self.library($0).selected.clips[0]) != nil } }

        finishes = false
        let next = try XCTUnwrap(URL(string: "https://example.com/2"))
        library(other).add([Clip(webURL: next)], to: library(other).selectedID)
        XCTAssertNotNil(downloads.states[next])
        windows.delete(other)
        XCTAssertNil(downloads.states[next])
    }

    // MARK: Windows

    func testTheMenuOfTheName() async throws {
        let other = clips.add()
        clips.rename(other, to: "Logos")
        _ = clips.add()
        windows.show(first)
        windows.show(other)
        let menu = try view(first).makeNameMenu()
        XCTAssertEqual(menu.items.map(\.title), ["Clips", "Logos", "Clips 2", "", "New Clips", "Duplicate “Clips”", "Rename “Clips”…",
                                                 "Delete “Clips”…", "", "New Window"])
        XCTAssertEqual(menu.items.prefix(3).map(\.state), [.on, .off, .off])
        XCTAssertEqual(menu.items.prefix(3).map { $0.badge?.stringValue }, [nil, "Open", nil])
        XCTAssertEqual(try window(other).title, "Clips · Logos")
        clips.rename(other, to: "Titles")
        try await settle()
        XCTAssertEqual(try window(other).title, "Clips · Titles")
        XCTAssertEqual(try view(other).nameButton.name, "Titles")

        // The names that new ones get are all there without a wider list of tabs.
        for name in ["Titles", "Clips 3", "Clips 12"] {
            clips.rename(other, to: name)
            try await settle()
            let button = try view(other).nameButton
            XCTAssertEqual(button.name, name)
            XCTAssertEqual(button.frame.width, button.fittingWidth, accuracy: 1, name)
        }

        // A long one leaves the tab's name and the buttons their room.
        clips.rename(other, to: String(repeating: "Logos ", count: 20))
        try window(other).setContentSize(ClipsWindowView.minimumSize)
        try await settle()
        let view = try view(other)
        XCTAssertLessThanOrEqual(view.nameButton.frame.maxX, view.addTabButton.frame.minX)
        model(other).setSidebarVisible(false)
        try await settle()
        XCTAssertLessThanOrEqual(view.nameButton.frame.maxX, view.sidebarButton.frame.minX)
        XCTAssertGreaterThan(view.nameButton.frame.width, 60)
        XCTAssertGreaterThan(view.tabLabel.frame.width, 50)
        XCTAssertLessThanOrEqual(view.tabLabel.frame.maxX, view.perRowButton.frame.minX)
    }

    func testWindowsOpenBesideEachOtherAndTakeEachOthersPlace() throws {
        windows.show(first)
        let place = try window(first).frame
        try choose("New Clips", in: first)
        let other = libraries.all[1].id
        XCTAssertEqual(windows.open, [first, other])
        XCTAssertEqual(try window(first).frame, place)
        XCTAssertNotEqual(try window(other).frame.origin, place.origin)
        XCTAssertEqual(library(other).tabs.map(\.name), ["Bank 1"])
        try window(first).close()
        let corner = try window(other).frame
        try choose("Clips", in: other)
        XCTAssertEqual(windows.open, [first])
        XCTAssertEqual(try window(first).frame.minX, corner.minX)
        XCTAssertEqual([model(first).isWindowOpen, model(other).isWindowOpen], [true, false])
        try choose("New Window", in: first)
        XCTAssertEqual(windows.open, [first, other])
    }

    func testAClosedWindowIsNotLaidOutUntilItOpens() async throws {
        windows.show(first)
        let view = try view(first)
        try await addClips(["a"], to: first)
        try await waitUntil("shown") { view.grid.tiles.count == 2 }
        try window(first).close()
        try await addClips(["b"], to: first)
        clips.rename(first, to: "Logos")
        try await settle()
        XCTAssertEqual([view.nameButton.name, "\(view.grid.tiles.count)"], ["Clips", "2"])
        windows.show(first)
        XCTAssertEqual([view.nameButton.name, "\(view.grid.tiles.count)"], ["Logos", "3"], "At once")
    }

    /// Its inputs work as long as something holds it.
    func testAClosedWindowLetsGoOfAMiniDeckThatCloses() async throws {
        let player = openDeck(101)
        var mini: MiniDeckController? = MiniDeckController(number: 101, player: player, midi: MIDIViewModel(deck: 101, liveInputsEnabled: false))
        mini?.master = master
        minis[101] = mini
        model(first).addTab(.matrix)
        windows.show(first)
        try await settle()
        let view = try view(first)
        XCTAssertTrue(view.deckHeads.heads[101]?.mini === mini)
        try window(first).close()
        try await settle()
        weak var closed = mini
        minis[101] = nil
        mini = nil
        players[101] = nil
        MiniDeckRegistry.shared.unregister(101)
        decks.send(players)
        try await settle()
        XCTAssertNil(closed)
        player.cleanup()
    }

    /// With its clips and look, but not the inputs: a pad would play both.
    func testADuplicateHasItsOwnClips() async throws {
        windows.show(first)
        try await addClips(["a", "b"], to: first)
        let bank = library(first).selectedID
        library(first).addTab(.matrix, rows: [1])
        library(first).select(bank)
        map(0, 36, in: first)
        model(first).setPerRow(8)
        model(first).setTileStep(3)
        model(first).setSidebarWidth(200)
        try choose("Duplicate “Clips”", in: first)
        let copy = libraries.all[1]
        XCTAssertEqual(copy.name, "Clips 2")
        XCTAssertEqual(copy.tabs.map(\.name), ["Bank 1", "Matrix 1"])
        XCTAssertEqual(copy.selected.clips.map(\.name), ["a", "b"])
        XCTAssertTrue(Set(copy.clips.map(\.id)).isDisjoint(with: library(first).clips.map(\.id)))
        XCTAssertEqual([model(copy.id).perRow, model(copy.id).tileStep, Int(model(copy.id).sidebarWidth)], [8, 3, 200])
        XCTAssertEqual([notes(first), notes(copy.id)], [[36], []])
        copy.remove(copy.clips[0].id)
        XCTAssertEqual(names(first), ["a", "b"])
        relaunch()
        XCTAssertEqual([names(first), names(copy.id)], [["a", "b"], ["b"]])
    }

    func testDeletingOne() async throws {
        let other = clips.add()
        windows.show(first)
        windows.show(other)
        try await addClips(["a"], to: other)
        map(0, 36, in: other)
        model(other).setTileStep(4)
        let sheet = "Delete “Clips 2”…"
        try choose(sheet, in: other)
        let window = try window(other)
        let attached = try XCTUnwrap(window.attachedSheet)
        window.endSheet(attached, returnCode: .alertFirstButtonReturn)
        weak let gone = model(other)
        try await waitUntil("deleted") { self.libraries.all.map(\.id) == [self.first] }
        XCTAssertEqual(windows.open, [first])
        XCTAssertNil(MIDIMappingStore.shared[other])
        for key in ["ClipMappings_1001", ClipsWindowController.stateKey(other), ClipsWindowController.lastFrameKey(other)] {
            XCTAssertNil(UserDefaults.standard.object(forKey: key), key)
        }
        window.contentView = nil
        try await waitUntil("released") { gone == nil }
    }

    func testTheWindowsComeBackAtLaunch() async throws {
        let other = clips.add(), third = clips.add()
        for id in [first, third, other] { windows.show(id) }
        let visible = try window(first).screen!.visibleFrame
        let frame = NSRect(x: visible.minX + 40, y: visible.maxY - 400, width: 600, height: 300)
        try window(other).setFrame(frame, display: false)
        let matrix = library(other).addTab(.matrix, rows: [1])
        try window(third).close()
        map(0, 36, in: other)
        relaunch()
        XCTAssertEqual(windows.open, [first, other], "The one used last in front")
        XCTAssertEqual(try window(other).frame, frame)
        XCTAssertEqual(library(other).selectedID, matrix)
        XCTAssertEqual(notes(other), [36])
        XCTAssertEqual(clips.recent.front, other)
    }

    // MARK: Layouts

    func testALayoutReplacesThemAll() async throws {
        let other = clips.add()
        clips.rename(other, to: "Logos")
        try await addClips(["a"], to: first)
        try await addClips(["b"], to: other)
        model(other).setTileStep(4)
        map(0, 36, in: first)
        windows.show(other)
        windows.show(first)
        let saved = try JSONDecoder().decode([LayoutState.Clips].self, from: JSONEncoder().encode(clips.layoutState))
        let mappings = MIDIMappingStore.allMappings()
        XCTAssertEqual(mappings[other]?.count, 0, "The layout knew it")
        let layout = WindowLayout(clipsWindows: windows.layout)
        XCTAssertFalse(layout.isEmpty)
        XCTAssertEqual(layout.openClips.map(\.number), [other, first])

        // One changes, one goes, one is new.
        library(first).remove(library(first).selected.clips[0].id)
        clips.rename(first, to: "Changed")
        windows.delete(other)
        let third = clips.add()
        windows.show(third)
        let sameModel = model(first)
        windows.restore(saved)
        MIDIMappingStore.replaceAllMappings(with: mappings, hasPreset: { _ in true })
        windows.applyLayout(layout.openClips)
        XCTAssertEqual(libraries.all.map(\.name), ["Clips", "Logos"])
        XCTAssertEqual([names(first), names(other)], [["a"], ["b"]])
        XCTAssertEqual(clips.layoutState, saved)
        XCTAssertEqual([notes(first), notes(other)], [[36], []])
        XCTAssertTrue(model(first) === sameModel, "Its window goes on")
        XCTAssertEqual(windows.open, [other, first])
        XCTAssertGreaterThan(clips.add(), third, "No number is used again")
        relaunch()
        XCTAssertEqual(libraries.all.map(\.name), ["Clips", "Logos", "Clips 2"])
        XCTAssertEqual([names(first), names(other)], [["a"], ["b"]])
    }

    /// Written out: layouts from up to 2.1.0-b5 have one, in a window of its own.
    func testALayoutFromBeforeThereCouldBeMore() throws {
        let tab = UUID()
        let old = Data("""
        {"clips": {"tabs": [{"id": "\(tab.uuidString)", "kind": "bank", "name": "Loops", "clips": []}], "selected": "\(tab.uuidString)",
          "tileStep": 2, "isSidebarVisible": false, "sidebarWidth": 150}}
        """.utf8)
        let state = try XCTUnwrap(JSONDecoder().decode(LayoutState.self, from: old).clips)
        XCTAssertEqual(state.map(\.id), [13])
        let other = clips.add()
        clips.rename(first, to: "Changed")
        model(first).setPerRow(8)
        windows.show(other)
        windows.restore(state)
        XCTAssertEqual(model(first).perRow, 8, "The layout does not know it")
        XCTAssertEqual(libraries.all.map(\.name), ["Clips"])
        XCTAssertEqual(library(first).tabs.map(\.name), ["Loops"])
        XCTAssertFalse(model(first).isSidebarVisible)
        XCTAssertEqual(windows.open, [])

        let frame = NSRect(x: 100, y: 100, width: 500, height: 300)
        let layout = try JSONDecoder().decode(WindowLayout.self, from: JSONEncoder().encode(WindowLayout(clips: frame)))
        XCTAssertEqual(layout.openClips, [.init(number: 13, frame: frame)])
        XCTAssertEqual(WindowLayout().openClips, [])
    }

    /// One made since the layout keeps its inputs, but not those that the layout uses.
    func testALayoutLeavesTheInputsOfNewerOnesAlone() throws {
        map(0, 36, in: first)
        let saved = MIDIMappingStore.allMappings()
        let newer = clips.add()
        map(0, 36, in: newer)
        map(1, 37, in: newer)
        map(2, 38, in: newer)
        MIDIMappingStore.replaceAllMappings(with: saved.merging([1: [input(.action(.playPause), 37)]]) { $1 }, hasPreset: { _ in true })
        XCTAssertEqual([notes(first), notes(newer)], [[36], [36, 38]], "A pad can be in both")
    }
}
