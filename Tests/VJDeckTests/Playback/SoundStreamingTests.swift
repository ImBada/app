import XCTest

/// A long file's sound plays from the part that is decoded, while the rest still is.
@MainActor
final class SoundStreamingTests: XCTestCase {
    private var directory: URL!
    private var media: URL!
    /// Lets the decoder go on past the first four seconds.
    private var goOn: URL!
    private var model: PlayerViewModel!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // What is kept of a file goes by its name, too.
        media = directory.appendingPathComponent("\(UUID().uuidString).mp4")
        goOn = directory.appendingPathComponent("go-on")
        // Eight times one second.
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(fileURLWithPath: try BundledFFmpegForTests.executablePath())
        ffmpeg.arguments = ["-v", "error", "-stream_loop", "7", "-i", TestPaths.fixture("core-green-audio.mp4").path,
                            "-c", "copy", media.path]
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        XCTAssertEqual(ffmpeg.terminationStatus, 0)
        model = PlayerViewModel()
        model.playerService.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
    }

    override func tearDown() async throws {
        FileManager.default.createFile(atPath: goOn.path, contents: nil)
        model.cleanup()
        FFmpegDecoder.setExecutableForTesting(nil, for: media)
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    /// Stands in for ffmpeg: four seconds of the sound, then the rest once `goOn` is there.
    private func decodeInTwoParts(fails: Bool = false) throws {
        let script = directory.appendingPathComponent("ffmpeg")
        let bytes = 4 * 44_100 * MemoryLayout<Float>.size  // The fixture is mono.
        try """
        #!/bin/sh
        "\(try BundledFFmpegForTests.executablePath())" "$@" > "\(directory.path)/whole.wav" || exit 1
        head -c \(bytes) "\(directory.path)/whole.wav"
        while [ ! -e "\(goOn.path)" ]; do sleep 0.02; done
        \(fails ? "exit 1" : "tail -c +\(bytes + 1) \"\(directory.path)/whole.wav\"")
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        FFmpegDecoder.setExecutableForTesting(script.path, for: media)
    }

    private func decodeOn() {
        FileManager.default.createFile(atPath: goOn.path, contents: nil)
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 5
        while !condition(), CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard condition() else {
            XCTFail("\(what) did not happen within five seconds")
            throw CancellationError()
        }
    }

    private func peak(of engine: PCMAudioEngine, seconds: Double = 0.1) -> Float {
        engine.renderOffline(frameCount: Int(seconds * 44_100)).map(abs).max() ?? 0
    }

    func testTheSoundPlaysWhileTheRestIsDecoded() async throws {
        try decodeInTwoParts()
        XCTAssertTrue(model.loadVideo(url: media))
        try await waitUntil("the sound") { self.model.playerService.audioCurrentTime != nil }
        XCTAssertNil(model.earlyAudioURL, "not all of it is there")
        XCTAssertEqual(model.audioProcessing, .ready)
        XCTAssertTrue(model.mediaHasSound)
        let engine = try XCTUnwrap(model.playerService.currentAudioEngineForTesting)
        model.play()
        XCTAssertGreaterThan(peak(of: engine), 0.01)

        // Past the part that is there: silent, and it goes on.
        XCTAssertTrue(model.seek(toNormalized: 0.75))
        _ = peak(of: engine)
        XCTAssertEqual(peak(of: engine), 0)
        decodeOn()
        try await waitUntil("the rest") { self.model.earlyAudioURL != nil }
        XCTAssertGreaterThan(peak(of: engine), 0.01)
        XCTAssertTrue(model.playerService.currentAudioEngineForTesting === engine)
        let whole = try XCTUnwrap(AudioUtils.playbackPCM(for: XCTUnwrap(model.earlyAudioURL)))
        XCTAssertEqual(Double(whole.count) / 44_100, 8, accuracy: 0.2)
        XCTAssertNil(model.fallbackAudioSourceURL)
        // Told once.
        XCTAssertNotEqual(model.audioProcessing, .ready)
    }

    /// The peak Normalize goes by is there the next time the file opens.
    func testThePeakIsKept() async throws {
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: media)
        XCTAssertNil(WaveformCache.loadSaved(for: media).soundPeak)
        XCTAssertTrue(model.loadVideo(url: media))
        try await waitUntil("saved") { self.model.earlyAudioURL != nil && WaveformCache.loadSaved(for: media).soundPeak != nil }
        let pcm = try XCTUnwrap(AudioUtils.playbackPCM(for: XCTUnwrap(model.earlyAudioURL)))
        XCTAssertEqual(WaveformCache.loadSaved(for: media).soundPeak, (pcm.left + pcm.right).map(abs).max())
    }

    /// Hundreds of megabytes for a long file.
    func testClosingTheFileFreesItsSamples() async throws {
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: media)
        XCTAssertTrue(model.loadVideo(url: media))
        try await waitUntil("the sound") { self.model.earlyAudioURL != nil && self.model.audioProcessing != .processing }
        weak var buffer: PCMBuffer?
        do {
            let pcm = try XCTUnwrap(AudioUtils.playbackPCM(for: XCTUnwrap(model.earlyAudioURL)))
            buffer = Mirror(reflecting: pcm).descendant("storage", "buffer") as? PCMBuffer
            XCTAssertNotNil(buffer)
        }
        model.cleanup()
        try await waitUntil("freed") { buffer == nil }
    }

    /// What there was of it plays on, and the waveform is read another way.
    func testASoundThatCannotBeDecodedToItsEndKeepsItsStart() async throws {
        try decodeInTwoParts(fails: true)
        XCTAssertTrue(model.loadVideo(url: media))
        try await waitUntil("the sound") { self.model.playerService.audioCurrentTime != nil }
        decodeOn()
        try await waitUntil("the end") { self.model.fallbackAudioSourceURL != nil }
        XCTAssertNil(model.earlyAudioURL)
        XCTAssertTrue(model.mediaHasSound)
        model.play()
        XCTAssertGreaterThan(peak(of: try XCTUnwrap(model.playerService.currentAudioEngineForTesting)), 0.01)
        XCTAssertNil(WaveformCache.loadSaved(for: media).soundPeak)
    }

    /// Another file opened meanwhile ends the decoding, and nothing of the first is kept.
    func testDroppingTheFileWhileItIsDecodedFreesItsSound() async throws {
        try decodeInTwoParts()
        XCTAssertTrue(model.loadVideo(url: media))
        try await waitUntil("the sound") { self.model.playerService.audioCurrentTime != nil }
        weak var engine = model.playerService.currentAudioEngineForTesting
        XCTAssertNotNil(engine)
        XCTAssertTrue(model.loadVideo(url: TestPaths.fixture("core-long-silent.mp4")))
        try await waitUntil("the other file") { self.model.isVideoLoaded && self.model.audioProcessing != .processing }
        try await waitUntil("freed") { engine == nil }
    }
}
