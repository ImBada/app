import CryptoKit
import XCTest

/// A drum loop: a kick on every beat, a snare on two and four, hats on the eighths (44.1 kHz).
func drumLoop(bpm: Double, seconds: Double, offset: Double = 0.2) -> [Float] {
    let rate = WaveformDetail.sampleRate
    var out = [Float](repeating: 0, count: Int(seconds * rate))
    var seed: UInt32 = 1
    func noise() -> Float {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return Float(seed >> 8) / Float(1 << 23) - 1
    }
    func add(at start: Int, length: Double, _ sample: (Double) -> Float) {
        for k in 0..<Int(length * rate) where start + k < out.count {
            out[start + k] += sample(Double(k) / rate)
        }
    }
    let beat = 60 / bpm
    var time = offset
    var index = 0
    while time < seconds {
        let start = Int(time * rate)
        add(at: start, length: 0.18) { t in Float(0.9 * exp(-t * 18) * sin(2 * .pi * (50 + 90 * exp(-t * 30)) * t)) }
        if index % 2 == 1 {
            add(at: start, length: 0.12) { t in Float(0.35 * exp(-t * 25)) * noise() }
        }
        for half in 0..<2 {
            add(at: start + Int(Double(half) * beat / 2 * rate), length: 0.03) { t in Float(0.12 * exp(-t * 120)) * noise() }
        }
        time += beat
        index += 1
    }
    return out
}

private func sine(seconds: Double, amplitude: Float = 0.5) -> [Float] {
    (0..<Int(seconds * WaveformDetail.sampleRate)).map {
        amplitude * Float(sin(2 * Double.pi * 440 * Double($0) / WaveformDetail.sampleRate))
    }
}

/// Returns `analysis` and counts the calls; fails the test when called with `forbidden`.
final class FakeBeatAnalyzer: BeatAnalyzing, @unchecked Sendable {
    let name = "Fake"
    private let lock = NSLock()
    private var analysis: BeatAnalysis?
    private var count = 0

    init(_ analysis: BeatAnalysis?) {
        self.analysis = analysis
    }

    var calls: Int { lock.withLock { count } }

    func analyze(_ audio: AnalysisAudio) async throws -> BeatAnalysis {
        let analysis = lock.withLock { () -> BeatAnalysis? in
            count += 1
            return self.analysis
        }
        guard let analysis else { throw CancellationError() }
        return analysis
    }

    static func steady(bpm: Double, seconds: Double) -> FakeBeatAnalyzer {
        let beats = Array(stride(from: 0.2, to: seconds, by: 60 / bpm))
        return FakeBeatAnalyzer(BeatAnalysis(bpm: bpm, beats: beats,
                                             bars: stride(from: 0, to: beats.count, by: 4).map { beats[$0] }))
    }
}

/// Holds each analysis until `open()`, so a test can act while it runs; cancelling ends it.
final class GatedBeatAnalyzer: BeatAnalyzing, @unchecked Sendable {
    let name = "Gated"
    private let lock = NSLock()
    private let analysis: BeatAnalysis
    private var isOpen = false
    private var count = 0

    init(bpm: Double, seconds: Double) {
        let beats = Array(stride(from: 0.2, to: seconds, by: 60 / bpm))
        analysis = BeatAnalysis(bpm: bpm, beats: beats, bars: stride(from: 0, to: beats.count, by: 4).map { beats[$0] })
    }

    var calls: Int { lock.withLock { count } }

    func open() { lock.withLock { isOpen = true } }

    func analyze(_ audio: AnalysisAudio) async throws -> BeatAnalysis {
        lock.withLock { count += 1 }
        while !lock.withLock({ isOpen }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        return analysis
    }
}

final class BeatGridTests: XCTestCase {
    func testBarsMarkTheirBeatsAndTheIntervalsAreTheUsualGaps() throws {
        var beats = Array(stride(from: 0.0, to: 8, by: 0.5))
        beats[5] += 0.02
        let bars = [0.0, 2.003, 4.0, 6.0]
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: beats.shuffled(), bars: bars))

