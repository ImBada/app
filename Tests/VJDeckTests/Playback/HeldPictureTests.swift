import AppKit
import Combine
import CoreVideo
import PDFKit
import XCTest

/// Opening a file over another leaves the old picture, as it was shown, until the new file's first.
@MainActor
final class HeldPictureTests: XCTestCase {
    /// Reads what the deck, Master and Syphon draw, as fast as it can, from its own thread.
    private final class Watcher: @unchecked Sendable {
        struct Seen: Equatable {
            var loadID: Int?
            var picture: ObjectIdentifier?
            var isStill: Bool
            var zoom: Float
            var mode: MediaContentMode
        }

        private let lock = NSLock()
        private var isRunning = true
        private var changes: [Seen] = []
        private var kept: [CVPixelBuffer] = []
        private let done = DispatchSemaphore(value: 0)

        init(_ model: PlayerViewModel) {
            let thread = Thread { [self] in
                var isLast = false
                while !isLast {
                    // Once more after the stop: what is shown by then.
                    isLast = lock.withLock { !isRunning }
                    let now = CACurrentMediaTime()
                    let frame = model.frameOutput.copyDeckFrame(at: now, presentationTime: now)
                    let seen = Seen(loadID: frame.sourceID?.loadID,
                                    picture: frame.pixelBuffer.map { ObjectIdentifier($0) },
                                    isStill: frame.renderState.isStillImage,
                                    zoom: frame.renderState.transform.zoomScale,
                                    mode: frame.renderState.contentMode)
                    lock.withLock {
                        guard changes.last != seen else { return }
                        changes.append(seen)
                        // Kept, so that no later picture gets the same identity.
                        if let buffer = frame.pixelBuffer { kept.append(buffer) }
                    }
                    usleep(100)
                }
                done.signal()
            }
            thread.start()
        }

        var hasSeen: Bool { lock.withLock { !changes.isEmpty } }

        func stop() -> [Seen] {
            lock.withLock { isRunning = false }
            done.wait()
            return changes
        }
    }

    private let red = TestPaths.fixture("core-red-silent.mp4")
    private let blue = TestPaths.fixture("core-blue-silent.mp4")
    private var files: [URL] = []
    private var model: PlayerViewModel!

    override func setUp() async throws {
        try await super.setUp()
        model = PlayerViewModel()
    }

    override func tearDown() async throws {
        model.cleanup()
        model = nil
        files.forEach { try? FileManager.default.removeItem(at: $0) }
        files = []
        try await super.tearDown()
    }

