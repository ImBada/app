import XCTest

final class MasterOutputViewModelLifecycleTests: XCTestCase {
    /// Every key the Master Output view model writes: registering or removing decks saves the
    /// layer list, so each test puts all of them (and the registered decks) back afterwards.
    static let persistedKeys = [
        "masterOutputDeckA", "masterOutputDeckB", "masterOutputCrossfade",
        "masterOutputBlendMode", "masterOutputLayerStack", "masterOutputFadeBeats",
    ]

    /// Snapshots the persisted keys and registered decks, starts from no saved layer list, and
    /// returns a closure that restores both (removing keys that were absent).
    @MainActor
    static func isolateMasterOutputState() -> () -> Void {
        let defaults = UserDefaults.standard
        let saved = persistedKeys.map { ($0, defaults.object(forKey: $0)) }
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defaults.removeObject(forKey: "masterOutputLayerStack")
        defaults.removeObject(forKey: "masterOutputFadeBeats")
        return {
            PlaylistViewModel.shared.activeDecks = previousDecks
            for (key, value) in saved {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
    }

    @MainActor
    func testMasterFXSnapshotIsIndependentOfLaterEdits() {
        let restoreState = Self.isolateMasterOutputState()
        defer { restoreState() }
        let master = MasterOutputViewModel()
        XCTAssertTrue(master.renderSnapshot().fxChain.steps.isEmpty)
        var chain = FXChain([FXInstance(.invert)])
        master.setFXChain(chain)
        let previous = master.renderSnapshot()
        chain.effects[0].enabled = false
        master.setFXChain(chain)
        XCTAssertEqual(previous.fxChain.steps.count, 1)
        XCTAssertEqual(master.renderSnapshot().fxChain.version, chain.version)
        XCTAssertTrue(master.renderSnapshot().fxChain.steps.isEmpty)
    }

    @MainActor
    func testMasterHasActiveFXWhileAnEffectIsOn() {
        let restoreState = Self.isolateMasterOutputState()
        defer { restoreState() }
        let master = MasterOutputViewModel()
        XCTAssertFalse(master.hasActiveFX)
        var chain = FXChain([FXInstance(.invert)])
        master.setFXChain(chain)
        XCTAssertTrue(master.hasActiveFX)
        chain.effects[0].enabled = false
        master.setFXChain(chain)
        XCTAssertFalse(master.hasActiveFX)
    }

    @MainActor
    func testDeckRegistrationRemovalAndRenderStateSession() {
        let restoreState = Self.isolateMasterOutputState()
        defer { restoreState() }

        PlaylistViewModel.shared.activeDecks = [:]
        let deck1 = PlayerViewModel()
        let deck2 = PlayerViewModel()
        let output = MasterOutputViewModel()
        output.setDeckA(1)
        output.setDeckB(2)
        output.crossfade = 0
        output.activate()
        XCTAssertNil(output.renderSnapshot().playerA)

        PlaylistViewModel.shared.activeDecks = [1: deck1, 2: deck2]
        let active = output.renderSnapshot()
        XCTAssertTrue(active.playerA === deck1)
        XCTAssertTrue(active.playerB === deck2)
        XCTAssertEqual(active.crossfade, 0)
        output.crossfade = 1
        output.masterOpacity = 0.4
        let changed = output.renderSnapshot()
        XCTAssertEqual(changed.crossfade, 1)
        XCTAssertEqual(changed.masterOpacity, 0.4)

        PlaylistViewModel.shared.activeDecks = [2: deck2]
        XCTAssertNil(output.deckA)
        XCTAssertNil(output.renderSnapshot().playerA)
        XCTAssertTrue(output.renderSnapshot().playerB === deck2)
        output.deactivate()
        XCTAssertNil(output.renderSnapshot().playerB)
    }

    /// A pre-release build saved its removed `Browser` source as -1; it must fall back to the
    /// default decks instead of waiting forever for a deck that cannot exist.
    @MainActor
    func testSavedRemovedBrowserSourceFallsBackToDefaultDecks() {
        let restoreState = Self.isolateMasterOutputState()
        defer { restoreState() }
        let defaults = UserDefaults.standard

        defaults.set(-1, forKey: "masterOutputDeckA")
        defaults.set(-1, forKey: "masterOutputDeckB")
        PlaylistViewModel.shared.activeDecks = [:]
        let deck1 = PlayerViewModel()
        let deck2 = PlayerViewModel()
        defer {
            deck1.cleanup()
            deck2.cleanup()
        }
        let output = MasterOutputViewModel()
        PlaylistViewModel.shared.activeDecks = [1: deck1, 2: deck2]
        XCTAssertEqual(output.deckA, 1)
        XCTAssertEqual(output.deckB, 2)
        output.deactivate()
    }

    // L-R2: registering and removing decks saves the layer list; the test must leave every key
    // Master Output writes (and the registered decks) as it found them.
    @MainActor
    func testDeckRegistrationLeavesPersistedMasterStateUntouched() throws {
        let defaults = UserDefaults.standard
        let sentinelStack = try JSONEncoder().encode(MasterLayerStack(isEnabled: true))
        let sentinels: [String: Any] = [
            "masterOutputDeckA": 3, "masterOutputDeckB": 4, "masterOutputCrossfade": Float(0.25),
            "masterOutputBlendMode": MasterBlendMode.wipe.rawValue, "masterOutputLayerStack": sentinelStack,
        ]
        let outer = Self.isolateMasterOutputState()
        defer { outer() }
        for (key, value) in sentinels { defaults.set(value, forKey: key) }
        let sentinelDecks = PlaylistViewModel.shared.activeDecks

        do {
            let restoreState = Self.isolateMasterOutputState()
            PlaylistViewModel.shared.activeDecks = [:]
            let deck1 = PlayerViewModel()
            let deck2 = PlayerViewModel()
            let deck3 = PlayerViewModel()
            defer { [deck1, deck2, deck3].forEach { $0.cleanup() } }
            let output = MasterOutputViewModel()
            output.setLayersModeEnabled(true)
            PlaylistViewModel.shared.activeDecks = [1: deck1, 2: deck2, 3: deck3]
            output.setDeckA(nil)
            output.blendMode = .cut
            PlaylistViewModel.shared.activeDecks = [2: deck2]
            output.savePersistentState()
            XCTAssertNotEqual(defaults.data(forKey: "masterOutputLayerStack"), sentinelStack)
            output.deactivate()
            restoreState()
        }

        XCTAssertEqual(defaults.data(forKey: "masterOutputLayerStack"), sentinelStack)
        XCTAssertEqual(defaults.object(forKey: "masterOutputDeckA") as? Int, 3)
        XCTAssertEqual(defaults.object(forKey: "masterOutputDeckB") as? Int, 4)
        XCTAssertEqual(defaults.object(forKey: "masterOutputCrossfade") as? Float, 0.25)
        XCTAssertEqual(defaults.object(forKey: "masterOutputBlendMode") as? Int32, MasterBlendMode.wipe.rawValue)
        XCTAssertEqual(Set(PlaylistViewModel.shared.activeDecks.keys), Set(sentinelDecks.keys))
    }
}
