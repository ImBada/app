import AppKit
import Combine
import XCTest

/// The AppKit overview bar, status line and waveform strip under the deck video.
@MainActor
final class DeckTimelineViewTests: XCTestCase {
    private var players: [PlayerViewModel] = []

    override func tearDown() {
        players.forEach { $0.cleanup() }
        players = []
        super.tearDown()
    }

    private func makePlayer() -> PlayerViewModel {
        let player = PlayerViewModel()
        players.append(player)
        return player
    }

    /// Never touches a microphone.
    private final class IdleOrchestrator: AudioSyncOrchestrating {
        var latencyCompensation: Double = 0
        func prepareVideoAudio(url: URL) async -> Bool { false }
        func resetPreparedVideoAudio() {}
        func setInputDevice(_ selection: AudioDeviceSelection) {}
        func startListening() async throws -> AsyncStream<AudioSyncEvent> { AsyncStream { $0.finish() } }
        func updateLocalTrackingEstimate(_ estimate: AudioSyncClockEstimate?) {}
        func activitySnapshot() -> AudioSyncActivitySnapshot? { nil }
        func reportRuntimeFailure(_ message: String) {}
        func stopListening() {}
    }

    private func makeSync() -> SyncViewModel {
        SyncViewModel(orchestrator: IdleOrchestrator(), inputDevice: Empty().eraseToAnyPublisher())
    }

    private func noWaveform() -> AnyPublisher<WaveformData?, Never> {
        Just(nil).eraseToAnyPublisher()
    }

    private func nextTurn() {
        let turn = expectation(description: "next main-queue turn")
        DispatchQueue.main.async { turn.fulfill() }
        wait(for: [turn], timeout: 1)
    }

    private func nextTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func loadFixture(_ player: PlayerViewModel) async throws {
        try await load(TestPaths.fixture("core-red-silent.mp4"), in: player)
    }

    private func load(_ url: URL, in player: PlayerViewModel) async throws {
        XCTAssertTrue(player.loadVideo(url: url, displayTitle: url.lastPathComponent))
        let clock = ContinuousClock()
        // Xcode's Thread Performance Checker can hold the main thread for
        // several seconds while XCTest records one of its warnings.
        let deadline = clock.now.advanced(by: .seconds(10))
        while !isOpen(url, in: player) && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(isOpen(url, in: player), "fixture did not load")
    }

    private func isOpen(_ url: URL, in player: PlayerViewModel) -> Bool {
        player.loadedVideoURL == url && player.isVideoLoaded && player.durationSeconds > 0
    }

    // MARK: Overview bar

    func testOverviewPlayheadFollowsTheClockWithoutRedrawingTheBar() {
        let player = makePlayer()
        let bar = DeckOverviewBarView(player: player, sync: makeSync(), waveform: noWaveform())
        bar.frame = NSRect(x: 0, y: 0, width: 200, height: DeckOverviewBarView.height)
        player.durationSeconds = 100
        nextTurn()
        let revision = bar.contentRevision

        player.playbackClock.jump(to: 50)
        XCTAssertEqual(bar.shownPosition, 0.5, accuracy: 1e-9)
        XCTAssertEqual(bar.contentRevision, revision, "time passing moves layers only")

        player.markers = [0.25]
        nextTurn()
        XCTAssertEqual(bar.content.markers, [0.25])
        XCTAssertEqual(bar.contentRevision, revision + 1, "a new marker is drawn")
    }

    func testOverviewRightClickTogglesAMarkerUnderThePointer() {
        let player = makePlayer()
        player.isVideoLoaded = true
        let bar = DeckOverviewBarView(player: player, sync: makeSync(), waveform: noWaveform())
        bar.frame = NSRect(x: 0, y: 0, width: 200, height: DeckOverviewBarView.height)

        bar.rightClick(atX: 50)
        XCTAssertEqual(player.markers, [0.25])
        bar.rightClick(atX: 54)
        XCTAssertEqual(player.markers, [], "a click within 6 points removes it")
    }

