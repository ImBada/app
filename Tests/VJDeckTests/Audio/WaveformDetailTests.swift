import CryptoKit
import XCTest

final class WaveformDetailTests: XCTestCase {
    private func tone(_ frequency: Double, amplitude: Float = 0.5, seconds: Double = 2) -> [Float] {
        let count = Int(seconds * 44_100)
        return (0..<count).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / 44_100)) }
    }

    private func detail(_ samples: [Float]) throws -> WaveformDetail {
        try XCTUnwrap(WaveformExtractor().generateDetail(from: samples, duration: Double(samples.count) / 44_100))
    }

    func testLevelsHaveAFixedHopAndAQuarterOfTheBinsEach() throws {
        let detail = try detail(tone(1_000, seconds: 10))
        XCTAssertEqual(detail.levels.map(\.count), [1_723, 431, 108, 27], "441000 samples over a 256-sample hop")
        XCTAssertEqual(detail.levels.map(\.offset), [0, 1_723, 2_154, 2_262])
        XCTAssertEqual(detail.levels[0].binDuration, 256.0 / 44_100)
        XCTAssertEqual(detail.levels[3].binDuration, 256.0 * 64 / 44_100)
        XCTAssertEqual(detail.bins.count, 2_289)
        XCTAssertEqual(detail.duration, 10)
        XCTAssertTrue(detail.hasRMS)
    }

    func testBinsHoldThePeakAndRMS() throws {
        let detail = try detail(tone(1_000, amplitude: 0.5))
        let bin = detail.bins[100]
        XCTAssertEqual(Float(Float16(bitPattern: bin.peak)), 0.5, accuracy: 0.002)
        XCTAssertEqual(Float(Float16(bitPattern: bin.rms)), 0.5 / Float(2).squareRoot(), accuracy: 0.003)
        XCTAssertEqual(detail.peak, 0.5, accuracy: 0.001)
    }

    func testCoarserLevelsKeepTheLoudestPeakAndAverageThePower() throws {
        var samples = [Float](repeating: 0, count: 256 * 8)
        samples[256 * 2 + 10] = 0.9   // in level-0 bin 2
        for i in (256 * 4)..<(256 * 5) { samples[i] = 0.4 }  // all of level-0 bin 4
        let detail = try detail(samples)
        let level1 = detail.levels[1]
        XCTAssertEqual(level1.count, 2)
        let first = detail.bins[level1.offset]
        let second = detail.bins[level1.offset + 1]
        XCTAssertEqual(Float(Float16(bitPattern: first.peak)), 0.9, accuracy: 0.001)
        XCTAssertEqual(Float(Float16(bitPattern: second.peak)), 0.4, accuracy: 0.001)
        // One of four bins at 0.4: the mean power is 0.16 / 4.
        XCTAssertEqual(Float(Float16(bitPattern: second.rms)), (0.16 / 4 as Float).squareRoot(), accuracy: 0.002)
    }

    /// A bin is shorter than a cycle of a 40 Hz tone, so its peak swings with the wave; a smooth
    /// waveform shows the tone's steady loudness instead.
    func testASmoothWaveformLeavesOutTheBassCycles() throws {
        let detail = try detail(tone(40, amplitude: 0.5))
        let steady = 50..<250
        let measured = detail.bins[steady].map { WaveformDetail.Bin.value(half: $0.peak) }
        let drawn = detail.smoothedBins()[steady].map { WaveformDetail.Bin.value(half: $0.peak) }
        XCTAssertGreaterThan(measured.max()! - measured.min()!, 0.1)
        XCTAssertLessThan(drawn.max()! - drawn.min()!, 0.05)
        XCTAssertEqual(drawn.max()!, 0.5, accuracy: 0.04)
    }

    func testASmoothWaveformStillRisesAtOnce() throws {
        var samples = [Float](repeating: 0, count: 256 * 100)
        for i in (256 * 50)..<(256 * 51) { samples[i] = 0.8 }
        let detail = try detail(samples)
        let smoothed = detail.smoothedBins()
        let drawn = smoothed[0..<100].map { WaveformDetail.Bin.value(half: $0.peak) }
        XCTAssertLessThan(drawn[47], 0.01, "nothing well before the hit")
        XCTAssertGreaterThan(drawn.max()!, 0.6)
        XCTAssertTrue((50...51).contains(drawn.firstIndex(of: drawn.max()!)!))
        XCTAssertLessThan(drawn[99], 0.01, "and it falls back to silence")
        XCTAssertEqual(smoothed.count, detail.bins.count)
        // The RMS is drawn over the peaks and stays inside them, before the hit too.
        for bin in smoothed {
            XCTAssertLessThanOrEqual(WaveformDetail.Bin.value(half: bin.rms),
                                     WaveformDetail.Bin.value(half: bin.peak) + 0.001)
        }
        // Coarser levels are merged from the smoothed one.
        let coarse = detail.levels[1]
        XCTAssertEqual(smoothed[coarse.offset + 12].peak, smoothed[48..<52].map(\.peak).max())
    }

    /// A peak held after the sound stops keeps a color, instead of the gray of a peak with no band.
    func testASmoothWaveformKeepsItsColorWhereTheSoundStops() throws {
        let detail = try detail(tone(100, amplitude: 0.8, seconds: 0.5) + [Float](repeating: 0, count: 22_050))
        let smoothed = detail.smoothedBins()
        func gray(_ bins: ArraySlice<WaveformDetail.Bin>) -> Int {
            bins.filter { WaveformDetail.Bin.value(half: $0.peak) > 0.011 && max($0.low, $0.mid, $0.high) == 0 }.count
        }
        for level in detail.levels {
            XCTAssertEqual(gray(smoothed[level.offset..<level.offset + level.count]), 0)
        }
        XCTAssertEqual(smoothed[detail.levels[0].count - 1].low, 0, "silence itself has none")
    }

    /// A lossy file leaves a little noise after a cut; the held peak keeps the music's color.
    func testASmoothWaveformDoesNotTakeTheColorOfNoiseAfterACut() throws {
        let detail = try detail(tone(100, amplitude: 0.8, seconds: 0.5) + tone(9_000, amplitude: 0.001, seconds: 0.5))
        let cut = Int(0.5 / WaveformDetail.baseBinDuration)
        for bin in detail.smoothedBins()[cut..<cut + 40] where WaveformDetail.Bin.value(half: bin.peak) > 0.011 {
            XCTAssertGreaterThan(bin.low, bin.high)
        }
    }

    func testHalfFloatBitsReadBack() {
        for value: Float in [0, 0x1p-24, 1e-5, 0.1, 0.5, 0.75, 1] {
            let bits = WaveformDetail.Bin.half(value)
            XCTAssertEqual(WaveformDetail.Bin.value(half: bits), Float(Float16(bitPattern: bits)))
        }
    }

    func testBandsFollowWhereTheToneIs() throws {
        for (frequency, loudest) in [(60.0, 0), (1_000.0, 1), (9_000.0, 2)] {
            let bin = try detail(tone(frequency)).bins[150]
            let levels = [bin.low, bin.mid, bin.high]
            XCTAssertEqual(levels.firstIndex(of: levels.max()!), loudest, "\(frequency) Hz: \(levels)")
        }
    }

    func testBandLevelsSpanSeventyTwoDecibels() {
        XCTAssertEqual(BandLevel.encode(meanSquare: 1), 255)
        XCTAssertEqual(BandLevel.encode(meanSquare: 0), 0)
        XCTAssertEqual(BandLevel.encode(meanSquare: 1e-9), 0, "below -72 dB")
        XCTAssertEqual(BandLevel.amplitude(255), 1, accuracy: 0.0001)
        XCTAssertEqual(BandLevel.amplitude(BandLevel.encode(meanSquare: 0.01)), 0.1, accuracy: 0.004)
    }

    func testFileRoundTripsAndRejectsOtherVersionsAndShortFiles() throws {
        let detail = try detail(tone(440, seconds: 3))
        let data = detail.encoded()
        let decoded = try XCTUnwrap(WaveformDetail.decode(data))
        XCTAssertEqual(decoded.levels, detail.levels)
        XCTAssertEqual(decoded.bins, detail.bins)
        XCTAssertEqual(decoded.duration, detail.duration)
        XCTAssertEqual(decoded.peak, detail.peak)
        XCTAssertEqual(decoded.hasRMS, detail.hasRMS)

        var otherVersion = data
        otherVersion[4] &+= 1
        XCTAssertNil(WaveformDetail.decode(otherVersion), "analyzed by another version: analyze again")
        XCTAssertNil(WaveformDetail.decode(data.dropLast()))
        XCTAssertNil(WaveformDetail.decode(Data()))

        // Level 0's bin duration follows the 28-byte header.
        var damaged = data
        withUnsafeBytes(of: Double.leastNonzeroMagnitude.bitPattern.littleEndian) { damaged.replaceSubrange(28..<36, with: $0) }
        XCTAssertNil(WaveformDetail.decode(damaged), "a bin duration the analysis never writes")
    }

    func testAWebVideosPeaksAreLevelsWithoutRMS() throws {
        let waveform = WaveformData(samples: [0.5, 1, 0.25, 0], bands: [
            FrequencyBand(low: 1, mid: 0.5, high: 0), FrequencyBand(low: 0, mid: 1, high: 0),
            FrequencyBand(low: 0, mid: 0, high: 1), FrequencyBand(low: 0, mid: 0, high: 0),
        ], sampleRate: 44_100, duration: 2)
        let detail = try XCTUnwrap(WaveformDetail(legacy: waveform))
        XCTAssertEqual(detail.levels, [WaveformDetail.Level(binDuration: 0.5, offset: 0, count: 4),
                                       WaveformDetail.Level(binDuration: 2, offset: 4, count: 1)])
        XCTAssertFalse(detail.hasRMS)
        XCTAssertEqual(detail.bins.map { Float(Float16(bitPattern: $0.peak)) }, [0.5, 1, 0.25, 0, 1])
        XCTAssertGreaterThan(detail.bins[0].low, detail.bins[0].mid)
        XCTAssertEqual(detail.bins[0].high, 0)
        XCTAssertGreaterThan(detail.bins[2].high, 0)
        XCTAssertEqual(detail.peak, 1)

        // A short clip's peaks are dense: zoomed out, a pixel reads a coarser level.
        let clip = WaveformData(samples: [Float](repeating: 0.5, count: 5000), bands: [],
                                sampleRate: 44_100, duration: 10)
        let clipDetail = try XCTUnwrap(WaveformDetail(legacy: clip))
        XCTAssertEqual(clipDetail.levelChoice(secondsPerPixel: 0.036).level, 2)
        XCTAssertEqual(clipDetail.levels.last?.count, 1)
        let widest = clipDetail.levelChoice(secondsPerPixel: 30 * 4 / 400.0)
        XCTAssertLessThanOrEqual(30 * 4 / 400.0 / clipDetail.levels[widest.level].binDuration, 16,
                                 "at the widest span a pixel still reads no more bins than the shader merges")
    }

    func testAPixelReadsTheLevelWithOneToFourBinsAndFadesIntoTheNext() throws {
        let detail = try detail(tone(440, seconds: 60))
        let bin = detail.levels[0].binDuration
        XCTAssertEqual(detail.levelChoice(secondsPerPixel: bin / 2), .init(level: 0, next: 0, blend: 0),
                       "finer than a bin a pixel: level 0, interpolated")
        XCTAssertEqual(detail.levelChoice(secondsPerPixel: bin * 2), .init(level: 0, next: 1, blend: 0))
        let nearTop = detail.levelChoice(secondsPerPixel: bin * 3.9)
        XCTAssertEqual(nearTop.level, 0)
        XCTAssertGreaterThan(nearTop.blend, 0.8)
        let next = detail.levelChoice(secondsPerPixel: bin * 4.0001)
        XCTAssertEqual(next.level, 1)
        XCTAssertEqual(next.blend, 0, accuracy: 0.001, "the fade ends where the next level starts")
        XCTAssertEqual(detail.levelChoice(secondsPerPixel: 100), .init(level: 3, next: 3, blend: 0))
        XCTAssertEqual(detail.levelChoice(secondsPerPixel: .infinity), .init(level: 3, next: 3, blend: 0))
    }

    func testZoomIsInSecondsAndAnOldBarCountCarriesOver() throws {
        let suiteName = "WaveformZoomTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 10)
        defaults.set(200, forKey: WaveformZoom.legacyDefaultsKey)
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 10, "200 bars showed about ten seconds of a 4-minute track")
        defaults.set(600, forKey: WaveformZoom.legacyDefaultsKey)
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 30)
        defaults.set(50, forKey: WaveformZoom.legacyDefaultsKey)
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 2.5)
        defaults.set(5.0, forKey: WaveformZoom.defaultsKey)
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 5, "seconds win over the old bar count")

        XCTAssertEqual(WaveformZoom.step(10, by: 1), 12)
        XCTAssertEqual(WaveformZoom.step(10, by: -1), 8)
        XCTAssertEqual(WaveformZoom.step(30, by: 1), 30)
        XCTAssertEqual(WaveformZoom.step(2, by: -1), 2)
        XCTAssertEqual(WaveformZoom.label(2.5), "2.5s")
        XCTAssertEqual(WaveformZoom.label(10), "10s")
    }

    func testThreeBandIsTheDefaultColorStyleAndAChosenStyleStays() throws {
        let suiteName = "WaveformColorStyleTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(WaveformColorStyle.stored(in: defaults), .threeBand)
        defaults.set("energy", forKey: WaveformColorStyle.defaultsKey)
        XCTAssertEqual(WaveformColorStyle.stored(in: defaults), .energy)
        defaults.set("classic", forKey: WaveformColorStyle.defaultsKey)
        XCTAssertEqual(WaveformColorStyle.stored(in: defaults), .classic)
        defaults.set("unknown", forKey: WaveformColorStyle.defaultsKey)
        XCTAssertEqual(WaveformColorStyle.stored(in: defaults), .threeBand)

        // The shader tells the styles apart by these numbers.
        XCTAssertEqual(WaveformColorStyle.energy.shaderValue, 0)
        XCTAssertEqual(WaveformColorStyle.classic.shaderValue, 1)
        XCTAssertEqual(WaveformColorStyle.threeBand.shaderValue, 2)
    }

    func testTheLeftPlayheadIsTheDefaultAndAChosenPositionStays() throws {
        let suiteName = "WaveformPlayheadPositionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(WaveformPlayheadPosition.stored(in: defaults), .left)
        defaults.set("center", forKey: WaveformPlayheadPosition.defaultsKey)
        XCTAssertEqual(WaveformPlayheadPosition.stored(in: defaults), .center)
        defaults.set("unknown", forKey: WaveformPlayheadPosition.defaultsKey)
        XCTAssertEqual(WaveformPlayheadPosition.stored(in: defaults), .left)

        XCTAssertLessThan(WaveformPlayheadPosition.left.fraction, 0.5)
        XCTAssertEqual(WaveformPlayheadPosition.center.fraction, 0.5)
    }
}

