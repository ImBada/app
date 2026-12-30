import CoreMedia
import CoreVideo
import UniformTypeIdentifiers
import XCTest

/// A song without a cover has no video stream: a deck plays its sound and shows no picture.
@MainActor
final class SoundOnlyFileTests: XCTestCase {
    private let song = TestPaths.fixture("core-sound-only.m4a")  // 1 s
    private var otherFiles: [URL] = []
    private var player: FFmpegInProcessPlayer!
    private var model: PlayerViewModel?
    private var pump: RealTimePump?

    override func setUp() async throws {
        try await super.setUp()
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: song)
        player = FFmpegInProcessPlayer(loadID: 1, settingsSnapshot: AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
            frameCacheMB: 32, timelinePreviewCacheMB: 500
        ))
        player.makeOfflineAudioEngineForTesting = Self.offlineEngine
    }

    override func tearDown() async throws {
        pump?.stop()
        pump = nil
        player.cleanup()
        player = nil
        model?.cleanup()
        model = nil
        for url in [song] + otherFiles { FFmpegDecoder.setExecutableForTesting(nil, for: url) }
        try await super.tearDown()
    }

    private nonisolated static func offlineEngine(_ samples: DeckPCM) -> PCMAudioEngine {
        let engine = PCMAudioEngine()
        engine.prepareOffline(samples: samples)
        return engine
    }

    /// Presents as the display link does until `condition` is met.
    private func present(until what: String, _ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 4
        while CACurrentMediaTime() < deadline {
            player.presentFrameForTesting()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("\(what) did not happen within four seconds")
        throw CancellationError()
    }

    private func open(_ other: URL? = nil) async throws -> PCMAudioEngine {
        if let other {
            otherFiles.append(other)
            FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: other)
        }
        try await player.loadVideo(url: other ?? song)
        let engine = try XCTUnwrap(player.pcmAudio)
        pump = RealTimePump(engine)
        return engine
    }

    func testItOpensWithItsLengthAndSound() async throws {
        let engine = try await open()
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(player.duration.seconds, 1, accuracy: 0.03)
        XCTAssertEqual(player.videoItem?.hasSound, true)
        player.play()
        try await present(until: "playing on") { engine.currentTime > 0.2 }
        XCTAssertGreaterThan(try XCTUnwrap(pump).peak(), 0.01)
    }

    func testItStopsAtItsEnd() async throws {
        _ = try await open()
        player.isLooping = false
        player.play()
        try await present(until: "the end") { player.state == .stopped }
        XCTAssertEqual(player.playbackTimeForTesting(), 0, accuracy: 1e-6)
    }

    func testItLoopsWholeAndInARange() async throws {
        let engine = try await open()
        player.isLooping = true
        player.play()
        try await present(until: "two loops") { player.completedLoopCountForTesting >= 2 }
        XCTAssertEqual(player.state, .playing)
        XCTAssertTrue(engine.isPlaying)

        player.setPlaybackRange(PlaybackRange(start: 0.4, end: 0.7)!)
        let loops = player.completedLoopCountForTesting
        try await present(until: "loops of the range") { player.completedLoopCountForTesting >= loops + 3 }
        for _ in 0..<60 {
            player.presentFrameForTesting()
            XCTAssertTrue((0.39...0.71).contains(player.currentTime.seconds), "\(player.currentTime.seconds)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testItSeeksPlayingAndPaused() async throws {
        let engine = try await open()
        XCTAssertTrue(player.seek(toNormalized: 0.5))
        XCTAssertEqual(engine.currentTime, player.duration.seconds * 0.5, accuracy: 1e-3)
        player.play()
        try await present(until: "past the middle") { player.currentTime.seconds > 0.6 }
        XCTAssertTrue(player.seek(toNormalized: 0.1))
        try await present(until: "on from the seek") { (0.15...0.4).contains(player.currentTime.seconds) }
        XCTAssertTrue(engine.isPlaying)
        player.pause()
        let paused = player.playbackTimeForTesting()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(player.playbackTimeForTesting(), paused, accuracy: 1e-6)
    }

    /// No picture comes that the end of a scratch could wait for.
    func testItPlaysAndSeeksRightAfterAScratch() async throws {
        let engine = try await open()
        player.scratchSeek(toSeconds: 0.5)
        player.finalizeScratchPosition()
        XCTAssertEqual(engine.currentTime, 0.5, accuracy: 1e-3)
        XCTAssertTrue(player.seek(toNormalized: 0.2))
        player.scratchSeek(toSeconds: 0.4)
        player.finalizeScratchPosition()
        player.play()
        XCTAssertEqual(player.state, .playing)
        try await present(until: "playing on") { engine.currentTime > 0.5 }
    }

    func testItGoesBackAndOnForwards() async throws {
        _ = try await open()
        XCTAssertTrue(player.seek(toNormalized: 0.9))
        player.play()
        player.setRate(-1)
        try await present(until: "going back") { player.currentTime.seconds < 0.5 }
        player.setRate(1)
        let turned = player.currentTime.seconds
        try await present(until: "going on") { player.currentTime.seconds > turned + 0.15 }
        XCTAssertEqual(player.state, .playing)
    }

    /// The picture of the file before goes, and nothing takes its place.
    func testTheDeckShowsNoPicture() async throws {
        let model = PlayerViewModel()
        self.model = model
        model.playerService.makeOfflineAudioEngineForTesting = Self.offlineEngine
        func open(_ url: URL) async throws {
            XCTAssertTrue(model.loadVideo(url: url))
            let deadline = CACurrentMediaTime() + 5
            while model.loadedVideoURL != url || model.audioProcessing == .processing {
                guard CACurrentMediaTime() < deadline else { return XCTFail("\(url.lastPathComponent) did not open") }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await open(TestPaths.fixture("core-red-silent.mp4"))
        XCTAssertNotNil(model.frameOutput.copyMediaFrameSnapshot().pixelBuffer)
        try await open(song)
        XCTAssertTrue(model.isVideoLoaded)
        XCTAssertTrue(model.mediaHasSound)
        XCTAssertEqual(model.durationSeconds, 1, accuracy: 0.03)
        XCTAssertNil(model.frameOutput.copyMediaFrameSnapshot().pixelBuffer)
    }

    /// The bundled FFmpeg has no PNG decoder.
    func testASongWithACoverThatCannotBeDecodedPlaysWithoutIt() async throws {
        let engine = try await open(TestPaths.fixture("core-sound-png-cover.m4a"))
        XCTAssertEqual(player.duration.seconds, 1, accuracy: 0.03)
        XCTAssertEqual(player.videoItem?.naturalSize, .zero)
        player.play()
        try await present(until: "playing on") { engine.currentTime > 0.2 }
    }

    /// FFmpeg guesses 3 s from the bitrate of this file, which does not say how long it is.
    func testALengthThatWouldBeGuessedIsTheSounds() async throws {
        _ = try await open(TestPaths.fixture("core-sound-uneven.aac"))
        XCTAssertEqual(player.duration.seconds, 6, accuracy: 0.1)
    }

    /// A WAV that is only its header, and one too short to have a length on the deck.
    func testAnEmptySoundFails() async throws {
        func bytes(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        for samples in [Data(), Data([0, 64])] {
            let size = UInt32(samples.count)
            // 16-bit PCM, one channel at 44.1 kHz.
            let header = Data("RIFF".utf8) + bytes(36 + size) + Data("WAVEfmt ".utf8) + bytes(16) + bytes(0x0001_0001)
                + bytes(44100) + bytes(88200) + bytes(0x0010_0002) + Data("data".utf8) + bytes(size)
            try await assertFails(header + samples, "wav")
        }
    }

    /// The guessed length is no reason to open it.
    func testASoundThatCannotBeDecodedFails() async throws {
        // MP3 frame headers, 128 kbit/s at 44.1 kHz, with nonsense after each.
        let frame = Data([0xFF, 0xFB, 0x90, 0]) + Data(repeating: 0xFF, count: 413)
        try await assertFails((0..<100).reduce(into: Data()) { data, _ in data += frame }, "mp3")
    }

    /// It does not open, and does not stay open on its disk.
    private func assertFails(_ data: Data, _ type: String, line: UInt = #line) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("broken-\(UUID().uuidString).\(type)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        otherFiles.append(url)
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: url)
        do {
            try await player.loadVideo(url: url)
            XCTFail("opened, \(player.duration.seconds) s long", line: line)
        } catch {}
        let isOpen = (0..<getdtablesize()).contains { descriptor in
            var path = [CChar](repeating: 0, count: Int(PATH_MAX))
            return fcntl(descriptor, F_GETPATH, &path) == 0 && String(cString: path).hasSuffix(url.lastPathComponent)
        }
        XCTAssertFalse(isOpen, "still open", line: line)
    }

    /// Neither a picture nor a sound.
    func testAFileWithNothingToPlayStillFails() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nothing-\(UUID().uuidString).m4a")
        // The song, with its track's kind and codec renamed to ones that do not exist.
        var data = try Data(contentsOf: song)
        for name in ["soun", "mp4a"] {
            while let range = data.range(of: Data(name.utf8)) { data.replaceSubrange(range, with: Data("zzzz".utf8)) }
        }
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try await player.loadVideo(url: url)
            XCTFail("opened")
        } catch {}
    }

    func testThePanelsOfferSongsButNotForClipsAndMiniDecks() {
        for name in ["m4a", "mp3", "wav", "flac"] {
            let type = UTType(filenameExtension: name)!
            func offers(_ types: [UTType]) -> Bool { types.contains { type.conforms(to: $0) } }
            XCTAssertTrue(offers(MediaFileSupport.pickerContentTypes), name)
            XCTAssertFalse(offers(MediaFileSupport.clipContentTypes), name)
            XCTAssertFalse(offers(MediaFileSupport.videoContentTypes), name)
        }
    }
}
