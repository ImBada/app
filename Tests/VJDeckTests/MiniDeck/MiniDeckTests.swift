import CryptoKit
import UniformTypeIdentifiers
import Metal
import XCTest

@MainActor
final class MiniDeckTests: XCTestCase {
    func testNumbersStayApartFromDecksAndMappingStores() {
        XCTAssertEqual(MiniDeckNumbers.all, 101...108)
        for number in [0, 1, 4, MIDIMappingStore.masterDeck, MIDIMappingStore.browserDeck, MIDIMappingStore.effectsDeck] {
            XCTAssertFalse(MiniDeckNumbers.isMini(number))
        }
        XCTAssertEqual(MiniDeckNumbers.title(for: 101), "Mini 1")
        XCTAssertEqual(MiniDeckNumbers.title(for: 3), "Deck 3")
        XCTAssertEqual(MiniDeckNumbers.badge(for: 102), "M2")
        XCTAssertEqual(MiniDeckNumbers.badge(for: 2), "D2")
    }

    func testRegistryReservesPreferredOrLowestFreeNumber() {
        let registry = MiniDeckRegistry()
        XCTAssertEqual(registry.reserveNumber(), 101)
        XCTAssertEqual(registry.reserveNumber(preferred: 105), 105)
        // Taken, or not a mini deck number: the lowest free one instead.
        XCTAssertEqual(registry.reserveNumber(preferred: 105), 102)
        XCTAssertEqual(registry.reserveNumber(preferred: 3), 103)
        registry.releaseNumber(101)
        XCTAssertEqual(registry.reserveNumber(), 101)
        XCTAssertEqual([registry.reserveNumber(), registry.reserveNumber(), registry.reserveNumber(),
                        registry.reserveNumber()], [104, 106, 107, 108])
        XCTAssertFalse(registry.canOpenMore)
        XCTAssertNil(registry.reserveNumber())
    }

    func testEachMiniDeckHasItsOwnMappingStore() {
        for number in MiniDeckNumbers.all {
            XCTAssertEqual(MIDIMappingStore.forDeck(number).deck, number)
        }
        XCTAssertEqual(MIDIAction.Category.miniDeck.actions,
                       [.playPause, .restart, .playbackRate, .muteToggle, .volume, .layerOpacity, .layerVisible])
        XCTAssertTrue(MIDIAction.layerOpacity.isContinuous)
        XCTAssertFalse(MIDIAction.layerVisible.isContinuous)
        XCTAssertFalse(MIDIAction.Category.transport.actions.contains(.restart))
        XCTAssertFalse(MIDIAction.restart.isContinuous)
    }

    /// A deck's saved markers and range for a file show on a mini deck that loads it, so the
    /// mini deck's own edits add to them instead of wiping them.
    func testLoadingAFileRestoresItsSavedMarkersAndPlaybackRange() throws {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("mini-deck-markers-\(UUID().uuidString).mp4")
        defer {
            let key = SHA256.hash(data: Data("\(source.lastPathComponent)|0".utf8))
                .map { String(format: "%02x", $0) }.joined()
            let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
            for suffix in [".json", ".metadata.json"] {
                try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent(key + suffix))
            }
        }
        let range = try XCTUnwrap(PlaybackRange(start: 0.1, end: 0.6))
        WaveformCache.saveMarkers([0.2, 0.5], for: source)
        WaveformCache.savePlaybackRange(range, for: source)

        let registry = MiniDeckRegistry()
        let number = registry.reserveNumber()!
        let controller = MiniDeckController(number: number, registry: registry,
                                            player: PlayerViewModel(miniDeckNumber: number),
                                            midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        controller.start()
        defer { controller.stop() }
        let player = controller.player
        player.markerSourceURL = source
        player.loadedVideoURL = source

        let deadline = Date().addingTimeInterval(5)
        while player.markers.isEmpty, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(player.markers, [0.2, 0.5])
        XCTAssertEqual(player.playbackRange, range)
    }

    func testMiniDeckOpensVideoOnlyWhileDecksKeepImagesAndPDFs() {
        XCTAssertFalse(MediaFileSupport.videoContentTypes.contains(.pdf))
        XCTAssertFalse(MediaFileSupport.videoContentTypes.contains(.image))
        XCTAssertTrue(MediaFileSupport.pickerContentTypes.contains(.pdf))
        XCTAssertTrue(MediaFileSupport.pickerContentTypes.contains(.image))
        XCTAssertTrue(MediaFileSupport.pickerContentTypes.contains(.movie))
    }