        XCTAssertEqual(grid.times.count, 16, "bars on beats add no lines")
        XCTAssertEqual(grid.times, grid.times.sorted())
        XCTAssertEqual(grid.startsBar.enumerated().filter(\.element).map(\.offset), [0, 4, 8, 12])
        XCTAssertEqual(grid.beatInterval, 0.5, accuracy: 1e-9)
        XCTAssertEqual(grid.barInterval, 2, accuracy: 0.01)
    }

    func testABarOffEveryBeatIsALineOfItsOwn() throws {
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1, 1.5], bars: [0, 1.25]))
        XCTAssertEqual(grid.times, [0, 0.5, 1, 1.25, 1.5])
        XCTAssertEqual(grid.startsBar, [true, false, false, true, false])
    }

    func testNoTempoOrTooFewBeatsIsNoGrid() {
        XCTAssertNil(BeatGrid(bpm: 120, beats: [1], bars: []))
        XCTAssertNil(BeatGrid(bpm: 120, beats: [1, .nan, .infinity, 1.0001], bars: []), "repeats and non-finite times drop")
        XCTAssertNil(BeatGrid(bpm: 0, beats: [0, 0.5, 1], bars: []))
        XCTAssertNil(BeatGrid(bpm: .nan, beats: [0, 0.5, 1], bars: []))
        XCTAssertNil(BeatGrid(BeatGridRecord.noRhythm(analyzer: "Fake", system: "")))
        XCTAssertNotNil(BeatGrid(bpm: 120, beats: [0, 0.5], bars: []))
    }

    func testCloseLinesAreLeftOutAndFadeInAsTheyMoveApart() throws {
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: Array(stride(from: 0.0, to: 8, by: 0.5)),
                                          bars: [0, 2, 4, 6]))
        func visibility(beatSpacing points: Double) -> (beats: Double, bars: Double) {
            grid.visibility(secondsPerPoint: 0.5 / points, minimumSpacing: 6)
        }
        XCTAssertEqual(visibility(beatSpacing: 20).beats, 1)
        XCTAssertEqual(visibility(beatSpacing: 9).beats, 1, accuracy: 1e-9)
        XCTAssertEqual(visibility(beatSpacing: 7.5).beats, 0.5, accuracy: 1e-9)
        XCTAssertEqual(visibility(beatSpacing: 6).beats, 0, accuracy: 1e-9)
        XCTAssertEqual(visibility(beatSpacing: 4).beats, 0)
        XCTAssertEqual(visibility(beatSpacing: 4).bars, 1, "bars are four beats apart")
        XCTAssertEqual(visibility(beatSpacing: 1).bars, 0)

        let noBars = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1], bars: []))
        XCTAssertEqual(noBars.visibility(secondsPerPoint: 0.01, minimumSpacing: 6).bars, 0)
    }

    func testFirstIndexFindsTheFirstLineOnScreen() throws {
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1, 1.5], bars: []))
        XCTAssertEqual(grid.firstIndex(atOrAfter: -1), 0)
        XCTAssertEqual(grid.firstIndex(atOrAfter: 0.5), 1)
        XCTAssertEqual(grid.firstIndex(atOrAfter: 0.6), 2)
        XCTAssertEqual(grid.firstIndex(atOrAfter: 9), 4)
    }

    func testALoneBarDrawsAsAPlainBeat() throws {
        // With one bar there is no bar spacing to fade by, so it would never show.
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1, 1.5], bars: [0.5]))
        XCTAssertEqual(grid.times, [0, 0.5, 1, 1.5])
        XCTAssertFalse(grid.startsBar.contains(true))
        XCTAssertEqual(grid.barInterval, 0)
        XCTAssertGreaterThan(grid.visibility(secondsPerPoint: 0.001, minimumSpacing: 6).beats, 0)
    }
}

