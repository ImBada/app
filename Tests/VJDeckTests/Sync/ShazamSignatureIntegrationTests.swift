import ShazamKit
import XCTest

final class ShazamSignatureIntegrationTests: XCTestCase {
    func testCustomCatalogLocatesQueryAndRejectsUnrelatedAudio() async throws {
        let reference = makeReference(seconds: 15, seed: 0x1234_5678_9ABC_DEF0)
        let queryStart = 5.0
        let queryFrames = Int(2 * ShazamSignatureBuilder.sampleRate)
        let startFrame = Int(queryStart * ShazamSignatureBuilder.sampleRate)
        let query = Array(reference[startFrame..<(startFrame + queryFrames)])

        let catalog = SHCustomCatalog()
        try catalog.addReferenceSignature(
            ShazamSignatureBuilder.makeSignature(from: reference),
            representing: [SHMediaItem(properties: [.title: "integration-reference"])]
        )
        let session = SHSession(catalog: catalog)

        let matchResult = await session.result(
            from: try ShazamSignatureBuilder.makeSignature(from: query)
        )
        guard case .match(let match) = matchResult,
              let item = match.mediaItems.first else {
            return XCTFail("Expected Shazam custom-catalog match")
        }
        XCTAssertEqual(item.matchOffset, queryStart, accuracy: 0.02)
        XCTAssertGreaterThanOrEqual(item.confidence, 0.9)

        let unrelated = makeReference(seconds: 2, seed: 0xCAFE_BABE_0123_4567)
        let unrelatedResult = await session.result(
            from: try ShazamSignatureBuilder.makeSignature(from: unrelated)
        )
        guard case .noMatch = unrelatedResult else {
            return XCTFail("Unrelated audio must not match the custom catalog")
        }
    }

    func testRateCompensationRecoversVarispeedQuery() async throws {
        let reference = makeReference(seconds: 15, seed: 0x1234_5678_9ABC_DEF0)
        let queryStart = 5.0
        let playbackRate = 1.08
        let queryFrames = Int(2 * ShazamSignatureBuilder.sampleRate)
        let startFrame = Double(queryStart * ShazamSignatureBuilder.sampleRate)
        var varispeedQuery = [Float](repeating: 0, count: queryFrames)

        for index in varispeedQuery.indices {
            let position = startFrame + Double(index) * playbackRate
            let lowerIndex = Int(position)
            let fraction = Float(position - Double(lowerIndex))
            varispeedQuery[index] = reference[lowerIndex]
                + (reference[lowerIndex + 1] - reference[lowerIndex]) * fraction
        }

        let compensated = try XCTUnwrap(
            ShazamSignatureBuilder.compensatingPlaybackRate(
                playbackRate,
                in: varispeedQuery
            )
        )
        let catalog = SHCustomCatalog()
        try catalog.addReferenceSignature(
            ShazamSignatureBuilder.makeSignature(from: reference),
            representing: [SHMediaItem(properties: [.title: "rate-reference"])]
        )

        let result = await SHSession(catalog: catalog).result(
            from: try ShazamSignatureBuilder.makeSignature(from: compensated)
        )
        guard case .match(let match) = result,
              let item = match.mediaItems.first else {
            return XCTFail("Expected compensated varispeed query to match")
        }
        XCTAssertEqual(item.matchOffset, queryStart, accuracy: 0.03)
        XCTAssertGreaterThanOrEqual(item.confidence, 0.9)
    }