    func testMiniDecksHaveTheirOwnRateRangeWideByDefault() {
        XCTAssertEqual(DeckPlaybackRate.miniDeckDefaultRangePercent, 100)
        XCTAssertEqual(DeckPlaybackRate.normalizedRangePercent(7, default: DeckPlaybackRate.miniDeckDefaultRangePercent), 100)
        let settings = AppSettings.shared
        let previous = (settings.playbackRateRangePercent, settings.miniDeckPlaybackRateRangePercent)
        defer {
            settings.playbackRateRangePercent = previous.0
            settings.miniDeckPlaybackRateRangePercent = previous.1
        }
        settings.playbackRateRangePercent = 10
        settings.miniDeckPlaybackRateRangePercent = 100
        let deck = PlayerViewModel()
        let mini = PlayerViewModel(miniDeckNumber: 104)
        defer { deck.cleanup(); mini.cleanup() }
        XCTAssertEqual(deck.rateRange.percent, 10)
        XCTAssertEqual(mini.rateRange.percent, 100)

        mini.setBasePlaybackRate(1.8)
        deck.setBasePlaybackRate(1.8)
        XCTAssertEqual(mini.basePlaybackRate, 1.8, accuracy: 0.0001)
        XCTAssertEqual(deck.basePlaybackRate, 1.1, accuracy: 0.0001)
        // Narrowing the mini decks' range pulls their rate in; the Deck's range leaves them alone.
        settings.playbackRateRangePercent = 6
        XCTAssertEqual(mini.basePlaybackRate, 1.8, accuracy: 0.0001)
        settings.miniDeckPlaybackRateRangePercent = 25
        XCTAssertEqual(mini.basePlaybackRate, 1.25, accuracy: 0.0001)
    }

    func testMiniDeckPlayerPublishesSyphonUnderItsBadge() throws {
        let player = PlayerViewModel(miniDeckNumber: 103)
        defer { player.cleanup() }
        XCTAssertEqual(player.syphonInstanceNumber, 103)
        let service = try XCTUnwrap(player.syphonService)
        XCTAssertTrue(service.isActive)
        XCTAssertEqual(service.instanceNumber, 103)
        XCTAssertEqual(player.syphonFullName, "\(AppSettings.shared.syphonBaseName) M3")
    }