    func testOverviewSyncWindowFollowsTheSyncState() {
        let player = makePlayer()
        let sync = makeSync()
        let bar = DeckOverviewBarView(player: player, sync: sync, waveform: noWaveform())
        player.durationSeconds = 100
        sync.syncedPositionSeconds = 50
        sync.state = .listening(0)
        nextTurn()
        let window = try? XCTUnwrap(bar.content.syncWindow)
        XCTAssertEqual(window?.left ?? 0, 0.4, accuracy: 1e-9)
        XCTAssertEqual(window?.right ?? 0, 0.6, accuracy: 1e-9)
        XCTAssertEqual(window?.kind, .listening)

        sync.syncedPositionSeconds = 130
        sync.state = .outsideRange(130)
        nextTurn()
        let pastEnd = try? XCTUnwrap(bar.content.syncWindow)
        XCTAssertEqual(pastEnd?.left ?? 0, 0.9, accuracy: 1e-9, "audio past the end shows at the end of the bar")
        XCTAssertEqual(pastEnd?.right ?? 0, 1, accuracy: 1e-9)
        XCTAssertEqual(pastEnd?.kind, .outsideRange)

        sync.syncedPositionSeconds = nil
        nextTurn()
        XCTAssertNil(bar.content.syncWindow)
    }

    func testOverviewDragSeeksAndABracketDragMovesTheRangeEdge() async throws {
        let player = makePlayer()
        try await loadFixture(player)
        let bar = DeckOverviewBarView(player: player, sync: makeSync(), waveform: noWaveform())
        bar.frame = NSRect(x: 0, y: 0, width: 200, height: DeckOverviewBarView.height)
        bar.reconcile()
        XCTAssertEqual(bar.editableRange, .full)
        XCTAssertEqual(bar.rangeEdge(near: 3), .start)
        XCTAssertEqual(bar.rangeEdge(near: 197), .end)
        XCTAssertNil(bar.rangeEdge(near: 100))

        bar.beginDrag(atX: 120)
        XCTAssertEqual(bar.dragPosition ?? 0, 0.6, accuracy: 1e-9)
        bar.endDrag(atX: 100)
        XCTAssertNil(bar.dragPosition)
        XCTAssertEqual(player.normalizedPosition, 0.5, accuracy: 1e-3)

        // Live drag updates are not persisted, so the drag ends before its commit.
        bar.beginDrag(atX: 0)
        bar.continueDrag(toX: 1)
        XCTAssertNil(player.playbackRange, "jitter under 2 points keeps a click on a bracket a seek")
        bar.continueDrag(toX: 80)
        XCTAssertEqual(player.playbackRange?.start ?? 0, 0.4, accuracy: 1e-9)
        XCTAssertEqual(player.normalizedPosition, 0.4, accuracy: 1e-3, "paused, the frame at the edge shows")
        player.setPlaybackRangeEdge(.start, to: 0, persist: false)
        XCTAssertNil(player.playbackRange)
    }

    func testOverviewBarLetsGoOfADragWhenTheDeckTakesItAway() async throws {
        let player = makePlayer()
        try await loadFixture(player)
        let bar = DeckOverviewBarView(player: player, sync: makeSync(), waveform: noWaveform())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: DeckOverviewBarView.height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: window.contentLayoutRect)
        window.contentView = host
        bar.frame = host.bounds
        host.addSubview(bar)
        bar.reconcile()

        bar.beginDrag(atX: 100)
        XCTAssertNotNil(bar.dragPosition)
        // A still image loads from MIDI while the mouse is still held on the bar.
        bar.removeFromSuperview()
        XCTAssertNil(bar.dragPosition, "the playhead follows playback again")