    func testLocalRefinerFindsRateCompensatedOffsetWithinNarrowRange() throws {
        let reference = makeReference(seconds: 15, seed: 0x1234_5678_9ABC_DEF0)
        let queryStart = 5.0
        let playbackRate = 1.05
        let queryFrames = Int(
            LocalAudioSyncRefiner.querySeconds * ShazamSignatureBuilder.sampleRate
        )
        let startFrame = Double(queryStart * ShazamSignatureBuilder.sampleRate)
        var query = [Float](repeating: 0, count: queryFrames)
        for index in query.indices {
            let position = startFrame + Double(index) * playbackRate
            let lowerIndex = Int(position)
            let fraction = Float(position - Double(lowerIndex))
            query[index] = reference[lowerIndex]
                + (reference[lowerIndex + 1] - reference[lowerIndex]) * fraction
        }

        let refiner = LocalAudioSyncRefiner(referenceSamples: reference)
        let match = try XCTUnwrap(
            refiner.refine(
                querySamples: query,
                expectedStartPosition: queryStart + 0.15,
                playbackRate: playbackRate
            )
        )
        XCTAssertEqual(match.referenceStartPosition, queryStart, accuracy: 0.03)
        XCTAssertEqual(match.residual, -0.15, accuracy: 0.03)
        XCTAssertGreaterThanOrEqual(match.confidence, 0.55)
        XCTAssertEqual(match.playbackMode, .varispeed)
    }

    func testLocalRefinerRejectsAudioOutsideNarrowSearchRange() {
        let reference = makeReference(seconds: 15, seed: 0x1234_5678_9ABC_DEF0)
        let startFrame = Int(5 * ShazamSignatureBuilder.sampleRate)
        let queryFrames = Int(
            LocalAudioSyncRefiner.querySeconds * ShazamSignatureBuilder.sampleRate
        )
        let query = Array(reference[startFrame..<(startFrame + queryFrames)])
        let refiner = LocalAudioSyncRefiner(referenceSamples: reference)

        XCTAssertNil(
            refiner.refine(
                querySamples: query,
                expectedStartPosition: 7,
                playbackRate: 1
            )
        )
    }

    func testProgressiveTempoHypothesesFindContinuousMasterTempoRates() throws {
        let reference = makeReference(seconds: 15, seed: 0x1234_5678_9ABC_DEF0)
        let captureStart = 4.0
        let matcher = TempoInvariantAudioMatcher(referenceSamples: reference)
        let playbackRates = [0.90, 0.91, 0.947, 0.983, 1.0, 1.017, 1.047, 1.09, 1.10]
        var fastAcquisitionCount = 0
        for playbackRate in playbackRates {
            var tracker = ProgressiveTempoHypothesisTracker()
            var confirmed: (
                match: TempoInvariantAudioMatch,
                start: Double,
                elapsed: Double
            )?
            let windows: [(start: Double, duration: Double)] = [
                (0, 1.25), (0, 1.5), (0, 1.75), (0, 2.0),
                (0.25, 2.0), (0.5, 2.0), (0.75, 2.0),
            ]
            for window in windows {
                let captured = try XCTUnwrap(
                    makeMasterTempoCapture(
                        reference: reference,
                        startPosition: captureStart + window.start * playbackRate,
                        outputSeconds: window.duration,
                        playbackRate: playbackRate
                    )
                )
                let candidates = matcher.hypotheses(querySamples: captured)
                if let match = tracker.ingest(
                    candidates,
                    queryStartHostTime: window.start,
                    queryDuration: window.duration
                ) {
                    confirmed = (match, window.start, window.start + window.duration)
                    break
                }
            }
            let result = try XCTUnwrap(
                confirmed,
                "Expected a stable tempo-invariant match at \(playbackRate)x"
            )
            XCTAssertEqual(
                result.match.referenceStartPosition,
                captureStart + result.start * playbackRate,
                accuracy: 0.15,
                "Incorrect source offset at \(playbackRate)x"
            )
            XCTAssertEqual(result.match.playbackRate, playbackRate, accuracy: 0.021)
            XCTAssertLessThanOrEqual(result.elapsed, 2.75)
            if result.elapsed < 2.25 {
                fastAcquisitionCount += 1
            }
        }
        XCTAssertGreaterThanOrEqual(fastAcquisitionCount, 4)
    }

