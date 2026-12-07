import ShazamKit
import XCTest

final class AudioSyncClockTrackerTests: XCTestCase {
    func testFirstObservationDoesNotTreatPitchSkewAsPlaybackRate() {
        var tracker = AudioSyncClockTracker()

        let update = tracker.ingest(
            result(position: 42, frequencySkew: 0.02, hostTime: 100)
        )

        guard case .estimate(let estimate) = update else {
            return XCTFail("Expected initial lock")
        }
        XCTAssertEqual(estimate.referencePosition, 42, accuracy: 0.0001)
        XCTAssertEqual(estimate.referenceRate, 1.0, accuracy: 0.0001)
        XCTAssertEqual(estimate.position(at: 101), 43.0, accuracy: 0.0001)
        XCTAssertFalse(estimate.confirmedJump)
        XCTAssertEqual(estimate.playbackMode, .unknown)
    }

    func testCoarseRateHintSeedsAcquisitionThenConvergesToMasterTempoRate() {
        var tracker = AudioSyncClockTracker()
        let actualRate = 1.047

        let first = tracker.ingest(
            result(
                position: 10,
                hostTime: 100,
                playbackRateHint: 1.04
            )
        )
        guard case .estimate(let initialEstimate) = first else {
            return XCTFail("Expected initial Master Tempo lock")
        }
        XCTAssertEqual(initialEstimate.referenceRate, 1.04, accuracy: 0.0001)
        XCTAssertEqual(initialEstimate.playbackMode, .unknown)

        var latest = initialEstimate
        for step in 1...4 {
            let update = tracker.ingest(
                result(
                    position: 10 + Double(step) * actualRate,
                    hostTime: 100 + Double(step),
                    playbackRateHint: 1.04
                )
            )
            if case .estimate(let estimate) = update {
                latest = estimate
            }
        }

        XCTAssertEqual(latest.referenceRate, actualRate, accuracy: 0.001)
        XCTAssertEqual(latest.playbackMode, .masterTempo)
    }

    func testFrequencySkewAcceleratesConfirmedVarispeedTracking() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(
            result(position: 10, frequencySkew: 0.02, hostTime: 100)
        )

        var latest: AudioSyncClockEstimate?
        for step in 1...3 {
            let update = tracker.ingest(
                result(
                    position: 10 + Double(step) * 1.02,
                    frequencySkew: 0.02,
                    hostTime: 100 + Double(step)
                )
            )
            if case .estimate(let estimate) = update {
                latest = estimate
            }
        }