    func testDeckServerNameMatchesItsFullName() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let service = SyphonOutputService(device: device)
        defer { service.stop(); service.releaseNumber() }
        let name = service.startWithAutoName(baseName: "Show 2026 1")
        XCTAssertEqual(name, SyphonOutputService.serverName(baseName: "Show 2026 1", number: service.instanceNumber))
        XCTAssertTrue(name.hasPrefix("Show 2026 "))
    }

    func testReleasedDeckNumberIsNotTakenBackOnDeinit() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var old: SyphonOutputService? = SyphonOutputService(device: device)
        _ = old?.startWithAutoName()
        let number = try XCTUnwrap(old?.instanceNumber)
        old?.stop()
        old?.releaseNumber()
        let reuser = SyphonOutputService(device: device)
        defer { reuser.stop(); reuser.releaseNumber() }
        _ = reuser.startWithAutoName()
        XCTAssertEqual(reuser.instanceNumber, number)
        old = nil  // deinit must leave the reuser's number alone
        let third = SyphonOutputService(device: device)
        defer { third.stop(); third.releaseNumber() }
        _ = third.startWithAutoName()
        XCTAssertNotEqual(third.instanceNumber, number)
    }

    func testCleanupRetiresTheSyphonServerRightAway() throws {
        let player = PlayerViewModel(miniDeckNumber: 104)
        let service = try XCTUnwrap(player.syphonService)
        player.cleanup()
        // Before the deferred media teardown runs, so a reopened M4 never meets the old server.
        XCTAssertFalse(service.isActive)
    }

    func testSyphonServerNames() {
        XCTAssertEqual(SyphonOutputService.serverName(baseName: "VJDeck", number: 2), "VJDeck 2")
        XCTAssertEqual(SyphonOutputService.serverName(baseName: "VJDeck", number: 101), "VJDeck M1")
        XCTAssertEqual(SyphonOutputService.serverName(baseName: "Show 3", number: 108), "Show M8")
        // A base ending in a number loses only that one trailing number, as on restart.
        XCTAssertEqual(SyphonOutputService.serverName(baseName: "Show 2026 1", number: 1), "Show 2026 1")
    }

    func testControllerRegistersAndActsOnMappedInput() {
        let registry = MiniDeckRegistry()
        let number = registry.reserveNumber(preferred: 108)!
        let controller = MiniDeckController(number: number, registry: registry,
                                            player: PlayerViewModel(miniDeckNumber: number),
                                            midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        controller.start()
        XCTAssertTrue(registry.decks[number] === controller.player)

        controller.setValue(0.25, for: .volume)
        XCTAssertEqual(controller.player.volume, 0.25, accuracy: 0.0001)
        let range = AppSettings.shared.miniDeckPlaybackRateRange
        controller.setValue(1, for: .playbackRate)
        XCTAssertEqual(controller.player.basePlaybackRate, range.maximum, accuracy: 0.0001)
        controller.perform(.playbackRateReset)
        XCTAssertEqual(controller.player.basePlaybackRate, DeckPlaybackRate.defaultRate, accuracy: 0.0001)

        controller.stop()
        XCTAssertNil(registry.decks[number])
        XCTAssertTrue(registry.canOpenMore)
        XCTAssertEqual(registry.reserveNumber(preferred: number), number)
        // A stopped controller does not start again with a number it gave back.
        controller.start()
        XCTAssertNil(registry.decks[number])
    }

    func testMiniDeckIsALayerButNotAnABChoice() throws {
        let restoreState = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        defer { restoreState() }
        let previousMiniDecks = MiniDeckRegistry.shared.decks
        for number in previousMiniDecks.keys { MiniDeckRegistry.shared.unregister(number) }
        defer {
            for number in MiniDeckRegistry.shared.decks.keys { MiniDeckRegistry.shared.unregister(number) }
            for (number, player) in previousMiniDecks { MiniDeckRegistry.shared.register(number, player: player) }
        }

        PlaylistViewModel.shared.activeDecks = [:]
        let deck1 = PlayerViewModel()
        defer { deck1.cleanup() }
        let mini = PlayerViewModel(miniDeckNumber: 101)
        defer { mini.cleanup() }
        let master = MasterOutputViewModel()
        master.setLayersModeEnabled(true)
        master.activate()
        PlaylistViewModel.shared.activeDecks = [1: deck1]
        MiniDeckRegistry.shared.register(101, player: mini)

        XCTAssertEqual(master.availableDeckNumbers, [1])
        let layer = try XCTUnwrap(master.regularLayer(forDeck: 101))
        XCTAssertEqual(layer.name, "Mini 1")
        XCTAssertTrue(master.renderSnapshot().layerPlayers[101] === mini)

        master.setLayerOpacity(id: layer.id, opacity: 0.5)
        master.setLayerBlendMode(id: layer.id, blendMode: .screen)
        XCTAssertEqual(master.regularLayer(forDeck: 101)?.opacity, 0.5)
        XCTAssertEqual(master.regularLayer(forDeck: 101)?.blendMode, .screen)

        // Closed, its layer leaves the tree and comes back as it was when it reopens.
        MiniDeckRegistry.shared.unregister(101)
        XCTAssertNil(master.regularLayer(forDeck: 101))
        XCTAssertNil(master.renderSnapshot().layerPlayers[101])
        MiniDeckRegistry.shared.register(101, player: mini)
        let reopened = try XCTUnwrap(master.regularLayer(forDeck: 101))
        XCTAssertEqual(reopened.id, layer.id)
        XCTAssertEqual(reopened.opacity, 0.5)
        XCTAssertEqual(reopened.blendMode, .screen)
    }

    func testMappedInputSetsTheLayersOpacityAndShowsOrHidesIt() throws {
        let restoreState = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        defer { restoreState() }
        let previousMiniDecks = MiniDeckRegistry.shared.decks
        for number in previousMiniDecks.keys { MiniDeckRegistry.shared.unregister(number) }
        defer {
            for number in MiniDeckRegistry.shared.decks.keys { MiniDeckRegistry.shared.unregister(number) }
            for (number, player) in previousMiniDecks { MiniDeckRegistry.shared.register(number, player: player) }
        }
        PlaylistViewModel.shared.activeDecks = [:]
        let master = MasterOutputViewModel()
        master.setLayersModeEnabled(true)
        master.activate()
        let hadNumber = MiniDeckRegistry.shared.reservedNumbers.contains(102)
        try XCTSkipIf(hadNumber, "a restored Mini 2 window holds 102")
        XCTAssertEqual(MiniDeckRegistry.shared.reserveNumber(preferred: 102), 102)
        let controller = MiniDeckController(number: 102, registry: .shared,
                                            player: PlayerViewModel(miniDeckNumber: 102),
                                            midi: MIDIViewModel(deck: 102, liveInputsEnabled: false))
        controller.master = master
        controller.start()
        defer { controller.stop() }

        let layer = try XCTUnwrap(master.regularLayer(forDeck: 102))
        XCTAssertTrue(layer.enabled)
        controller.setValue(0.3, for: .layerOpacity)
        XCTAssertEqual(try XCTUnwrap(master.regularLayer(forDeck: 102)).opacity, 0.3, accuracy: 0.0001)
        controller.perform(.layerVisible)
        XCTAssertEqual(master.regularLayer(forDeck: 102)?.enabled, false)
        controller.perform(.layerVisible)
        XCTAssertEqual(master.regularLayer(forDeck: 102)?.enabled, true)

        // The window's controls go through the same calls.
        XCTAssertEqual(controller.layer?.id, layer.id)
        controller.setLayerOpacity(1.4)
        XCTAssertEqual(controller.layer?.opacity, 1)
        controller.setLayerBlendMode(.screen)
        XCTAssertEqual(master.regularLayer(forDeck: 102)?.blendMode, .screen)
    }

    func testWindowLayoutFitsAtTheMinimumAndDefaultSizes() {
        let restoreState = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        defer { restoreState() }
        let registry = MiniDeckRegistry()
        let number = registry.reserveNumber()!
        let deck = MiniDeckController(number: number, registry: registry,
                                      player: PlayerViewModel(miniDeckNumber: number),
                                      midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        defer { deck.player.cleanup() }
        let root = MiniDeckWindowRootView(deck: deck, master: MasterOutputViewModel())
        for size in [MiniDeckWindowRootView.minimumSize, MiniDeckWindowRootView.defaultSize, NSSize(width: 600, height: 300)] {
            root.frame = NSRect(origin: .zero, size: size)
            root.layoutSubtreeIfNeeded()
            let inner = root.bounds.insetBy(dx: MiniDeckWindowRootView.padding - 1, dy: MiniDeckWindowRootView.padding - 1)
            for view in root.subviews where !view.isHidden {
                XCTAssertTrue(inner.contains(view.frame), "\(type(of: view)) \(view.frame) outside \(inner) at \(size)")
            }
            XCTAssertGreaterThanOrEqual(root.rateBar.frame.width, 40)
            XCTAssertLessThan(root.rateBar.frame.maxX, root.mappingButton.frame.minX)
            XCTAssertLessThan(root.restartButton.frame.maxX, root.subviews.first { $0 === root.loopButton }!.frame.minX)
            // Smaller mappable buttons than a deck's.
            XCTAssertEqual(root.playButton.shapeRect.size, MiniDeckWindowRootView.buttonSize)
            XCTAssertEqual(root.restartButton.shapeRect.size, MiniDeckWindowRootView.buttonSize)
            // Master Output's blend mode pill sits in the title row, before eject.
            let title = root.titleRow
            title.layoutSubtreeIfNeeded()
            XCTAssertEqual(title.blendPill.frame.height, MiniDeckBlendPill.height)
            XCTAssertGreaterThan(title.blendPill.frame.width, 40)
            XCTAssertTrue(title.bounds.contains(title.blendPill.frame), "pill \(title.blendPill.frame) at \(size)")
            XCTAssertLessThan(title.blendPill.frame.maxX, title.ejectButton.frame.minX)
            // The show/hide button sits under the opacity bar, as on Master Output.
            let column = root.opacityView
            column.layoutSubtreeIfNeeded()
            let eye = column.layerButton.frame.insetBy(dx: RoundedControlButton.outset, dy: RoundedControlButton.outset)
            XCTAssertTrue(column.bounds.contains(eye), "eye \(eye) at \(size)")
            XCTAssertEqual(eye.maxY, column.bounds.maxY, accuracy: 1.01)
            XCTAssertEqual(column.layerButton.shapeRect.size, MiniDeckWindowRootView.buttonSize)
            // As on a deck, the volume fader, mute and output show over the video under the pointer,
            // with smaller buttons, and fit in it.
            let overlay = root.videoOverlay
            XCTAssertTrue(overlay.isCompact)
            overlay.setHovering(true)
            overlay.layoutSubtreeIfNeeded()
            XCTAssertEqual(overlay.muteButton.shapeRect.size, MiniDeckWindowRootView.buttonSize)
            for view in [overlay.volumeFader, overlay.muteButton, overlay.outputButton] as [NSView] {
                XCTAssertFalse(view.isHidden)
                XCTAssertTrue(overlay.bounds.insetBy(dx: -1, dy: -1).contains(view.frame),
                              "\(type(of: view)) \(view.frame) outside \(overlay.bounds) at \(size)")
            }
            overlay.setHovering(false)
        }
    }
}