final class RhythmActivityTests: XCTestCase {
    func testOnlyAudioThatKeepsRisingHasRhythm() {
        let seconds = 8.0
        let count = Int(seconds * WaveformDetail.sampleRate)
        var seed: UInt32 = 7
        let noise = (0..<count).map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return 0.2 * (Float(seed >> 8) / Float(1 << 23) - 1)
        }
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: [Float](repeating: 0, count: count))), "silence")
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: sine(seconds: seconds))), "a held tone")
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: noise)), "steady noise")
        XCTAssertTrue(RhythmActivity.hasRhythm(AnalysisAudio(mono: drumLoop(bpm: 120, seconds: seconds))))
        XCTAssertTrue(RhythmActivity.hasRhythm(AnalysisAudio(mono: drumLoop(bpm: 120, seconds: seconds).map { $0 * 0.1 })),
                      "quieter, still a beat")
    }

    func testAShortSoundHasNoRhythm() {
        let drums = drumLoop(bpm: 120, seconds: 2)
        let padded = drums + [Float](repeating: 0, count: Int(10 * WaveformDetail.sampleRate))
        let measurement = RhythmActivity.measure(AnalysisAudio(mono: padded))
        XCTAssertLessThan(measurement?.soundingSeconds ?? 0, RhythmActivity.minimumSoundingSeconds)
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: padded)))
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: [])))
    }

    func testTheGuardRunsBeforeTheAnalyzer() async throws {
        let analyzer = FakeBeatAnalyzer.steady(bpm: 40, seconds: 8)
        let silent = AnalysisAudio(mono: [Float](repeating: 0, count: 8 * 44_100))
        let record = try await BeatGridAnalysis.record(for: silent, analyzer: analyzer)
        XCTAssertNil(record.bpm)
        XCTAssertEqual(analyzer.calls, 0, "silence is never analyzed")

        let drums = AnalysisAudio(mono: drumLoop(bpm: 120, seconds: 8))
        let found = try await BeatGridAnalysis.record(for: drums, analyzer: FakeBeatAnalyzer.steady(bpm: 120, seconds: 8))
        XCTAssertEqual(found.bpm, 120)
        XCTAssertEqual(found.analyzer, "Fake")
        XCTAssertNotNil(BeatGrid(found))

        let nothing = try await BeatGridAnalysis.record(
            for: drums, analyzer: FakeBeatAnalyzer(BeatAnalysis(bpm: nil, beats: [1, 2], bars: [])))
        XCTAssertNil(nothing.bpm, "no tempo is no grid")
        XCTAssertEqual(nothing.beats, [])
    }

    func testACancelledGuardIsNoResultToKeep() async {
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: 8)
        let drums = AnalysisAudio(mono: drumLoop(bpm: 120, seconds: 8))
        let task = Task { () async throws -> BeatGridRecord in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BeatGridAnalysis.record(for: drums, analyzer: analyzer)
        }
        do {
            let record = try await task.value
            XCTFail("a scan cut short is not 'no rhythm': \(record)")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(analyzer.calls, 0)
    }

    /// The system's analysis, fed the shared PCM a second at a time.
    func testTheSystemAnalyzerFindsADrumLoopsTempo() async throws {
        guard #available(macOS 27.0, *) else { throw XCTSkip("Music Understanding needs macOS 27") }
        let analysis: BeatAnalysis
        do {
            analysis = try await MusicUnderstandingBeatAnalyzer()
                .analyze(AnalysisAudio(mono: drumLoop(bpm: 120, seconds: 20, offset: 0.25)))
        } catch {
            throw XCTSkip("the system analysis is unavailable here: \(error)")
        }
        let grid = try XCTUnwrap(BeatGrid(bpm: analysis.bpm ?? 0, beats: analysis.beats, bars: analysis.bars))
        XCTAssertEqual(grid.bpm, 120, accuracy: 0.5)
        XCTAssertEqual(grid.beatInterval, 0.5, accuracy: 0.01)
        XCTAssertGreaterThan(grid.times.count, 30)
        let first = try XCTUnwrap(grid.times.first)
        XCTAssertEqual(first.truncatingRemainder(dividingBy: 0.5), 0.25, accuracy: 0.03, "on the kicks")
    }
}