    func testProgressiveTempoTrackerRequiresAConsistentPath() {
        var tracker = ProgressiveTempoHypothesisTracker()
        let falseCandidate = TempoInvariantAudioMatch(
            referenceStartPosition: 0,
            playbackRate: 1.1,
            confidence: 0.8
        )
        let firstCorrectCandidate = TempoInvariantAudioMatch(
            referenceStartPosition: 4.2,
            playbackRate: 1.09,
            confidence: 0.8
        )
        let secondCorrectCandidate = TempoInvariantAudioMatch(
            referenceStartPosition: 4.475,
            playbackRate: 1.1,
            confidence: 0.8
        )

        XCTAssertNil(
            tracker.ingest(
                [falseCandidate, firstCorrectCandidate],
                queryStartHostTime: 0,
                queryDuration: 1.25
            )
        )
        XCTAssertNil(
            tracker.ingest(
                [
                    TempoInvariantAudioMatch(
                        referenceStartPosition: 5,
                        playbackRate: 0.9,
                        confidence: 0.82
                    ),
                    secondCorrectCandidate,
                ],
                queryStartHostTime: 0.25,
                queryDuration: 1.5
            )
        )
        let confirmed = tracker.ingest(
            [
                TempoInvariantAudioMatch(
                    referenceStartPosition: 4.75,
                    playbackRate: 1.1,
                    confidence: 0.8
                ),
            ],
            queryStartHostTime: 0.5,
            queryDuration: 1.75
        )

        XCTAssertEqual(confirmed?.referenceStartPosition ?? 0, 4.75, accuracy: 0.001)
        XCTAssertEqual(confirmed?.playbackRate ?? 0, 1.1, accuracy: 0.001)
    }

    func testProgressiveTempoTrackerWaitsForLateStrongerCandidate() {
        var tracker = ProgressiveTempoHypothesisTracker()
        let earlyFalse = TempoInvariantAudioMatch(
            referenceStartPosition: 1,
            playbackRate: 1.0,
            confidence: 0.70
        )

        XCTAssertNil(
            tracker.ingest(
                [earlyFalse],
                queryStartHostTime: 0,
                queryDuration: 1.25
            )
        )
        XCTAssertNil(
            tracker.ingest(
                [
                    TempoInvariantAudioMatch(
                        referenceStartPosition: 1,
                        playbackRate: 1.0,
                        confidence: 0.65
                    ),
                    TempoInvariantAudioMatch(
                        referenceStartPosition: 8,
                        playbackRate: 1.04,
                        confidence: 0.95
                    ),
                ],
                queryStartHostTime: 0,
                queryDuration: 1.5
            )
        )

        let confirmed = tracker.ingest(
            [
                TempoInvariantAudioMatch(
                    referenceStartPosition: 1,
                    playbackRate: 1.0,
                    confidence: 0.60
                ),
                TempoInvariantAudioMatch(
                    referenceStartPosition: 8,
                    playbackRate: 1.04,
                    confidence: 0.94
                ),
            ],
            queryStartHostTime: 0,
            queryDuration: 1.75
        )

        XCTAssertEqual(confirmed?.referenceStartPosition ?? 0, 8, accuracy: 0.001)
        XCTAssertEqual(confirmed?.playbackRate ?? 0, 1.04, accuracy: 0.001)
    }

    func testProgressiveTempoTrackerRejectsLateNearTie() {
        var tracker = ProgressiveTempoHypothesisTracker()
        let established = TempoInvariantAudioMatch(
            referenceStartPosition: 1,
            playbackRate: 1.0,
            confidence: 0.80
        )
        let earlyCompetitor = TempoInvariantAudioMatch(
            referenceStartPosition: 3,
            playbackRate: 1.0,
            confidence: 0.79
        )

        XCTAssertNil(
            tracker.ingest(
                [established, earlyCompetitor],
                queryStartHostTime: 0,
                queryDuration: 1.25
            )
        )
        XCTAssertNil(
            tracker.ingest(
                [established, earlyCompetitor],
                queryStartHostTime: 0,
                queryDuration: 1.5
            )
        )
        XCTAssertNil(
            tracker.ingest(
                [
                    established,
                    TempoInvariantAudioMatch(
                        referenceStartPosition: 8,
                        playbackRate: 1.0,
                        confidence: 0.795
                    ),
                ],
                queryStartHostTime: 0,
                queryDuration: 1.75
            ),
            "A persistence bonus must not override a current near-tie"
        )
    }