        XCTAssertEqual(latest?.referenceRate ?? 0, 1.02, accuracy: 0.002)
        XCTAssertEqual(latest?.playbackMode, .varispeed)
    }

    func testSecondConsistentVarispeedAnchorProvidesEarlyRateHint() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(
            result(position: 10, frequencySkew: 0.05, hostTime: 100)
        )

        let update = tracker.ingest(
            result(position: 10.525, frequencySkew: 0.05, hostTime: 100.5)
        )
        guard case .estimate(let estimate) = update else {
            return XCTFail("Expected early varispeed estimate")
        }
        XCTAssertGreaterThan(estimate.referenceRate, 1.03)
        XCTAssertLessThanOrEqual(estimate.referenceRate, 1.05)
    }

    func testPitchOnlyKeyShiftDoesNotChangeTrackedTempo() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(
            result(
                position: 10,
                frequencySkew: 0.02,
                hostTime: 100
            )
        )

        var latest: AudioSyncClockEstimate?
        for step in 1...4 {
            let update = tracker.ingest(
                result(
                    position: 10 + Double(step),
                    frequencySkew: 0.02,
                    hostTime: 100 + Double(step)
                )
            )
            if case .estimate(let estimate) = update {
                latest = estimate
            }
        }

        XCTAssertEqual(latest?.referenceRate ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(latest?.playbackMode, .unknown)
    }

    func testChangingLatencyDoesNotContaminateRateEstimate() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(result(position: 10, hostTime: 100))
        _ = tracker.ingest(result(position: 11, hostTime: 101))

        let update = tracker.ingest(
            result(position: 12, hostTime: 102, latencyCompensation: 0.05)
        )

        guard case .estimate(let estimate) = update else {
            return XCTFail("Expected rate estimate")
        }
        XCTAssertEqual(estimate.referenceRate, 1.0, accuracy: 0.001)
    }

    func testSingleAnchorOutlierDoesNotBiasRateRegression() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(result(position: 10, hostTime: 100))
        _ = tracker.ingest(result(position: 11, hostTime: 101))
        _ = tracker.ingest(result(position: 12.4, hostTime: 102))

        let recovered = tracker.ingest(result(position: 13, hostTime: 103))
        guard case .estimate(let estimate) = recovered else {
            return XCTFail("Expected robust rate estimate")
        }
        XCTAssertEqual(estimate.referenceRate, 1.0, accuracy: 0.001)
    }

    func testPositionSlopeFindsPitchPreservingTempoChange() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(result(position: 10, hostTime: 100))

        var latest: AudioSyncClockEstimate?
        for step in 1...6 {
            let update = tracker.ingest(
                result(
                    position: 10 + Double(step) * 1.02,
                    hostTime: 100 + Double(step)
                )
            )
            if case .estimate(let estimate) = update {
                latest = estimate
            }
        }

        XCTAssertNotNil(latest)
        XCTAssertEqual(latest?.referenceRate ?? 0, 1.02, accuracy: 0.001)
        XCTAssertEqual(latest?.playbackMode, .masterTempo)
    }

    func testMasterTempoRateTracksAContinuousSpeedChange() {
        var tracker = AudioSyncClockTracker()
        var position = 10.0
        var hostTime = 100.0
        _ = tracker.ingest(result(position: position, hostTime: hostTime))

        for _ in 0..<4 {
            position += 1.02
            hostTime += 1
            _ = tracker.ingest(result(position: position, hostTime: hostTime))
        }

        var latest: AudioSyncClockEstimate?
        for _ in 0..<7 {
            position += 1.07
            hostTime += 1
            let update = tracker.ingest(result(position: position, hostTime: hostTime))
            if case .estimate(let estimate) = update {
                latest = estimate
            }
        }

        XCTAssertEqual(latest?.referenceRate ?? 0, 1.07, accuracy: 0.003)
        XCTAssertEqual(latest?.playbackMode, .masterTempo)
        XCTAssertFalse(latest?.confirmedJump ?? true)
    }

    func testLargeJumpRequiresTwoConsistentObservations() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(result(position: 10, hostTime: 100))
        _ = tracker.ingest(result(position: 11, hostTime: 101))

        XCTAssertEqual(
            tracker.ingest(result(position: 50, hostTime: 102)),
            .awaitingJumpConfirmation
        )

        let confirmed = tracker.ingest(result(position: 51, hostTime: 103))
        guard case .estimate(let estimate) = confirmed else {
            return XCTFail("Expected confirmed jump")
        }
        XCTAssertTrue(estimate.confirmedJump)
        XCTAssertEqual(estimate.referencePosition, 51, accuracy: 0.0001)
    }

    func testConsistentLowerConfidenceObservationCanMaintainLock() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(result(position: 10, hostTime: 100))

        let update = tracker.ingest(result(position: 11, confidence: 0.5, hostTime: 101))
        guard case .estimate(let estimate) = update else {
            return XCTFail("Expected consistent lower-confidence estimate")
        }
        XCTAssertEqual(estimate.referencePosition, 11, accuracy: 0.0001)
    }

    func testInconsistentLowerConfidenceObservationIsRejected() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(result(position: 10, hostTime: 100))

        XCTAssertEqual(
            tracker.ingest(result(position: 12, confidence: 0.5, hostTime: 101)),
            .rejected
        )
    }

    func testLowConfidenceObservationIsRejected() {
        var tracker = AudioSyncClockTracker()

        let update = tracker.ingest(
            result(position: 10, confidence: 0.4, hostTime: 100)
        )

        XCTAssertEqual(update, .rejected)
        XCTAssertFalse(tracker.isLocked)
    }

    func testSingleOutlierDoesNotReplaceLockedClock() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(result(position: 10, hostTime: 100))
        _ = tracker.ingest(result(position: 11, hostTime: 101))
        _ = tracker.ingest(result(position: 50, hostTime: 102))

        let recovered = tracker.ingest(result(position: 13, hostTime: 103))
        guard case .estimate(let estimate) = recovered else {
            return XCTFail("Expected recovery from one outlier")
        }
        XCTAssertFalse(estimate.confirmedJump)
        XCTAssertLessThan(abs(estimate.referencePosition - 13), 0.05)
    }

    func testReacquisitionAfterLongGapRequiresConfirmation() {
        var tracker = AudioSyncClockTracker()
        _ = tracker.ingest(result(position: 10, hostTime: 100))

        XCTAssertEqual(
            tracker.ingest(result(position: 30, hostTime: 110)),
            .awaitingJumpConfirmation
        )

        let confirmed = tracker.ingest(result(position: 31, hostTime: 111))
        guard case .estimate(let estimate) = confirmed else {
            return XCTFail("Expected confirmed reacquisition")
        }
        XCTAssertTrue(estimate.confirmedJump)
    }

    private func result(
        position: Double,
        confidence: Double = 1,
        frequencySkew: Double = 0,
        hostTime: Double,
        rateAnchorPosition: Double? = nil,
        rateAnchorHostTime: Double? = nil,
        latencyCompensation: Double = 0,
        playbackRateHint: Double? = nil,
        playbackModeHint: AudioSyncPlaybackMode = .unknown
    ) -> SyncResult {
        SyncResult(
            confidence: confidence,
            frequencySkew: frequencySkew,
            observationHostTime: hostTime,
            rateAnchorPosition: rateAnchorPosition ?? position,
            rateAnchorHostTime: rateAnchorHostTime ?? hostTime,
            latencyCompensation: latencyCompensation,
            playbackRateHint: playbackRateHint,
            playbackModeHint: playbackModeHint
        )
    }
}
