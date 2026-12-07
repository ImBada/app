import XCTest

final class AppSettingsTests: XCTestCase {
    func testWebVideoCachePolicyDefaultsToFiveGigabytes() {
        XCTAssertEqual(WebVideoCachePolicy.defaultLimitGB, 5)
        XCTAssertEqual(
            WebVideoCachePolicy.maximumBytes(for: 5),
            5_000_000_000
        )
        XCTAssertNil(WebVideoCachePolicy.maximumBytes(for: 0))
        XCTAssertEqual(WebVideoCachePolicy.normalizedLimitGB(3), 5)
    }

    func testTimelinePreviewCacheDefaultPreservesLegacyMultiplier() {
        XCTAssertEqual(defaultTimelinePreviewCacheMB(forFrameCacheMB: 500), 2000)
    }

    func testTimelinePreviewCacheDefaultClampsToSupportedRange() {
        XCTAssertEqual(defaultTimelinePreviewCacheMB(forFrameCacheMB: 50), 500)
        XCTAssertEqual(defaultTimelinePreviewCacheMB(forFrameCacheMB: 2000), 4000)
    }
}

final class DeckPlaybackRateTests: XCTestCase {
    private let standard = DeckPlaybackRate.Range.standard

    func testDefaultRangeIsTenPercent() {
        XCTAssertEqual(standard.percent, 10)
        XCTAssertEqual(standard.minimum, 0.9, accuracy: 0.0001)
        XCTAssertEqual(standard.maximum, 1.1, accuracy: 0.0001)
    }

    func testUnknownRangeFallsBackToDefault() {
        XCTAssertEqual(DeckPlaybackRate.Range(percent: 7), standard)
        XCTAssertEqual(DeckPlaybackRate.Range(percent: 0), standard)
    }

    func testPlaybackRateClampsToRange() {
        XCTAssertEqual(DeckPlaybackRate.clamped(0.5, in: standard), 0.9, accuracy: 0.0001)
        XCTAssertEqual(DeckPlaybackRate.clamped(1.0, in: standard), 1.0, accuracy: 0.0001)
        XCTAssertEqual(DeckPlaybackRate.clamped(1.5, in: standard), 1.1, accuracy: 0.0001)

        let wide = DeckPlaybackRate.Range(percent: 50)
        XCTAssertEqual(DeckPlaybackRate.clamped(0.3, in: wide), 0.5, accuracy: 0.0001)
        XCTAssertEqual(DeckPlaybackRate.clamped(1.4, in: wide), 1.4, accuracy: 0.0001)
    }

    func testFullRangeReachesDoubleSpeedAndStopsAtHalf() {
        let full = DeckPlaybackRate.Range(percent: 100)
        XCTAssertEqual(full.minimum, 0.5, accuracy: 0.0001)
        XCTAssertEqual(full.maximum, 2.0, accuracy: 0.0001)
        XCTAssertEqual(DeckPlaybackRate.rate(forNormalizedPosition: 0, in: full), 0.5, accuracy: 0.0001)
        XCTAssertEqual(DeckPlaybackRate.rate(forNormalizedPosition: 0.5, in: full), 1.0, accuracy: 0.0001)
        XCTAssertEqual(DeckPlaybackRate.rate(forNormalizedPosition: 0.75, in: full), 1.5, accuracy: 0.0001)
        XCTAssertEqual(DeckPlaybackRate.rate(forNormalizedPosition: 1, in: full), 2.0, accuracy: 0.0001)
    }

    func testFaderPositionsMapAcrossEveryRange() {
        for percent in DeckPlaybackRate.rangeOptions {
            let range = DeckPlaybackRate.Range(percent: percent)
            XCTAssertEqual(
                DeckPlaybackRate.rate(forNormalizedPosition: 0, in: range),
                range.minimum,
                accuracy: 0.0001
            )
            XCTAssertEqual(
                DeckPlaybackRate.rate(forNormalizedPosition: 0.5, in: range),
                1.0,
                accuracy: 0.0001
            )
            XCTAssertEqual(
                DeckPlaybackRate.rate(forNormalizedPosition: 1, in: range),
                range.maximum,
                accuracy: 0.0001
            )
        }
    }

    func testRateRoundTripsThroughNormalizedFaderPosition() {
        for percent in DeckPlaybackRate.rangeOptions {
            let range = DeckPlaybackRate.Range(percent: percent)
            for position: Float in [0, 0.1, 0.25, 0.5, 0.6, 0.75, 1] {
                let rate = DeckPlaybackRate.rate(forNormalizedPosition: position, in: range)
                XCTAssertEqual(
                    DeckPlaybackRate.normalizedPosition(for: rate, in: range),
                    position,
                    accuracy: 0.0001
                )
            }
        }
    }

    func testMIDICentreDetentPlaysAtUnity() {
        let full = DeckPlaybackRate.Range(percent: 100)
        for value: Float in [63, 64] {
            XCTAssertEqual(DeckPlaybackRate.rate(forNormalizedPosition: value / 127, in: full), 1.0)
        }
        XCTAssertGreaterThan(DeckPlaybackRate.rate(forNormalizedPosition: 65 / 127, in: full), 1.0)
        XCTAssertLessThan(DeckPlaybackRate.rate(forNormalizedPosition: 62 / 127, in: full), 1.0)
    }

    func testReachLabelShowsCutOffSlowEnd() {
        XCTAssertEqual(DeckPlaybackRate.reachLabel(for: standard), "±10%")
        XCTAssertEqual(DeckPlaybackRate.reachLabel(for: DeckPlaybackRate.Range(percent: 50)), "±50%")
        XCTAssertEqual(DeckPlaybackRate.reachLabel(for: DeckPlaybackRate.Range(percent: 100)), "+100% / −50%")
    }

    func testAutoSyncOwnsRateWhileActiveAndReleasesToBaseRate() {
        XCTAssertEqual(
            DeckPlaybackRate.resolvedRate(base: 1.10, autoSyncRate: 0.98, in: standard),
            0.98,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DeckPlaybackRate.resolvedRate(base: 1.10, autoSyncRate: nil, in: standard),
            1.10,
            accuracy: 0.0001
        )
    }
}
