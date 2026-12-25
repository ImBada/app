import AppKit
import XCTest

/// Files and web video links dropped on decks and mini decks.
@MainActor
final class DeckMediaDropTests: XCTestCase {
    func testTheFirstFileOrVideoLinkIsTaken() throws {
        let file = TestPaths.fixture("core-red-silent.mp4")
        let link = try XCTUnwrap(URL(string: "https://youtu.be/dQw4w9WgXcQ"))
        XCTAssertNil(drag([]).deckMediaURL)
        XCTAssertEqual(drag([file]).deckMediaURL?.standardizedFileURL, file.standardizedFileURL)
        XCTAssertEqual(drag([link, file]).deckMediaURL, link)
        XCTAssertEqual(drag([file, link]).deckMediaURL?.isFileURL, true)
        for other in ["http://example.com/video", "mailto:a@example.com", "vjdeck://load?deck=1"] {
            XCTAssertNil(drag([try XCTUnwrap(URL(string: other))]).deckMediaURL, other)
        }
    }

    func testAMiniDeckTakesVideosAndLinksAndShowsTheDownload() async throws {
        let link = try XCTUnwrap(URL(string: "https://example.com/video"))
        let root = try makeMiniDeck()
        let still = URL(fileURLWithPath: "/test/still.png")
        XCTAssertEqual(root.draggingEntered(StubDraggingInfo(drag([still]))), [])
        XCTAssertEqual(root.draggingEntered(StubDraggingInfo(drag([TestPaths.fixture("core-red-silent.mp4")]))), .copy)
        let info = StubDraggingInfo(drag([link]))
        XCTAssertEqual(root.draggingEntered(info), .copy)

        let title = root.titleRow.titleLabel
        XCTAssertEqual(title.stringValue, "No media loaded")
        let eject = root.titleRow.ejectButton
        XCTAssertFalse(eject.isEnabled)
        XCTAssertTrue(root.performDragOperation(info))
        root.titleRow.reconcile()
        XCTAssertEqual(title.stringValue, "Loading…")
        XCTAssertTrue(eject.isEnabled)

        // Eject stops the download.
        let player = root.deck.player
        eject.onPress()
        XCTAssertEqual(player.webVideoDownloadState, .idle)
        root.titleRow.reconcile()
        XCTAssertEqual(title.stringValue, "No media loaded")
        XCTAssertFalse(eject.isEnabled)

        // A failure says why in its tooltip and goes with Eject, or with the next load.
        XCTAssertTrue(root.performDragOperation(info))
        try await wait { title.stringValue == "Load failed" }
        XCTAssertFalse(title.toolTip?.isEmpty ?? true)
        eject.onPress()
        try await wait { title.stringValue == "No media loaded" }
        XCTAssertNil(title.toolTip)
        XCTAssertTrue(root.performDragOperation(info))
        try await wait { title.stringValue == "Load failed" }
        XCTAssertTrue(player.openDropped(TestPaths.fixture("core-red-silent.mp4")))
        try await wait { player.isVideoLoaded && title.stringValue == player.videoTitle }
    }

    // MARK: Helpers

    private func drag(_ urls: [URL]) -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { pasteboard.releaseGlobally() }
        pasteboard.writeObjects(urls as [NSURL])
        return pasteboard
    }

    /// Its downloads fail at once, without the network.
    private func makeMiniDeck() throws -> MiniDeckWindowRootView {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let tool = URL(fileURLWithPath: "/usr/bin/false")
        let service = WebVideoDownloadService(cache: WebVideoCache(rootDirectory: folder),
                                              tools: WebVideoToolPaths(ytDLP: tool, deno: tool, ffmpeg: tool))
        let registry = MiniDeckRegistry()
        let number = try XCTUnwrap(registry.reserveNumber())
        let player = PlayerViewModel(webVideoDownloadService: service, miniDeckNumber: number)
        addTeardownBlock { @MainActor in
            player.cleanup()
            try? FileManager.default.removeItem(at: folder)
        }
        let deck = MiniDeckController(number: number, registry: registry, player: player,
                                      midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        return MiniDeckWindowRootView(deck: deck, master: MasterOutputViewModel())
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    private final class StubDraggingInfo: NSObject, NSDraggingInfo {
        private static var drags = 0
        let draggingPasteboard: NSPasteboard
        let draggingSequenceNumber: Int

        init(_ pasteboard: NSPasteboard) {
            Self.drags += 1
            draggingPasteboard = pasteboard
            draggingSequenceNumber = Self.drags
        }

        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 0
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(
            options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
            classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
        func resetSpringLoading() {}
    }
}