    func testTempoInvariantMatcherDoesNotLockOntoUnrelatedAudio() {
        let reference = makeReference(seconds: 15, seed: 0x1234_5678_9ABC_DEF0)
        let unrelated = makeUnrelatedReference(seconds: 3)
        let matcher = TempoInvariantAudioMatcher(referenceSamples: reference)
        var tracker = ProgressiveTempoHypothesisTracker()

        for duration in [1.25, 1.5, 1.75, 2.0] {
            let frameCount = Int(duration * ShazamSignatureBuilder.sampleRate)
            let query = Array(unrelated.prefix(frameCount))
            XCTAssertNil(
                tracker.ingest(
                    matcher.hypotheses(querySamples: query),
                    queryStartHostTime: 0,
                    queryDuration: duration
                ),
                "Unrelated audio produced a stable fallback lock"
            )
        }
    }

    func testTempoInvariantMatcherDoesNotLockOntoRepeatedSections() {
        let repeatedSection = makeReference(seconds: 6, seed: 0x1234_5678_9ABC_DEF0)
        let reference = repeatedSection + repeatedSection
        let matcher = TempoInvariantAudioMatcher(referenceSamples: reference)
        let sectionOffset = Int(1 * ShazamSignatureBuilder.sampleRate)
        var tracker = ProgressiveTempoHypothesisTracker()

        for duration in [1.25, 1.5, 1.75, 2.0] {
            let frameCount = Int(duration * ShazamSignatureBuilder.sampleRate)
            let query = Array(reference[sectionOffset..<(sectionOffset + frameCount)])
            XCTAssertNil(
                tracker.ingest(
                    matcher.hypotheses(querySamples: query),
                    queryStartHostTime: 0,
                    queryDuration: duration
                ),
                "Repeated sections must remain ambiguous"
            )
        }
    }

    func testMasterTempoLocalTrackingUsesCoarseRateThenRecoversExactMovement() throws {
        let reference = makeReference(seconds: 15, seed: 0x1234_5678_9ABC_DEF0)
        let playbackRate = 1.047
        let anchorRate = 1.04
        let captureStart = 4.0
        let captured = try XCTUnwrap(
            makeMasterTempoCapture(
                reference: reference,
                startPosition: captureStart,
                outputSeconds: 3,
                playbackRate: playbackRate
            )
        )
        let oneSecondFrames = Int(ShazamSignatureBuilder.sampleRate)

        let refiner = LocalAudioSyncRefiner(referenceSamples: reference)
        let firstLocalMatch = try XCTUnwrap(
            refiner.refine(
                querySamples: Array(captured[oneSecondFrames..<(2 * oneSecondFrames)]),
                expectedStartPosition: captureStart + playbackRate + 0.1,
                playbackRate: anchorRate,
                precedingSamples: Array(captured.prefix(oneSecondFrames)),
                playbackMode: .unknown
            )
        )
        let secondLocalMatch = try XCTUnwrap(
            refiner.refine(
                querySamples: Array(captured.suffix(oneSecondFrames)),
                expectedStartPosition: captureStart + 2 * playbackRate + 0.1,
                playbackRate: anchorRate,
                precedingSamples: Array(captured.dropLast(oneSecondFrames)),
                playbackMode: .unknown
            )
        )
        XCTAssertEqual(
            firstLocalMatch.referenceStartPosition,
            captureStart + playbackRate,
            accuracy: 0.12
        )
        XCTAssertEqual(
            secondLocalMatch.referenceStartPosition - firstLocalMatch.referenceStartPosition,
            playbackRate,
            accuracy: 0.05
        )
        XCTAssertNotEqual(firstLocalMatch.playbackMode, .varispeed)
        XCTAssertNotEqual(secondLocalMatch.playbackMode, .varispeed)
    }