        host.addSubview(bar)
        bar.continueDrag(toX: 160)
        XCTAssertNil(bar.dragPosition, "the old drag is over")
        XCTAssertEqual(player.normalizedPosition, 0.5, accuracy: 1e-3)
    }

    /// A cue or MIDI loads the next file while a range bracket is held.
    func testABracketDragDoesNotReachTheFileLoadedMeanwhile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Named for this test: what the cache keeps goes by the name.
        let files = try ["core-red-silent.mp4", "core-blue-silent.mp4"].map { fixture in
            let url = directory.appendingPathComponent("\(UUID().uuidString)-\(fixture)")
            try FileManager.default.copyItem(at: TestPaths.fixture(fixture), to: url)
            return url
        }
        defer {
            for file in files {
                let cache = WaveformCache.beatGridFile(for: file).deletingLastPathComponent()
                let key = WaveformCache.hotCueSourceIdentifier(for: file)
                for saved in (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
                where saved.lastPathComponent.hasPrefix(key) {
                    try? FileManager.default.removeItem(at: saved)
                }
            }
            try? FileManager.default.removeItem(at: directory)
        }
        let nextRange = try XCTUnwrap(PlaybackRange(start: 0.25, end: 0.75))

        enum Then { case release, pressAgain, onlyPressed }
        for then in [Then.release, .pressAgain, .onlyPressed] {
            WaveformCache.savePlaybackRange(nextRange, for: files[1])
            let player = makePlayer()
            try await load(files[0], in: player)
            let bar = DeckOverviewBarView(player: player, sync: makeSync(), waveform: noWaveform())
            bar.frame = NSRect(x: 0, y: 0, width: 200, height: DeckOverviewBarView.height)
            bar.reconcile()
            bar.beginDrag(atX: 0)
            if then != .onlyPressed {
                bar.continueDrag(toX: 80)
                XCTAssertEqual(player.playbackRange?.start ?? 0, 0.4, accuracy: 1e-9)
            }

            try await load(files[1], in: player)
            // The file's saved range follows a moment after it opened.
            for _ in 0..<100 where player.playbackRange != nextRange { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(player.playbackRange, nextRange)
            let position = player.normalizedPosition
            if then == .pressAgain {
                // The mouse-up never came.
                player.setPlaybackRangeEdge(.start, to: 0.5, persist: false)
                bar.beginDrag(atX: 120)
                XCTAssertEqual(bar.dragPosition ?? 0, 0.6, accuracy: 1e-9, "a new drag works")
                bar.endDrag(atX: 120)
            } else {
                bar.continueDrag(toX: 90)
                bar.endDrag(atX: 90)
                XCTAssertEqual(player.playbackRange, nextRange, "\(then)")
                XCTAssertEqual(player.normalizedPosition, position, accuracy: 1e-9, "\(then)")
            }
            XCTAssertEqual(WaveformCache.loadSaved(for: files[1]).playbackRange, nextRange, "\(then)")
        }

        // A drag that starts on the file is saved for it.
        let player = try XCTUnwrap(players.last)
        let bar = DeckOverviewBarView(player: player, sync: makeSync(), waveform: noWaveform())
        bar.frame = NSRect(x: 0, y: 0, width: 200, height: DeckOverviewBarView.height)
        bar.reconcile()
        bar.beginDrag(atX: 50)
        bar.continueDrag(toX: 80)
        bar.endDrag(atX: 80)
        XCTAssertEqual(WaveformCache.loadSaved(for: files[1]).playbackRange?.start ?? 0, 0.4, accuracy: 1e-9)
    }

    func testPausingDuringAnOverviewDragKeepsTheDragAsAPausedScrub() async throws {
        let player = makePlayer()
        try await loadFixture(player)
        let bar = DeckOverviewBarView(player: player, sync: makeSync(), waveform: noWaveform())
        bar.frame = NSRect(x: 0, y: 0, width: 200, height: DeckOverviewBarView.height)
        bar.reconcile()

        player.playbackState = .playing
        bar.beginDrag(atX: 100)
        XCTAssertEqual(bar.dragPosition ?? 0, 0.5, accuracy: 1e-9)
        player.playbackState = .paused  // e.g. a MIDI Play/Pause while the mouse is held
        XCTAssertNil(bar.dragPosition, "the preview seek is committed")

        bar.continueDrag(toX: 140)
        XCTAssertEqual(bar.dragPosition ?? 0, 0.7, accuracy: 1e-9, "the same drag goes on")
        XCTAssertEqual(player.normalizedPosition, 0.7, accuracy: 1e-3)
        bar.endDrag(atX: 140)
        XCTAssertNil(bar.dragPosition)
    }

    /// The marks stand half above the bar, in the gap its row leaves, which stays no part of it.
    func testOverviewMarksReachAboveTheBarButTakeNoClicksThere() {
        let bar = DeckOverviewBarView(player: makePlayer(), sync: nil, waveform: noWaveform(), showsHint: false)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        bar.frame = NSRect(x: 20, y: 20, width: 200, height: DeckOverviewBarView.height)
        host.addSubview(bar)
        bar.layoutSubtreeIfNeeded()

        let above = NSPoint(x: 100, y: bar.frame.maxY + 2)
        XCTAssertTrue(bar.subviews.contains { $0.convert($0.bounds, to: host).contains(above) })
        XCTAssertLessThanOrEqual(DeckOverviewBarView.marksOverhang, DeckLayout.rowSpacing)
        XCTAssertLessThanOrEqual(DeckOverviewBarView.marksOverhang, MiniDeckWindowRootView.rowSpacing)
        XCTAssertIdentical(host.hitTest(above), host)
        XCTAssertIdentical(host.hitTest(NSPoint(x: 100, y: bar.frame.midY)), bar)
    }

    // MARK: Marks

    func testHotCueNumbersAreEachDrawnWholeInTheirCell() throws {
        for side in [8, 10, 16, 20] {
            let pixels = try XCTUnwrap(HotCueBadge.digitAtlas(side: side))
            let width = side * HotCuePalette.slotCount
            XCTAssertEqual(pixels.count, width * side)
            var cells = Set<[UInt8]>()
            for slot in 0..<HotCuePalette.slotCount {
                let rows = (0..<side).map { row in Array(pixels[(row * width + slot * side)..<(row * width + (slot + 1) * side)]) }
                XCTAssertGreaterThan(rows.joined().max() ?? 0, 200, "number \(slot + 1) at \(side) pixels")
                XCTAssertEqual((rows.first ?? []).max(), 0, "it leaves the cell's edges empty")
                XCTAssertEqual((rows.last ?? []).max(), 0)
                XCTAssertEqual(rows.map { max($0[0], $0[side - 1]) }.max(), 0)
                cells.insert(Array(rows.joined()))
            }
            XCTAssertEqual(cells.count, HotCuePalette.slotCount, "all different")
        }
    }

    func testTheStripKeepsLanesForTheGridAtEveryHeight() {
        for height in stride(from: Double(DeckWaveformStripView.minimumHeight),
                             through: Double(DeckWaveformStripView.maximumHeight), by: 5) {
            let lanes = WaveformLanes(stripHeight: height)
            XCTAssertGreaterThanOrEqual(lanes.height, 2.5, "\(height)")
            XCTAssertGreaterThan(height - 2 * lanes.height, height * 0.6, "\(height): most of it is the waveform")
            XCTAssertLessThan(lanes.badgeSide, height * 0.6)
        }
        XCTAssertEqual(WaveformLanes(stripHeight: 80).height, 8, "no more than 8 points")
    }

    // MARK: Hints

    func testHintDismissesOnlyOnATapInsideIt() {
        let hint = DeckHintOverlayView(cornerRadius: 4, opacity: 0.75)
        hint.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
        var clicks = 0
        hint.onClick = { clicks += 1 }
        func event(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 20), modifierFlags: [],
                               timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                               clickCount: 1, pressure: 0)!
        }
        hint.mouseDown(with: event(.leftMouseDown, 100))
        hint.mouseUp(with: event(.leftMouseUp, 300))
        XCTAssertEqual(clicks, 0, "dragged off the hint")

        hint.mouseDown(with: event(.leftMouseDown, 100))
        hint.mouseDragged(with: event(.leftMouseDragged, 300))
        hint.mouseUp(with: event(.leftMouseUp, 102))
        XCTAssertEqual(clicks, 0, "dragged off and back is not a tap")

        hint.mouseDown(with: event(.leftMouseDown, 100))
        hint.mouseDragged(with: event(.leftMouseDragged, 102))
        hint.mouseUp(with: event(.leftMouseUp, 102))
        XCTAssertEqual(clicks, 1)
    }

    func testStripHintTextWrapsToItsColumn() throws {
        let strip = DeckWaveformStripView(
            player: makePlayer(),
            midi: MIDIViewModel(deck: 1, liveInputsEnabled: false),
            waveform: noWaveform()
        )
        strip.frame = NSRect(x: 0, y: 0, width: 330, height: 60)
        strip.layoutSubtreeIfNeeded()
        let columns = try XCTUnwrap(strip.hint.subviews.first as? DeckHintColumnsView)
        columns.layoutSubtreeIfNeeded()
        let columnWidth = (columns.bounds.width - 2) / 3
        let middle = try XCTUnwrap(columns.columns[1].labels.first)
        // Label frames reach 2 points past their text on each side.
        XCTAssertLessThanOrEqual(middle.frame.width, columnWidth + 4)
        XCTAssertGreaterThanOrEqual(middle.frame.minX, columnWidth - 2)
        XCTAssertLessThanOrEqual(middle.frame.maxX, columnWidth * 2 + 3)
        XCTAssertGreaterThan(middle.frame.height, 20, "the long line wraps")

        // At the default deck size SwiftUI fit the side notes on one truncated line.
        strip.frame.size = NSSize(width: 249, height: 44)
        strip.layoutSubtreeIfNeeded()
        columns.layoutSubtreeIfNeeded()
        XCTAssertEqual(columns.columns[0].labels[1].maximumNumberOfLines, 1)
        XCTAssertEqual(columns.columns[2].labels[1].maximumNumberOfLines, 1)
        XCTAssertEqual(middle.maximumNumberOfLines, 2)

        // A strip at its 15-point minimum: one truncated line.
        strip.frame.size.height = DeckWaveformStripView.minimumHeight
        strip.layoutSubtreeIfNeeded()
        columns.layoutSubtreeIfNeeded()
        XCTAssertEqual(middle.maximumNumberOfLines, 1)
        XCTAssertLessThanOrEqual(middle.frame.height, 16)
        XCTAssertLessThanOrEqual(middle.frame.width, columnWidth + 4)

        // Text that just fits its column stays on one line.
        strip.frame.size = NSSize(width: 258, height: 61)
        strip.layoutSubtreeIfNeeded()
        columns.layoutSubtreeIfNeeded()
        XCTAssertEqual(columns.columns[2].labels[1].maximumNumberOfLines, 1, "Hold to speed up")
    }

    // MARK: Status line

    func testStatusLineShowsTimeDurationAndTheStatusThatOutranksTheOthers() {
        let player = makePlayer()
        let sync = makeSync()
        let line = DeckStatusLineView(player: player, sync: sync)
        line.frame = NSRect(x: 0, y: 0, width: 300, height: DeckStatusLineView.height)
        XCTAssertNil(line.status)
        XCTAssertTrue(line.statusLabel.isHidden)

        player.playbackClock.jump(to: 65)
        XCTAssertEqual(line.timeLabel.stringValue, TimeFormatter.format(seconds: 65))
        player.durationSeconds = 125
        nextTurn()
        XCTAssertEqual(line.durationLabel.stringValue, TimeFormatter.format(seconds: 125))

        player.browserInputActive = true
        nextTurn()
        XCTAssertNil(line.status, "no waveform is being analyzed")

        sync.state = .failed("No match")
        nextTurn()
        XCTAssertEqual(line.status, .syncError("No match"))
        XCTAssertEqual(line.statusLabel.stringValue, "No match")
        XCTAssertFalse(line.statusLabel.isHidden)
        line.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(line.statusLabel.frame.minX, line.timeLabel.frame.maxX)
        XCTAssertLessThan(line.statusLabel.frame.maxX, line.durationLabel.frame.minX)

        sync.state = .idle
        player.browserInputActive = false
        nextTurn()
        XCTAssertNil(line.status)
        XCTAssertTrue(line.statusLabel.isHidden)
    }

    func testStatusLineOffersToClearAPlaybackRange() async throws {
        let player = makePlayer()
        try await loadFixture(player)
        let line = DeckStatusLineView(player: player, sync: makeSync())
        player.setPlaybackRangeEdge(.start, to: 0.25, persist: false)
        await nextTurn()
        guard case .playbackRange(let text) = line.status else {
            return XCTFail("expected the range, got \(String(describing: line.status))")
        }
        XCTAssertEqual(text, player.playbackRangeFormatted)
        XCTAssertEqual(line.statusLabel.menu?.items.map(\.title), ["Clear Playback Range"])
        player.setPlaybackRangeEdge(.start, to: 0, persist: false)
        await nextTurn()
        XCTAssertNil(line.statusLabel.menu)
    }

    // MARK: Waveform strip

    func testStripNudgesWhileHeldAndResetsOnRelease() {
        let player = makePlayer()
        let strip = DeckWaveformStripView(
            player: player,
            midi: MIDIViewModel(deck: 1, liveInputsEnabled: false),
            waveform: noWaveform()
        )
        strip.frame = NSRect(x: 0, y: 0, width: 400, height: 60)
        let settings = AppSettings.shared

        // Paused: the edges nudge by where the press started.
        strip.beginDrag(atX: 10)
        XCTAssertEqual(strip.currentRate, settings.slowRate)
        strip.continueDrag(toX: 390)
        XCTAssertEqual(strip.currentRate, settings.slowRate)
        strip.finishInteraction()
        XCTAssertEqual(strip.currentRate, 1)

        // Paused: the middle scratches.
        strip.beginDrag(atX: 200)
        XCTAssertTrue(strip.isScratchDragging)
        XCTAssertEqual(strip.currentRate, 1)
        strip.finishInteraction()
        XCTAssertFalse(strip.isScratchDragging)

        // Playing: the half under the pointer nudges.
        player.playbackState = .playing
        defer { player.playbackState = .idle }
        strip.beginDrag(atX: 300)
        XCTAssertEqual(strip.currentRate, settings.fastRate)
        strip.continueDrag(toX: 100)
        XCTAssertEqual(strip.currentRate, settings.slowRate)
        strip.finishInteraction()
        XCTAssertEqual(strip.currentRate, 1)
    }

    func testStripRightClickTogglesAMarkerAtThePlayhead() {
        let player = makePlayer()
        player.isVideoLoaded = true
        let strip = DeckWaveformStripView(
            player: player,
            midi: MIDIViewModel(deck: 1, liveInputsEnabled: false),
            waveform: noWaveform()
        )
        strip.rightClick()
        XCTAssertEqual(player.markers, [0])
    }

    func testStripZoomLabelIsGoneWhenTheStripComesBack() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: WaveformZoom.defaultsKey)
        defer { defaults.set(saved, forKey: WaveformZoom.defaultsKey) }
        let strip = DeckWaveformStripView(
            player: makePlayer(),
            midi: MIDIViewModel(deck: 1, liveInputsEnabled: false),
            waveform: noWaveform()
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 60), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: window.contentLayoutRect)
        host.wantsLayer = true
        window.contentView = host
        host.addSubview(strip)
        strip.changeZoom(steps: -1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(strip.zoomLabel.alphaValue, 1, "showing the zoom")

        // Another scene takes the deck before the label fades, then the waveform returns.
        strip.removeFromSuperview()
        host.addSubview(strip)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(strip.zoomLabel.alphaValue, 0)
    }

    func testStripZoomStaysInItsRangeAndIsRemembered() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: WaveformZoom.defaultsKey)
        defer { defaults.set(saved, forKey: WaveformZoom.defaultsKey) }
        let strip = DeckWaveformStripView(
            player: makePlayer(),
            midi: MIDIViewModel(deck: 1, liveInputsEnabled: false),
            waveform: noWaveform()
        )
        strip.changeZoom(steps: 100)
        XCTAssertEqual(strip.visibleSeconds, 30)
        XCTAssertEqual(defaults.double(forKey: WaveformZoom.defaultsKey), 30)
        strip.zoomInButton.performClick(nil)
        XCTAssertEqual(strip.visibleSeconds, 25, "+ shows fewer seconds")
        strip.changeZoom(steps: -100)
        XCTAssertEqual(strip.visibleSeconds, 2)
        XCTAssertEqual(strip.zoomLabel.stringValue, "2s")
    }

    func testStripShowsMappingTargetsInMappingModeAndHidesZoom() {
        let midi = MIDIViewModel(deck: 1, liveInputsEnabled: false)
        let strip = DeckWaveformStripView(player: makePlayer(), midi: midi, waveform: noWaveform())
        strip.hint.setShown(false, animated: false)
        strip.reconcile()
        XCTAssertTrue(strip.mappingOverlay.isHidden)
        XCTAssertFalse(strip.zoomInButton.isHidden)

        midi.toggleMappingMode()
        defer { if midi.isMappingMode { midi.cancelMapping() } }
        nextTurn()
        XCTAssertFalse(strip.mappingOverlay.isHidden)
        XCTAssertTrue(strip.zoomInButton.isHidden)

        strip.mappingOverlay.slowButton.performClick(nil)
        XCTAssertEqual(midi.pendingAction, .nudgeSlow)
        let menu = strip.mappingOverlay.jogButtons[0].makeMenu()
        XCTAssertEqual(menu.items.filter(\.isSectionHeader).map(\.title), ["Recommended", "Other MIDI formats"])
        XCTAssertEqual(menu.items.filter { $0.action != nil }.count, 5)
    }
}