    private func file(_ ext: String, _ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString).\(ext)")
        try data.write(to: url)
        files.append(url)
        return url
    }

    private func image() throws -> (NSImage, Data) {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 36, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let image = NSImage(size: NSSize(width: 64, height: 36))
        image.addRepresentation(bitmap)
        return (image, try XCTUnwrap(bitmap.representation(using: .png, properties: [:])))
    }

    private func still() throws -> URL { try file("png", image().1) }

    private func pdf() throws -> URL {
        let document = PDFDocument()
        document.insert(try XCTUnwrap(PDFPage(image: image().0)), at: 0)
        return try file("pdf", try XCTUnwrap(document.dataRepresentation()))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 5
        while CACurrentMediaTime() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("\(what) did not happen within five seconds")
        throw CancellationError()
    }

    private func open(_ url: URL) async throws {
        XCTAssertTrue(model.loadVideo(url: url))
        try await waitUntil("opening \(url.lastPathComponent)") {
            model.loadedVideoURL == url && model.audioProcessing != .processing
        }
    }

    /// Opens the file and runs `check` as soon as the deck has let go of the one before, in the
    /// same turn: a video is probed first, with the deck playing on, and may open at once then.
    private func open(_ url: URL, meanwhile check: @escaping () -> Void) async throws {
        let before = model.currentLoadID()
        var isChecked = false
        let subscription = model.$audioProcessing.dropFirst().sink { [model] _ in
            guard !isChecked, model?.currentLoadID() != before else { return }
            isChecked = true
            check()
        }
        defer { subscription.cancel() }
        XCTAssertTrue(model.loadVideo(url: url))
        try await waitUntil("the load") {
            // Without a duration it asks.
            model.mediaLoadPreflight.confirm()
            return isChecked
        }
    }

    private var picture: CVPixelBuffer? { model.frameOutput.copyMediaFrameSnapshot().pixelBuffer }

    /// Every kind over every other: one picture to the next, each with its own state.
    func testAFileChangeGoesFromOnePictureToTheNext() async throws {
        let urls = [red, blue, try still(), try pdf(), try still(), red]
        try await open(urls[0])
        for (index, url) in urls.enumerated().dropFirst() {
            // The picture before is shown its own way.
            if model.isStillImage { model.setStillImageZoomPercent(150) }
            let old = model.frameOutput.copyMediaFrameSnapshot()
            let watcher = Watcher(model)
            try await waitUntil("the picture before") { watcher.hasSeen }
            try await open(url)
            let new = model.frameOutput.copyMediaFrameSnapshot()
            let seen = watcher.stop()

            let name = "\(index): \(url.pathExtension)"
            XCTAssertFalse(seen.contains { $0.picture == nil }, "\(name) went black")
            XCTAssertEqual(seen.count, 2, "\(name): \(seen)")
            XCTAssertEqual(seen.last?.picture, new.pixelBuffer.map { ObjectIdentifier($0) }, name)
            XCTAssertEqual(new.sourceID?.loadID, index + 1, name)
            XCTAssertEqual(new.renderState.isStillImage, model.isStillImage, name)
            XCTAssertEqual(new.renderState.transform.zoomScale, 1, name)
            if seen.count == 2 {
                XCTAssertEqual(seen[0].picture, old.pixelBuffer.map { ObjectIdentifier($0) }, name)
                XCTAssertEqual(seen[0].loadID, index, name)
                XCTAssertEqual(seen[0].isStill, old.renderState.isStillImage, name)
                XCTAssertEqual(seen[0].zoom, old.renderState.transform.zoomScale, name)
                XCTAssertEqual(seen[0].mode, old.renderState.contentMode, name)
            }
        }
    }

    /// The deck itself is empty meanwhile, and its controls do not reach the old picture.
    func testTheHeldPictureIsNotTheDecksFile() async throws {
        try await open(try still())
        model.setStillImageZoomPercent(150)
        model.toggleStillImageMirror()
        let old = model.frameOutput.copyMediaFrameSnapshot()
        try await open(red) { [self] in
            XCTAssertFalse(model.isVideoLoaded)
            XCTAssertNil(model.loadedVideoURL)
            model.setStillImageZoomPercent(200)
            model.toggleStillImageMirror()
            model.setStillImageRotationPeriod(1)
            let held = model.frameOutput.copyMediaFrameSnapshot()
            XCTAssertTrue(held.pixelBuffer === old.pixelBuffer)
            XCTAssertEqual(held.renderState.transform.zoomScale, 1.5)
            XCTAssertTrue(held.renderState.transform.isMirroredHorizontally)
            XCTAssertTrue(model.frameOutput.hasPreviewContent)
        }
        try await waitUntil("the video") { model.isVideoLoaded }
        XCTAssertFalse(model.frameOutput.copyMediaFrameSnapshot().renderState.isStillImage)
    }

    /// Of files opened in a row only the last one shows, over the picture from before them all.
    func testFilesOpenedInARowKeepTheFirstPicture() async throws {
        // Its load goes on, and the others wait for it to end, until all were asked for.
        let (ended, end) = AsyncStream.makeStream(of: Void.self)
        model.playerService.soundExtractedGateForTesting = {
            // Not ended by the load's cancellation.
            await Task { for await _ in ended {} }.value
        }
        XCTAssertTrue(model.loadVideo(url: red))
        try await waitUntil("the first file") { model.isVideoLoaded }
        let old = picture
        let last = try still()
        let watcher = Watcher(model)
        for url in [try still(), try pdf(), last] {
            XCTAssertTrue(model.loadVideo(url: url))
            XCTAssertTrue(picture === old)
        }
        end.finish()
        try await waitUntil("the last file") { model.loadedVideoURL == last }
        let seen = watcher.stop()
        XCTAssertFalse(picture === old)
        XCTAssertTrue(seen.allSatisfy { $0.loadID == 1 || $0.loadID == 4 }, "\(seen)")
        XCTAssertEqual(model.frameOutput.copyMediaFrameSnapshot().sourceID?.loadID, 4)
    }

    /// A view draws playing video ahead of the frame presented last; the picture kept is the one it
    /// showed, though the old player still runs.
    func testPlayingVideoIsHeldAtTheFrameShown() async throws {
        let video = TestPaths.fixture("core-long-silent.mp4")
        try await open(video)
        func frame(_ lead: Double) -> CVPixelBuffer? {
            let now = CACurrentMediaTime()
            return model.frameOutput.copyDeckFrame(at: now, lead: lead, presentationTime: now).pixelBuffer
        }
        var ahead = 0
        // The video has few frames a second: seldom one between the two times.
        for turn in 0..<30 where turn < 3 || ahead == 0 {
            model.play()
            try await Task.sleep(for: .milliseconds(130))
            var shown: CVPixelBuffer?
            // Before the picture is held, in the same turn.
            let subscription = model.$isVideoLoaded.dropFirst().filter { !$0 }.sink { _ in
                let presented = frame(0)
                shown = frame(0.25)
                // Another view, drawing less far ahead, asks last.
                _ = frame(0)
                if presented !== shown { ahead += 1 }
            }
            try await open(video) {
                XCTAssertNotNil(shown)
                for lead in [0, 0.1, 0.25] { XCTAssertTrue(frame(lead) === shown) }
            }
            subscription.cancel()
            try await waitUntil("the video") { model.isVideoLoaded }
        }
        XCTAssertGreaterThan(ahead, 0, "no frame was taken ahead")
    }

    func testAFileThatFailsToOpenLeavesTheDeckEmpty() async throws {
        for url in [try file("mp4", Data("no video".utf8)), try file("png", Data("no picture".utf8))] {
            try await open(red)
            try await open(url) { [self] in XCTAssertNotNil(picture) }
            try await waitUntil("the failure") { model.currentLoadID() == nil }
            XCTAssertNil(picture)
            XCTAssertNil(model.frameOutput.copyMediaFrameSnapshot().sourceID)
            XCTAssertFalse(model.frameOutput.hasPreviewContent)
            XCTAssertFalse(model.isOpeningFile)
        }
    }

    /// Of a deck nobody sees, which may be shown before the file is there.
    func testAHiddenDeckKeepsNoPicture() async throws {
        try await open(red)
        var isHeld: Bool?
        let subscription = model.$isOpeningFile.filter { $0 }.sink { [self] _ in isHeld = picture != nil }
        defer { subscription.cancel() }
        XCTAssertTrue(model.loadVideo(url: try still(), holdsPicture: false))
        XCTAssertEqual(isHeld, false)
        try await waitUntil("the still") { model.isStillImage }
        XCTAssertNotNil(picture)
    }

    func testEjectingClearsThePictureAtOnce() async throws {
        let deck = DeckTitleRowView(player: model, servers: Empty<[SyphonServerInfo], Never>().eraseToAnyPublisher(), updater: .shared)
        try await open(red)
        XCTAssertTrue(model.unloadVideo())
        XCTAssertNil(picture)

        // Also while another file is on its way.
        try await open(red)
        XCTAssertTrue(model.loadVideo(url: try still()))
        XCTAssertNotNil(picture)
        XCTAssertTrue(model.isOpeningFile)
        deck.reconcile()
        XCTAssertTrue(deck.ejectButton.isEnabled)
        XCTAssertTrue(model.unloadVideo())
        XCTAssertFalse(model.isOpeningFile)
        deck.reconcile()
        XCTAssertFalse(deck.ejectButton.isEnabled)
        XCTAssertNil(picture)
        XCTAssertNil(model.frameOutput.copyMediaFrameSnapshot().sourceID)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(picture)
    }
}