    private func makeReference(seconds: Double, seed: UInt64) -> [Float] {
        let sampleRate = ShazamSignatureBuilder.sampleRate
        let count = Int(seconds * sampleRate)
        var randomState = seed
        var filteredNoise: Float = 0
        var result = [Float](repeating: 0, count: count)

        for index in result.indices {
            randomState = randomState &* 6_364_136_223_846_793_005 &+ 1
            let random = Float((randomState >> 40) & 0xFF_FFFF) / Float(0xFF_FFFF) * 2 - 1
            filteredNoise = 0.9 * filteredNoise + 0.1 * random

            let time = Double(index) / sampleRate
            let beatPhase = time.truncatingRemainder(dividingBy: 0.43)
            let transient = beatPhase < 0.04 ? Float(exp(-beatPhase * 90)) : 0
            result[index] = 0.35 * filteredNoise
                + 0.25 * Float(sin(2 * .pi * (170 + 2.1 * time) * time))
                + 0.18 * Float(sin(2 * .pi * (510 + 5.3 * sin(time * 0.7)) * time))
                + transient * (0.6 * random + 0.2 * Float(sin(2 * .pi * 850 * time)))
        }
        return result
    }

    private func makeUnrelatedReference(seconds: Double) -> [Float] {
        let sampleRate = ShazamSignatureBuilder.sampleRate
        let count = Int(seconds * sampleRate)
        var result = [Float](repeating: 0, count: count)
        for index in result.indices {
            let time = Double(index) / sampleRate
            let beatPhase = time.truncatingRemainder(dividingBy: 0.43)
            let transient = beatPhase < 0.04 ? Float(exp(-beatPhase * 90)) : 0
            result[index] = 0.45 * Float(sin(2 * .pi * (275 + 8 * sin(time)) * time))
                + 0.25 * Float(sin(2 * .pi * 730 * time))
                + 0.3 * transient
        }
        return result
    }

    private func makeMasterTempoCapture(
        reference: [Float],
        startPosition: Double,
        outputSeconds: Double,
        playbackRate: Double
    ) -> [Float]? {
        guard let context = SignalsmithStretchCreate(
            1,
            ShazamSignatureBuilder.sampleRate,
            false
        ) else { return nil }
        defer { SignalsmithStretchDestroy(context) }

        let sampleRate = ShazamSignatureBuilder.sampleRate
        let outputCount = Int((outputSeconds * sampleRate).rounded())
        let inputCount = Int((Double(outputCount) * playbackRate).rounded())
        let startFrame = Int((startPosition * sampleRate).rounded())
        guard startFrame >= 0, startFrame + inputCount <= reference.count else { return nil }

        let preRollCount = Int(SignalsmithStretchInputLatency(context))
            + Int((playbackRate * Double(SignalsmithStretchOutputLatency(context))).rounded(.up))
        if preRollCount > 0 {
            var preRoll = [Float](repeating: 0, count: preRollCount)
            let availableHistory = min(preRollCount, startFrame)
            if availableHistory > 0 {
                preRoll.replaceSubrange(
                    (preRollCount - availableHistory)..<preRollCount,
                    with: reference[(startFrame - availableHistory)..<startFrame]
                )
            }
            preRoll.withUnsafeBufferPointer {
                SignalsmithStretchOutputSeekMono(context, $0.baseAddress, Int32(preRollCount))
            }
        }

        let input = Array(reference[startFrame..<(startFrame + inputCount)])
        var output = [Float](repeating: 0, count: outputCount)
        input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                SignalsmithStretchProcessMono(
                    context,
                    source.baseAddress,
                    Int32(inputCount),
                    destination.baseAddress,
                    Int32(outputCount)
                )
            }
        }
        return output
    }
}