/// A cached waveform without levels, as every track cached before them has,
/// is analyzed again on load. Its cues stay.
@MainActor
final class WaveformLevelCacheTests: XCTestCase {
    private var sourceURL: URL!
    private var audioURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("waveform-level-cache-\(UUID().uuidString).wav")
        audioURL = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
    }

    override func tearDown() async throws {
        AudioUtils.clearPCMCache(for: audioURL)
        WaveformCache.clearHotCueSessionForTesting(for: sourceURL)
        // A missing source uses the filename/size key.
        let key = SHA256.hash(data: Data("\(sourceURL.lastPathComponent)|0".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
        for suffix in [".json", ".metadata.json", ".detail"] {
            try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent(key + suffix))
        }
        try await super.tearDown()
    }

    private func waitForLevels(_ model: WaveformViewModel) async throws {
        let deadline = Date().addingTimeInterval(10)
        while model.waveformData?.detail == nil || model.isLoading {
            guard Date() < deadline else { return XCTFail("the levels never arrived") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testAWaveformCachedWithoutLevelsIsAnalyzedAgainAndKeepsItsCues() async throws {
        let oldPeaks = WaveformData(samples: [0.2, 0.8], bands: [], sampleRate: 44_100, duration: 2)
        WaveformCache.saveWaveform(oldPeaks, for: sourceURL)
        WaveformCache.mutateHotCue(at: 2, mutation: .assignIfEmpty(0.5), for: sourceURL)
        WaveformCache.saveMarkers([0.25], for: sourceURL)
        XCTAssertNil(WaveformCache.loadDetail(for: sourceURL))
        let pcm = (0..<88_200).map { 0.5 * Float(sin(2 * Double.pi * 440 * Double($0) / 44_100)) }
        AudioUtils.putCachedPCM(pcm, for: audioURL)

        let model = WaveformViewModel()
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        XCTAssertEqual(model.waveformData?.samples.count, 2, "the cached peaks show at once")

        try await waitForLevels(model)
        let shown = try XCTUnwrap(model.waveformData)
        XCTAssertNotNil(shown.detail)
        XCTAssertEqual(shown.samples.count, 5_000, "the cached peaks were analyzed again")
        XCTAssertNotNil(WaveformCache.loadDetail(for: sourceURL))
        XCTAssertEqual(WaveformCache.loadHotCues(for: sourceURL)[2], 0.5)
        let entry = try XCTUnwrap(WaveformCache.loadIncludingPendingMetadata(for: sourceURL).entry)
        XCTAssertEqual(entry.markers, [0.25])
        XCTAssertEqual(entry.waveform.samples.count, 5_000)

        // The levels now come from the cache: without the audio, they still load.
        AudioUtils.clearPCMCache(for: audioURL)
        let reloaded = WaveformViewModel()
        reloaded.loadWaveform(from: audioURL, cacheKey: sourceURL)
        XCTAssertEqual(reloaded.waveformData?.detailPending, true, "the peaks at once; the strip waits for the levels")
        try await waitForLevels(reloaded)
        XCTAssertEqual(reloaded.waveformData?.detailPending, false)

        // Its audio from another file a moment later: the levels it has stay.
        let levels = try XCTUnwrap(reloaded.waveformData?.detail)
        reloaded.loadWaveform(from: audioURL.appendingPathExtension("early"), cacheKey: sourceURL)
        XCTAssertTrue(reloaded.waveformData?.detail === levels)
        XCTAssertFalse(reloaded.isLoading)
    }

    // MARK: Columns

    /// The columns stay on the same audio whatever fraction of a pixel the waveform has scrolled:
    /// it moves by their shift alone, so a peak keeps its shape.
    func testColumnsKeepTheirAudioWhileTheWaveformScrolls() {
        let secondsPerPixel = 8.0 / 1100
        let pixelsPerFrame = 1100.0 / 8 / 60
        for first in [-300.0, 0, 5_000_000] {
            for frame in 0..<120 {
                let left = first + Double(frame) * pixelsPerFrame
                let columns = WaveformColumns(leftSeconds: left * secondsPerPixel, secondsPerPixel: secondsPerPixel)
                let column = columns.start / secondsPerPixel
                XCTAssertEqual(column, column.rounded(), accuracy: 1e-6)
                XCTAssertTrue((0..<1).contains(columns.shift), "\(columns.shift)")
                // The strip's left edge is `shift` into the first column.
                XCTAssertEqual(column + columns.shift, left, accuracy: 1e-6)
                // The last pixel's farthest column, as the shader counts them, is worked out.
                let last = (Double(1100) - 1 + columns.shift + 0.5).rounded(.down) + 2
                XCTAssertLessThan(Int(last), WaveformColumns.count(width: 1100))
            }
        }
    }
}