@MainActor
final class BeatGridCacheTests: XCTestCase {
    private var sourceURL: URL!
    private var audioURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("beat-grid-cache-\(UUID().uuidString).wav")
        audioURL = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
    }

    override func tearDown() async throws {
        AudioUtils.clearPCMCache(for: audioURL)
        WaveformCache.clearHotCueSessionForTesting(for: sourceURL)
        Self.removeCacheFiles(of: sourceURL)
        try await super.tearDown()
    }

    private static func removeCacheFiles(of source: URL) {
        // A missing source uses the filename/size key.
        let key = SHA256.hash(data: Data("\(source.lastPathComponent)|0".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
        for suffix in [".json", ".metadata.json", ".detail", ".beats"] {
            try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent(key + suffix))
        }
    }

    private func waitUntil(_ condition: () -> Bool, _ message: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail(message) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func isAnalyzed() -> Bool {
        if case .missing = WaveformCache.loadBeatGrid(for: sourceURL) { return false }
        return true
    }

    func testATrackIsAnalyzedOnceAndItsGridComesWithItsWaveform() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: 8)
        let model = WaveformViewModel()
        model.beatAnalyzer = analyzer
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ model.waveformData?.beatGrid != nil }, "the grid never arrived")
        XCTAssertEqual(model.waveformData?.beatGrid?.bpm, 120)
        XCTAssertNotNil(model.waveformData?.detail, "the grid follows the levels")
        XCTAssertEqual(analyzer.calls, 1)
        guard case .grid(let cached) = WaveformCache.loadBeatGrid(for: sourceURL) else {
            return XCTFail("the grid was not saved")
        }
        XCTAssertEqual(cached.times, model.waveformData?.beatGrid?.times)

        // The same track from another file a moment later keeps its grid.
        let grid = model.waveformData?.beatGrid
        let otherAudio = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: otherAudio)
        defer { AudioUtils.clearPCMCache(for: otherAudio) }
        model.loadWaveform(from: otherAudio, cacheKey: sourceURL)
        XCTAssertTrue(model.waveformData?.beatGrid === grid, "shown with the cached peaks at once")

        // Loaded again, it comes from the cache.
        let again = FakeBeatAnalyzer(nil)
        let reloaded = WaveformViewModel()
        reloaded.beatAnalyzer = again
        reloaded.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ reloaded.waveformData?.beatGrid != nil }, "the cached grid never arrived")
        XCTAssertEqual(again.calls, 0)

        reloaded.clear()
        XCTAssertNil(reloaded.waveformData)
        reloaded.loadWaveform(from: audioURL, cacheKey: sourceURL)
        XCTAssertNil(reloaded.waveformData?.beatGrid, "a cleared deck reads the grid again")
        try await waitUntil({ reloaded.waveformData?.beatGrid != nil }, "the cached grid never came back")
    }

    func testAudioWithoutBeatsIsRememberedAndNotAnalyzedAgain() async throws {
        AudioUtils.putCachedPCM(sine(seconds: 8), for: audioURL)
        let analyzer = FakeBeatAnalyzer.steady(bpm: 60, seconds: 8)
        let model = WaveformViewModel()
        model.beatAnalyzer = analyzer
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil(isAnalyzed, "nothing was saved")
        guard case .noRhythm = WaveformCache.loadBeatGrid(for: sourceURL) else { return XCTFail("a grid for a tone") }
        XCTAssertEqual(analyzer.calls, 0)
        XCTAssertNil(model.waveformData?.beatGrid)
    }

    func testAFailedAnalysisIsTriedAgainNextTime() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let failing = FakeBeatAnalyzer(nil)
        let model = WaveformViewModel()
        model.beatAnalyzer = failing
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ failing.calls == 1 && !model.isLoading }, "the analysis never ran")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(isAnalyzed(), "a failure is not saved")

        let working = FakeBeatAnalyzer.steady(bpm: 120, seconds: 8)
        model.beatAnalyzer = working
        model.clear()
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ model.waveformData?.beatGrid != nil }, "the second try never arrived")
    }

    func testEjectingOrReplacingTheTrackDuringItsAnalysisShowsAndSavesNothing() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let gated = GatedBeatAnalyzer(bpm: 120, seconds: 8)
        let model = WaveformViewModel()
        model.beatAnalyzer = gated
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ gated.calls == 1 }, "the analysis never started")

        // Ejected while it runs: the analysis stops and is tried again on the next load.
        model.clear()
        gated.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(model.waveformData?.beatGrid)
        XCTAssertFalse(isAnalyzed(), "a cancelled analysis is not saved")

        // Replaced by another track while it runs: the new one never gets the first one's grid.
        let held = GatedBeatAnalyzer(bpm: 120, seconds: 8)
        model.beatAnalyzer = held
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ held.calls == 1 }, "the second analysis never started")
        let otherSource = FileManager.default.temporaryDirectory
            .appendingPathComponent("beat-grid-cache-\(UUID().uuidString).wav")
        let otherAudio = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        AudioUtils.putCachedPCM(sine(seconds: 8), for: otherAudio)
        defer {
            AudioUtils.clearPCMCache(for: otherAudio)
            WaveformCache.clearHotCueSessionForTesting(for: otherSource)
            Self.removeCacheFiles(of: otherSource)
        }
        model.loadWaveform(from: otherAudio, cacheKey: otherSource)
        held.open()
        try await waitUntil({ !model.isLoading }, "the second track never loaded")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(model.waveformData?.beatGrid)
        XCTAssertFalse(isAnalyzed(), "the replaced track's analysis was cancelled")
    }

    func testWithoutAnAnalyzerThereIsNoGrid() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let model = WaveformViewModel()
        XCTAssertNil(model.beatAnalyzer, "tests and systems before macOS 27 have none")
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ model.waveformData?.detail != nil && !model.isLoading }, "the levels never arrived")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(model.waveformData?.beatGrid)
        XCTAssertFalse(isAnalyzed())
    }
}
