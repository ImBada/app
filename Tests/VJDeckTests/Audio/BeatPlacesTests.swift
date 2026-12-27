import XCTest

/// Where the Dual Deck window's Q lands: with the beat that plays, and on beats.
final class BeatPlacesTests: XCTestCase {
    private func places(_ beats: [Double], bpm: Double) throws -> BeatPlaces {
        try XCTUnwrap(BeatPlaces(XCTUnwrap(BeatGrid(bpm: bpm, beats: beats, bars: []))))
    }

    /// 120 BPM from 1 s to 60.5 s.
    private var steady: [Double] { (0..<120).map { 1 + Double($0) * 0.5 } }
    private let anywhere = 0.0..<100

    func testAJumpKeepsThePlaceInTheBeat() throws {
        let places = try places(steady, bpm: 120)
        // 0.1 s after a beat stays so, whichever way is nearer.
        XCTAssertEqual(try XCTUnwrap(places.place(nearest: 30, inStepWith: 5.1, in: anywhere)), 30.1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(places.place(nearest: 30.4, inStepWith: 5.1, in: anywhere)), 30.6, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(places.place(nearest: 30, inStepWith: 5.4, in: anywhere)), 29.9, accuracy: 1e-9)
        for target in stride(from: 0.3, to: 70, by: 0.37) {
            let place = try XCTUnwrap(places.place(nearest: target, inStepWith: 12.345, in: -10..<100))
            XCTAssertEqual(place, target, accuracy: 0.25 + 1e-9)
            XCTAssertEqual(places.phase(at: place), places.phase(at: 12.345), accuracy: 1e-6, "\(target)")
        }
    }

    func testTheBeatGoesOnBeforeTheFirstBeatAndAfterTheLast() throws {
        let places = try places(steady, bpm: 120)
        XCTAssertEqual(places.phase(at: 0.1), 0.2, accuracy: 1e-9)
        XCTAssertEqual(places.phase(at: 80.35), 0.7, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(places.place(nearest: 0.2, inStepWith: 20.1, in: anywhere)), 0.1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(places.place(nearest: 80, inStepWith: 20.1, in: anywhere)), 80.1, accuracy: 1e-9)
    }

    func testAJumpStaysInTheRange() throws {
        let places = try places(steady, bpm: 120)
        XCTAssertEqual(try XCTUnwrap(places.place(nearest: 30, inStepWith: 5.4, in: 30..<40)), 30.4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(places.place(nearest: 39.9, inStepWith: 5.1, in: 30..<40)), 39.6, accuracy: 1e-9)
        XCTAssertNil(places.place(nearest: 30, inStepWith: 5.4, in: 30..<30.2), "a range without that place in the beat")
    }

    func testBetweenTwoTemposTheBeatGoesOnAtTheNewOne() throws {
        // 120 BPM up to 20 s, then 100.
        let beats = (0..<40).map { Double($0) * 0.5 } + (0..<40).map { 20 + Double($0) * 0.6 }
        let places = try places(beats, bpm: 120)
        let place = try XCTUnwrap(places.place(nearest: 32, inStepWith: 5.25, in: anywhere))
        XCTAssertEqual(places.phase(at: place), 0.5, accuracy: 1e-6)
        XCTAssertEqual(place, 32.3, accuracy: 1e-6)
        XCTAssertEqual(places.interval(at: 5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(places.interval(at: 32), 0.6, accuracy: 1e-9)
    }

    func testTheCountGoesOnThroughABreak() throws {
        // Beats up to 9.5 s, none for 5.2 s, then on from 14.7.
        let beats = (0..<20).map { Double($0) * 0.5 } + (0..<20).map { 14.7 + Double($0) * 0.5 }
        let places = try places(beats, bpm: 120)
        XCTAssertEqual(places.phase(at: 12.1), 0.2, accuracy: 1e-6)
        XCTAssertEqual(places.phase(at: 14.8), 0.2, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(places.place(nearest: 12, inStepWith: 16.8, in: anywhere)), 12.1, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(places.beat(nearest: 14.65)), 14.7, accuracy: 1e-6)
    }

    /// The analysis gives beats in steps of 10 to 20 ms.
    func testTheStepsOfTheBeatTimesAreEvenedOut() throws {
        let interval = 60 / 128.3
        let exact = (0..<300).map { 0.4 + Double($0) * interval }
        let stepped = exact.map { ($0 / 0.02).rounded() * 0.02 }
        let places = try places(stepped, bpm: 128.3)
        XCTAssertGreaterThan(zip(stepped, exact).map { abs($0 - $1) }.max() ?? 0, 0.009)
        for (beat, exact) in zip(places.beats, exact) { XCTAssertEqual(beat, exact, accuracy: 0.005) }
    }

    func testTheNearestBeatIsWhereAPointGoes() throws {
        let places = try places(steady, bpm: 120)
        XCTAssertEqual(try XCTUnwrap(places.beat(nearest: 10.2)), 10, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(places.beat(nearest: 10.3)), 10.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(places.beat(nearest: 0.8)), 1, accuracy: 1e-9)
        XCTAssertNil(places.beat(nearest: 0.5), "the intro has no beat to set a point on")
        XCTAssertNil(places.beat(nearest: 62))
    }
}
