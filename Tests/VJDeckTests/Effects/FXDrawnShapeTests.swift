import AppKit
import XCTest

/// The LFO drawn by hand: its shape, how it is edited and saved, and the graph's pointer.
@MainActor
final class FXDrawnShapeTests: XCTestCase {
    private typealias Point = FXDrawnShape.Point
    private let radius = FXControl.parameter("radius")

    private func shape(_ points: [Point], move: FXAutomation.Move = .up) throws -> FXDrawnShape {
        try XCTUnwrap(FXDrawnShape(points, move: move))
    }

    private func curve(_ automation: FXAutomation, base: Float = 0.5) -> FXAutomationCurve {
        FXAutomationCurve(automation, base: base, range: 0...1, whole: false, seed: 7)
    }

    // MARK: - Shape

    func testThePresetsAsPointsMoveLikeThePresets() {
        for preset in FXAutomation.Shape.presets {
            let points = FXDrawnShape(preset)
            XCTAssertEqual(points.move, preset.move)
            for step in 0..<200 {
                let phase = Double(step) / 200
                XCTAssertEqual(points.height(at: phase), preset.height(phase: phase, period: 0, seed: 0), accuracy: 0.01,
                               "\(preset) at \(phase)")
            }
            let drawn = curve(FXAutomation(drawing: points, depth: 0.4)), own = curve(FXAutomation(shape: preset, depth: 0.4))
            XCTAssertEqual(drawn.value(atBeats: 5.3), own.value(atBeats: 5.3), accuracy: 0.005)
            XCTAssertEqual(drawn.band.lowerBound, own.band.lowerBound, accuracy: 0.0001)
            XCTAssertEqual(drawn.band.upperBound, own.band.upperBound, accuracy: 0.0001)
        }
    }

    func testJumpsAndTheRangeItMovesThrough() throws {
        let steps = try shape([Point(x: 0, y: 0.25), Point(x: 0.5, y: 0.25), Point(x: 0.5, y: 0.75), Point(x: 1, y: 0.75)])
        XCTAssertEqual(steps.height(at: 0.499), 0.25)
        XCTAssertEqual(steps.height(at: 0.5), 0.75, "after the jump")
        XCTAssertTrue(steps.isJump(1))
        XCTAssertEqual(steps.heights, 0.25...0.75)
        let moving = curve(FXAutomation(drawing: steps, every: 2, depth: 0.4))
        XCTAssertEqual(moving.value(atBeats: 4.1), 0.6, accuracy: 0.0001)
        XCTAssertEqual(moving.value(atBeats: 5.1), 0.8, accuracy: 0.0001)
        XCTAssertEqual(moving.band.lowerBound, 0.6, accuracy: 0.0001)
        XCTAssertEqual(moving.band.upperBound, 0.8, accuracy: 0.0001)
    }

    func testPointsThatAreNotAShapeAreRefused() {
        XCTAssertNil(FXDrawnShape([Point(x: 0, y: 0)], move: .up))
        XCTAssertNil(FXDrawnShape([Point(x: 0.1, y: 0), Point(x: 1, y: 0)], move: .up))
        XCTAssertNil(FXDrawnShape([Point(x: 0, y: 0), Point(x: 0.9, y: 0)], move: .up))
        XCTAssertNil(FXDrawnShape([Point(x: 0, y: 0), Point(x: 0.6, y: 0), Point(x: 0.5, y: 0), Point(x: 1, y: 0)], move: .up))
        XCTAssertNil(FXDrawnShape([Point(x: 0, y: 2), Point(x: 1, y: 0)], move: .up))
        XCTAssertNil(FXDrawnShape([Point(x: 0, y: .nan), Point(x: 1, y: 0)], move: .up))
    }

    /// What the presets were before the graph: Pulse and Ramp up from the set value by the depth,
    /// the others half of it to each side.
    func testUntouchedShapesMoveAsBefore() {
        for step in 0..<400 {
            let beats = Double(step) * 0.037, phase = beats - beats.rounded(.down)
            let rest = Float(1 - phase)
            let before: [(FXAutomation.Shape, Float)] = [
                (.pulse, 0.5 + rest * rest * rest * 0.4), (.ramp, 0.5 + Float(phase) * 0.4),
                (.wave, 0.5 + Float(cos(2 * Double.pi * phase)) * 0.2), (.gate, phase < 0.5 ? 0.7 : 0.3),
            ]
            for (shape, value) in before {
                XCTAssertEqual(curve(FXAutomation(shape: shape, depth: 0.4)).value(atBeats: beats), value, accuracy: 0.00001,
                               "\(shape) at \(beats)")
            }
        }
    }

    // MARK: - Direction

    func testWhereItMovesFromTheSetValue() throws {
        var automation = FXAutomation(shape: .pulse, depth: 0.4)
        XCTAssertEqual(automation.move, .up)
        automation.move = .down
        // On the beat Pulse is at its top, which is the set value now.
        XCTAssertEqual(curve(automation, base: 1).value(atBeats: 0), 1, accuracy: 0.0001)
        XCTAssertEqual(curve(automation, base: 1).value(atBeats: 0.5), 0.65, accuracy: 0.0001)
        XCTAssertEqual(curve(automation, base: 1).band.lowerBound, 0.6, accuracy: 0.0001)
        automation.move = .around
        XCTAssertEqual(curve(automation).value(atBeats: 0), 0.7, accuracy: 0.0001)
        // Set by hand it stays for other shapes; what the shape does anyway is left to it.
        automation.shape = .ramp
        XCTAssertEqual(automation.move, .around)
        automation.move = .up
        XCTAssertNil(automation.ownMove)
        automation.shape = .wave
        XCTAssertEqual(automation.move, .around)
    }

    func testTheSoundCanLowerAControl() throws {
        let sounds = AudioFall.medium
        var automation = FXAutomation(shape: .low, fall: sounds, depth: 0.6)
        automation.move = .down
        let down = curve(automation, base: 1)
        XCTAssertEqual(down.value(atBeats: 0, sound: nil), 1, "silence rests at the set value")
        XCTAssertEqual(down.band.lowerBound, 0.4, accuracy: 0.0001)
        XCTAssertEqual(down.band.upperBound, 1)
        let track = try FXAudioReactionTests.track(seconds: 10, low: FXAudioReactionTests.hits(0.5))
        XCTAssertEqual(down.value(atBeats: 0, sound: AudioReading(track: track, seconds: 5.01)), 0.4, accuracy: 0.02,
                       "a hit goes down from it")
    }

    // MARK: - Drawing

    func testEditingPoints() throws {
        var shape = FXDrawnShape(.pulse)
        let before = (0...20).map { shape.height(at: Double($0) / 20) }
        XCTAssertEqual(shape.addPoint(at: 0.5), 1)
        for (step, height) in before.enumerated() {
            XCTAssertEqual(shape.height(at: Double(step) / 20), height, accuracy: 0.02, "a new point leaves the line where it was")
        }
        XCTAssertNil(shape.addPoint(at: 0.5), "there is one")
        XCTAssertNil(shape.addPoint(at: 1))

        shape.movePoint(1, to: 3, -2)
        XCTAssertEqual(shape.points[1].x, 1, "not past its neighbor")
        XCTAssertEqual(shape.points[1].y, 0)
        shape.movePoint(0, to: 0.5, 0.3)
        XCTAssertEqual(shape.points[0].x, 0, "the first stays at the start")
        XCTAssertEqual(shape.points[0].y, 0.3)
        shape.removePoint(0)
        XCTAssertEqual(shape.points.count, 3, "an end cannot go")
        shape.removePoint(1)
        XCTAssertEqual(shape.points.count, 2)
        XCTAssertEqual(shape.points[0].bend, 0.5)

        var gate = FXDrawnShape(.gate)
        gate.moveJump(1, to: 0.25)
        XCTAssertEqual(gate.points.map(\.x), [0, 0.25, 0.25, 1])
        XCTAssertEqual(gate.height(at: 0.3), 0)

        var ramp = FXDrawnShape(.ramp)
        ramp.bend(0, by: 0.2)
        XCTAssertEqual(ramp.height(at: 0.5), 0.7, accuracy: 0.0001)
        ramp.bend(0, by: 5)
        XCTAssertLessThan(ramp.points[0].bend, 1)
        XCTAssertEqual(ramp.height(at: 1), 1, accuracy: 0.0001)
        var flat = try self.shape([Point(x: 0, y: 0.5), Point(x: 1, y: 0.5)])
        flat.bend(0, by: 0.3)
        XCTAssertEqual(flat.points[0].bend, 0.5, "a level line cannot bend")

        var full = FXDrawnShape(.ramp)
        for step in 1..<200 { _ = full.addPoint(at: Double(step) / 200) }
        XCTAssertEqual(full.points.count, FXDrawnShape.pointLimit)
    }

    func testAStrokeReplacesOnlyWhatItPassesOver() {
        var shape = FXDrawnShape(.pulse)
        let before = shape
        let stroke = (0...60).map { step -> SIMD2<Double> in
            let t = Double(step) / 60
            return SIMD2(0.3 + 0.4 * t, 0.5 + 0.4 * sin(t * 10))
        }
        shape.draw(stroke)
        XCTAssertNotNil(FXDrawnShape(shape.points, move: .up), "still a shape")
        for x in [0.0, 0.1, 0.2, 0.29, 0.72, 0.8, 0.95] {
            XCTAssertEqual(shape.height(at: x), before.height(at: x), accuracy: 0.03, "\(x)")
        }
        for point in stroke.dropFirst(3).dropLast(3) {
            XCTAssertEqual(shape.height(at: point.x), point.y, accuracy: 0.06, "\(point.x)")
        }
        XCTAssertLessThan(shape.points.count, 45)

        // Over the whole period, and right to left.
        var whole = FXDrawnShape(.gate)
        whole.draw((0...100).map { SIMD2(1 - Double($0) / 100, Double($0) / 100) })
        XCTAssertEqual(whole.points.map(\.x), [0, 1])
        XCTAssertEqual(whole.height(at: 0.25), 0.75, accuracy: 0.03)

        // Up to a jump, or a little short of it, nothing of the old shape stays beside it.
        for start in [0.5, 0.505, 0.515] {
            var gate = FXDrawnShape(.gate)
            gate.draw((0...50).map { SIMD2(0.9 - (0.9 - start) * Double($0) / 50, 0.7) })
            XCTAssertEqual(gate.points.map(\.x)[...2], [0, 0.5, 0.5])
            XCTAssertEqual(gate.points.map(\.y)[1...2], [1, 0.7])
            XCTAssertEqual(gate.height(at: 0.5), 0.7, accuracy: 0.0001)
        }
        for end in [0.5, 0.495, 0.485] {
            var gate = FXDrawnShape(.gate)
            gate.draw((0...50).map { SIMD2(0.1 + (end - 0.1) * Double($0) / 50, 0.3) })
            XCTAssertEqual(gate.points.map(\.y), [1, 1, 0.3, 0.3, 0, 0])
            XCTAssertEqual(gate.points[3].x, 0.5)
            XCTAssertEqual(gate.height(at: 0.4999), 0.3, accuracy: 0.0001)
            XCTAssertEqual(gate.height(at: 0.5), 0)
        }

        // A dot is no line.
        var dot = before
        dot.draw([SIMD2(0.5, 0.5), SIMD2(0.505, 0.5)])
        XCTAssertEqual(dot, before)

        // Scribbling keeps the shape in bounds and its points in number.
        var scribbled = before
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let start = Double.random(in: 0...1, using: &random), width = Double.random(in: 0...0.4, using: &random)
            scribbled.draw((0...20).map { SIMD2(start + width * Double($0) / 20, Double.random(in: -0.2...1.2, using: &random)) })
            XCTAssertNotNil(FXDrawnShape(scribbled.points, move: .up))
            XCTAssertLessThanOrEqual(scribbled.points.count, FXDrawnShape.pointLimit)
        }
    }

    // MARK: - Automation

    func testTheLFOKeepsItsShapeBehindRandomTheSoundAndOff() throws {
        var automation = FXAutomation(shape: .wave)
        var drawing = automation.lfoPoints
        drawing.movePoint(1, to: 0.3, 0.9)
        automation.draw(drawing)
        XCTAssertEqual(automation.shape, .drawn)
        XCTAssertEqual(automation.move, .around, "it moves as the shape it was drawn over")
        XCTAssertEqual(automation.shortTitle, "Custom · 1")
        automation.shape = .random
        XCTAssertNil(curve(automation).drawing)
        automation.shape = .low
        XCTAssertEqual(automation.move, .up)
        XCTAssertEqual(automation.lfo, .drawn)
        XCTAssertEqual(automation.drawing, drawing)
        automation.shape = automation.lfo
        XCTAssertEqual(curve(automation).drawing, drawing)
        automation.shape = .gate
        XCTAssertNil(automation.drawing, "a preset takes its place")
        automation.shape = .high
        XCTAssertEqual(automation.lfo, .gate)
    }

    func testADrawnShapeIsSaved() throws {
        var drawing = FXDrawnShape(.gate)
        drawing.moveJump(1, to: 0.25)
        drawing.bend(2, by: 0)
        var automation = FXAutomation(drawing: drawing, every: 4, depth: 0.25)
        automation.move = .down
        func record(_ automation: FXAutomation) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(automation)) as? [String: Any])
        }
        func read(_ record: [String: Any]) throws -> FXAutomation {
            try JSONDecoder().decode(FXAutomation.self, from: JSONSerialization.data(withJSONObject: record))
        }
        let saved = try record(automation)
        XCTAssertEqual(saved["shape"] as? String, "drawn")
        XCTAssertEqual(saved["move"] as? String, "down")
        XCTAssertEqual(try read(saved), automation)
        // Behind the sound too, and so is a preset.
        automation.shape = .low
        XCTAssertEqual(try read(record(automation)), automation)
        var preset = FXAutomation(shape: .wave)
        preset.shape = .random
        XCTAssertEqual(try record(preset)["lfo"] as? String, "wave")
        XCTAssertEqual(try read(record(preset)), preset)
        // With the controls that share it, until a preset takes its place.
        XCTAssertNil(saved["link"])
        let link = UUID()
        var shared = automation
        shared.share(link)
        XCTAssertEqual(try record(shared)["link"] as? String, link.uuidString)
        XCTAssertEqual(try read(record(shared)), shared)
        XCTAssertNotEqual(shared, automation)
        shared.shape = .gate
        XCTAssertNil(shared.link)
        shared.share(link)
        XCTAssertNil(shared.link, "only a drawn shape")
        // In a chain, as layouts and presets keep it.
        let chain = FXChain([FXInstance(.blur, automations: [radius: automation])])
        let decoded = try JSONDecoder().decode(FXChain.self, from: JSONEncoder().encode(chain))
        XCTAssertTrue(decoded.hasSameContent(as: chain))

        // A preset is written as before.
        XCTAssertEqual(Set(try record(FXAutomation(shape: .wave)).keys), ["on", "shape", "every", "depth"])

        // What this build cannot read fails, so the record is kept.
        for (key, value) in [("move", "sideways"), ("link", "one"), ("drawing", ["points": [[0, 0]]]), ("drawing", ["points": [[0], [1, 1]]])] as [(String, Any)] {
            var bad = saved
            bad[key] = value
            XCTAssertThrowsError(try read(bad), key)
        }
        XCTAssertThrowsError(try read(["shape": "drawn"]))
        XCTAssertThrowsError(try read(["shape": "random", "lfo": "spiral"]))
    }

    // MARK: - Graph

    private func event(_ type: NSEvent.EventType, _ point: NSPoint, in view: NSView, clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    private func drag(_ graph: FXShapeGraph, _ points: [NSPoint], clicks: Int = 1) throws {
        graph.mouseDown(with: try event(.leftMouseDown, points[0], in: graph, clicks: clicks))
        for point in points.dropFirst() { graph.mouseDragged(with: try event(.leftMouseDragged, point, in: graph)) }
        graph.mouseUp(with: try event(.leftMouseUp, points[points.count - 1], in: graph, clicks: clicks))
    }

    func testThePointerDrawsMovesBendsAddsAndRemoves() throws {
        let graph = FXShapeGraph(frame: NSRect(x: 0, y: 0, width: 220, height: FXShapeGraph.height))
        var edits = 0
        graph.drawn = { [unowned graph] shape, _ in
            edits += 1
            graph.show(shape, move: .up, isOn: true)
        }
        func show(_ preset: FXAutomation.Shape) { graph.show(FXDrawnShape(preset), move: preset.move, isOn: true) }

        show(.ramp)
        let middle = graph.place(0.5, 0.5)
        XCTAssertEqual(graph.part(at: middle), .line(0))
        try drag(graph, [middle])
        XCTAssertEqual(graph.shape.points.map(\.x), [0, 0.5, 1], "a click adds a point")
        XCTAssertEqual(graph.part(at: middle), .point(1))
        try drag(graph, [middle], clicks: 2)
        XCTAssertEqual(graph.shape.points.count, 3, "the same double-click does not take it away")
        try drag(graph, [middle, graph.place(0.26, 0.99)])
        XCTAssertEqual(graph.shape.points[1].x, 0.25, "it snaps to a sixteenth")
        XCTAssertEqual(graph.shape.points[1].y, 1, "and to the top")
        let point = graph.place(0.25, 1)
        try drag(graph, [point])
        try drag(graph, [point], clicks: 2)
        XCTAssertEqual(graph.shape.points.count, 2, "a double-click removes")

        show(.ramp)
        try drag(graph, [middle, graph.place(0.5, 0.6), graph.place(0.5, 0.8)])
        XCTAssertEqual(graph.shape.points.count, 2)
        XCTAssertEqual(graph.shape.height(at: 0.5), 0.8, accuracy: 0.001, "a dragged line bends under the pointer")

        // A steep line between two sixteenths gets its point where it was clicked.
        let steep = try shape([Point(x: 0, y: 1), Point(x: 0.46, y: 1), Point(x: 0.49, y: 0), Point(x: 1, y: 0)])
        graph.show(steep, move: .up, isOn: true)
        let clicked = graph.place(0.475, 0.5)
        XCTAssertEqual(graph.part(at: clicked), .line(1))
        try drag(graph, [clicked])
        XCTAssertEqual(graph.shape.points.count, 5)
        XCTAssertEqual(graph.shape.points[2].x, 0.475, accuracy: 0.001)

        // One a pixel wide is found from beside it, and takes the point near the pointer.
        let sheer = try shape([Point(x: 0, y: 1), Point(x: 0.4, y: 1), Point(x: 0.405, y: 0), Point(x: 1, y: 0)])
        for offset in stride(from: CGFloat(-4), through: 4, by: 0.5) {
            graph.show(sheer, move: .up, isOn: true)
            let beside = NSPoint(x: graph.place(0.4025, 0.5).x + offset, y: graph.place(0, 0.5).y)
            XCTAssertEqual(graph.part(at: beside), .line(1), "\(offset)")
            try drag(graph, [beside])
            XCTAssertEqual(graph.shape.points.count, 5, "\(offset)")
            let point = graph.shape.points[2]
            XCTAssertLessThan(abs(graph.place(point.x, point.y).y - beside.y), 7, "\(offset)")
        }

        show(.gate)
        XCTAssertEqual(graph.part(at: middle), .jump(1))
        try drag(graph, [middle, graph.place(0.75, 0.3)])
        XCTAssertEqual(graph.shape.points.map(\.x), [0, 0.75, 0.75, 1])

        show(.ramp)
        edits = 0
        let empty = graph.place(0.2, 0.9)
        XCTAssertEqual(graph.part(at: empty), .ground)
        try drag(graph, [empty])
        XCTAssertEqual(edits, 0, "a click on empty ground changes nothing")
        try drag(graph, [empty] + (1...10).map { graph.place(0.2 + 0.04 * Double($0), 0.9) })
        XCTAssertEqual(edits, 1, "a stroke counts once, at its end")
        XCTAssertEqual(graph.shape.height(at: 0.4), 0.9, accuracy: 0.02)
        XCTAssertEqual(graph.shape.height(at: 0.1), 0.1, accuracy: 0.02)
        XCTAssertEqual(graph.shape.height(at: 0.8), 0.8, accuracy: 0.02)
    }

    /// Along the top, straight down and along the bottom is a gate, whose edge can be dragged.
    func testALineDrawnStraightDownIsAJump() throws {
        let graph = FXShapeGraph(frame: NSRect(x: 0, y: 0, width: 220, height: FXShapeGraph.height))
        graph.drawn = { [unowned graph] shape, _ in graph.show(shape, move: .up, isOn: true) }
        for place in [0.23, 0.311, 0.5, 0.642, 0.77] {
            graph.show(FXDrawnShape(.pulse), move: .up, isOn: true)
            let across = stride(from: 0.0, to: place, by: 0.02).map { graph.place($0, 0.8) }
            let down = stride(from: 0.8, through: 0.2, by: -0.05).map { graph.place(place, $0) }
            let on = stride(from: place + 0.01, through: 1, by: 0.02).map { graph.place($0, 0.2) }
            try drag(graph, across + down + on)
            let jump = try XCTUnwrap(graph.shape.points.indices.dropLast().first(where: graph.shape.isJump), "\(place)")
            XCTAssertEqual(graph.shape.points[jump].x, place, accuracy: 0.01)
            XCTAssertEqual(graph.shape.height(at: place - 0.05), 0.8, accuracy: 0.03)
            XCTAssertEqual(graph.shape.height(at: place + 0.05), 0.2, accuracy: 0.03)
            XCTAssertEqual(graph.part(at: graph.place(graph.shape.points[jump].x, 0.5)), .jump(jump))
        }
    }

    /// The same with a hand that drifts a few pixels on the way down or up: the edge moves as one.
    func testAnUnsteadyVerticalLineStillMovesAsOne() throws {
        let graph = FXShapeGraph(frame: NSRect(x: 0, y: 0, width: 220, height: FXShapeGraph.height))
        graph.drawn = { [unowned graph] shape, _ in graph.show(shape, move: .up, isOn: true) }
        for (from, to) in [(0.85, 0.15), (0.15, 0.85), (0.65, 0.35)] {
            for drift in [-3.0, -2, -1, 0, 1, 2, 3] {
                for left in stride(from: 60.0, through: 120, by: 2.5) {
                    graph.show(FXDrawnShape(.ramp), move: .up, isOn: true)
                    let top = graph.place(0, from).y, bottom = graph.place(0, to).y
                    let before = stride(from: 12.0, to: left, by: 3).map { NSPoint(x: $0, y: top) }
                    let edge = (0...14).map { NSPoint(x: left + drift * Double($0) / 14, y: top + (bottom - top) * CGFloat($0) / 14) }
                    let after = stride(from: left + 4, through: 200, by: 3).map { NSPoint(x: $0, y: bottom) }
                    try drag(graph, before + edge + after)
                    let name = "drift \(drift) at \(left)"
                    let jump = try XCTUnwrap(graph.shape.points.indices.dropLast().first {
                        graph.shape.isJump($0) && abs(graph.shape.points[$0].y - graph.shape.points[$0 + 1].y) > abs(from - to) * 0.8
                    }, name)
                    let place = graph.place(graph.shape.points[jump].x, 0.5)
                    try drag(graph, [place, NSPoint(x: place.x + 30, y: place.y)])
                    XCTAssertEqual(graph.place(graph.shape.points[jump].x, 0).x, place.x + 30, accuracy: 4.5, name)
                    XCTAssertEqual(graph.shape.points[jump].x, graph.shape.points[jump + 1].x, name)
                }
            }
        }
        // A narrow spike stays one.
        var spike = FXDrawnShape(.ramp)
        spike.draw((0...20).map { SIMD2(0.2 + 0.01 * Double($0), 0.1) } + [SIMD2(0.41, 0.9), SIMD2(0.42, 0.1)]
            + (43...60).map { SIMD2(0.01 * Double($0), 0.1) })
        XCTAssertGreaterThan(stride(from: 0.395, through: 0.425, by: 0.001).map(spike.height).max() ?? 0, 0.6)
    }

    /// A line straight up or down that ends or begins a stroke near the old line moves both ways,
    /// also when the hand slips a little on it.
    func testAVerticalLineAtAStrokesEndMovesBothWays() throws {
        for drift in [-3.0, -2, 0, 2, 3] {
            for bottom in [0.05, 0.3, 0.4] {
                for isMirrored in [false, true] {
                    let level = (0...20).map { SIMD2(0.35 + 0.0125 * Double($0), 0.9) }
                    let edge = (1...14).map { SIMD2(0.6 + drift / 206 * Double($0) / 14, 0.9 + (bottom - 0.9) * Double($0) / 14) }
                    var shape = try XCTUnwrap(FXDrawnShape([.init(x: 0, y: 0.2), .init(x: 1, y: 0.2)], move: .up))
                    shape.draw((level + edge).map { isMirrored ? SIMD2(1 - $0.x, $0.y) : $0 })
                    let name = "drift \(drift) to \(bottom), mirrored \(isMirrored)", x = isMirrored ? 0.4 : 0.6
                    let jump = try XCTUnwrap(shape.points.indices.dropLast().first {
                        shape.isJump($0) && abs(shape.points[$0].x - x) < 0.03
                    }, name)
                    for step in [-0.05, 0.05] {
                        var moved = shape
                        moved.moveJump(jump, to: x + step)
                        XCTAssertEqual(moved.points[jump].x, x + step, accuracy: 0.0001, name)
                    }
                }
            }
        }
    }

    /// The edges of a narrow pulse and of quick decays are jumps, also with the hand's drift.
    func testNarrowPulsesAndDecaysKeepTheirEdges() throws {
        func jumps(_ stroke: [(x: Double, y: Double)]) throws -> [Int] {
            var shape = try XCTUnwrap(FXDrawnShape([.init(x: 0, y: 0.2), .init(x: 1, y: 0.2)], move: .up))
            shape.draw(stroke.map { SIMD2($0.x / 206, $0.y) })
            return shape.points.indices.dropLast().filter {
                shape.isJump($0) && abs(shape.points[$0].y - shape.points[$0 + 1].y) > 0.5
            }
        }
        for drift in [0.0, 1, 2, 3] {
            // Both edges drift the same way, or each its own. More of that leaves too narrow a top.
            for back in [drift, max(-drift, -2)] {
                let pulse: [(x: Double, y: Double)] = [(20, 0.15), (80, 0.15), (80 + drift, 0.85), (90 + drift, 0.85),
                                                       (90 + drift + back, 0.15), (190, 0.15)]
                XCTAssertEqual(try jumps(pulse).count, 2, "pulse, drift \(drift) and \(back)")
            }
            var decays: [(x: Double, y: Double)] = [(4, 0.1)]
            for beat in 0..<4 {
                let start = 10 + 48 * Double(beat)
                decays.append((start, 0.1))
                for step in 0..<14 {
                    let height = 0.1 + 0.8 * exp(-3 * Double(step) / 14)
                    decays.append((start + drift + 3 * Double(step), height))
                }
            }
            XCTAssertEqual(try jumps(decays).count, 4, "decays, drift \(drift)")
        }
    }

    /// A narrow bump keeps its peak and gets no level top.
    func testNarrowBumpsStayBumps() throws {
        for width in [10.0, 12, 14, 20] {
            for isRound in [false, true] where !isRound || width < 14 || width == 20 {
                let bump = (0...Int(width)).map { place -> SIMD2<Double> in
                    let way = Double(place) / width
                    let height = isRound ? (1 - cos(way * 2 * .pi)) / 2 : 1 - abs(2 * way - 1)
                    return SIMD2((90 + Double(place)) / 206, 0.1 + 0.77 * height)
                }
                var shape = try XCTUnwrap(FXDrawnShape([.init(x: 0, y: 0.1), .init(x: 1, y: 0.1)], move: .up))
                shape.draw([SIMD2(20.0 / 206, 0.1)] + bump + [SIMD2(190.0 / 206, 0.1)])
                let name = "\(isRound ? "round" : "pointed") \(width)"
                XCTAssertFalse(shape.points.indices.dropLast().contains(where: shape.isJump), name)
                XCTAssertGreaterThan(shape.height(at: (90 + width / 2) / 206), 0.7, name)
            }
        }
    }

    /// A line straight down close to the graph's end stays down up to the end.
    func testADropAtTheGraphsEndStaysDown() throws {
        for place in [202.0, 203, 204, 205, 206] {
            for drift in [-3.0, -2, -1, 0] {
                for isMirrored in [false, true] {
                    var shape = try XCTUnwrap(FXDrawnShape([.init(x: 0, y: 0.2), .init(x: 1, y: 0.2)], move: .up))
                    let edge = (0...12).map { SIMD2((place + drift * Double($0) / 12) / 206, 0.9 - 0.82 * Double($0) / 12) }
                    shape.draw(([SIMD2(3.0 / 206, 0.08)] + edge).map { isMirrored ? SIMD2(1 - $0.x, $0.y) : $0 })
                    XCTAssertLessThan(shape.height(at: isMirrored ? 0.0005 : 0.9995), 0.22,
                                      "at \(place), drift \(drift), mirrored \(isMirrored)")
                }
            }
        }
    }

    /// Drawn up to the graph's end, nothing of the old shape stays there, also when the hand slips back.
    func testAStrokeToTheEndReachesItWhenTheHandSlipsBack() {
        for slip in 0...5 {
            var shape = FXDrawnShape(.ramp)
            shape.draw([SIMD2(0.3, 0.5), SIMD2(203.0 / 206, 0.5), SIMD2(Double(203 - slip) / 206, 0.5)])
            XCTAssertEqual(shape.height(at: 0.999), 0.5, accuracy: 0.01, "right, \(slip)")
            shape = FXDrawnShape(.ramp)
            shape.draw([SIMD2(0.7, 0.5), SIMD2(3.0 / 206, 0.5), SIMD2(Double(3 + slip) / 206, 0.5)])
            XCTAssertEqual(shape.height(at: 0.001), 0.5, accuracy: 0.01, "left, \(slip)")
        }
    }

    /// Waves and steep slopes stay what they are.
    func testDrawnWavesAndSlopesGetNoJumps() {
        // At even places, and at whole pixels as a mouse gives them.
        for places in [600.0, 206] {
            for cycles in stride(from: 2.0, through: 16, by: 1) {
                let wave = { (x: Double) in 0.5 + 0.45 * sin(x * 2 * .pi * cycles) }
                var shape = FXDrawnShape(.ramp)
                shape.draw((0...600).map { SIMD2((Double($0) / 600 * places).rounded() / places, wave(Double($0) / 600)) })
                XCTAssertFalse(shape.points.indices.dropLast().contains(where: shape.isJump), "\(cycles) waves")
                let off = (0...1000).map { abs(shape.height(at: Double($0) / 1000) - wave(Double($0) / 1000)) }.max() ?? 1
                XCTAssertLessThan(off, 0.32, "\(cycles) waves")
            }
        }
        for width in [0.05, 0.07, 0.1] {
            var shape = FXDrawnShape(.ramp)
            shape.draw([SIMD2(0, 0.9), SIMD2(0.4, 0.9), SIMD2(0.4 + width, 0.1), SIMD2(1, 0.1)])
            XCTAssertFalse(shape.points.indices.dropLast().contains(where: shape.isJump), "slope \(width)")
            XCTAssertEqual(shape.height(at: 0.4 + width / 2), 0.5, accuracy: 0.08, "slope \(width)")
        }
    }

    func testAStrokeEndsWhereItLeavesTheGraph() throws {
        let graph = FXShapeGraph(frame: NSRect(x: 0, y: 0, width: 220, height: FXShapeGraph.height))
        graph.drawn = { [unowned graph] shape, _ in graph.show(shape, move: .up, isOn: true) }
        func run(_ places: [(Double, Double)]) throws {
            graph.show(FXDrawnShape(.gate), move: .up, isOn: true)
            try drag(graph, places.map { graph.place($0.0, $0.1) })
        }
        try run([(0.6, 0.8), (0.8, 0.8), (0.98, 0.8), (1.02, 0.8), (1.05, 0.5), (1.1, 0.1)])
        XCTAssertEqual(graph.shape.height(at: 1), 0.8, accuracy: 0.02)
        XCTAssertEqual(graph.shape.height(at: 0.97), 0.8, accuracy: 0.02)
        try run([(0.4, 0.3), (0.2, 0.3), (-0.02, 0.3), (-0.05, 0.9)])
        XCTAssertEqual(graph.shape.height(at: 0), 0.3, accuracy: 0.02)
        // From beside the plot straight across it in one event.
        try run([(-0.02, 0.7), (0.5, 0.7), (1.02, 0.7)])
        XCTAssertEqual(graph.shape.points.map(\.x), [0, 1])
        XCTAssertEqual(graph.shape.height(at: 0.5), 0.7, accuracy: 0.02)
    }

    /// OSC can turn it off while the button is down: letting go does not turn it on again. Drawing
    /// on one that was off does.
    func testDrawingTurnsOnOnlyWhatWasOff() throws {
        let graph = FXShapeGraph(frame: NSRect(x: 0, y: 0, width: 220, height: FXShapeGraph.height))
        var turnsOn: [Bool] = []
        graph.drawn = { [unowned graph] shape, on in
            turnsOn.append(on)
            graph.show(shape, move: .up, isOn: graph.isOn || on)
        }
        let stroke = (0...10).map { graph.place(0.3 + 0.04 * Double($0), 0.95) }
        let point = [graph.place(0, 0), graph.place(0, 0.3), graph.place(0, 0.6)]
        for places in [stroke, point] {
            for wasOn in [true, false] {
                turnsOn = []
                graph.show(FXDrawnShape(.ramp), move: .up, isOn: wasOn)
                graph.mouseDown(with: try event(.leftMouseDown, places[0], in: graph))
                graph.show(graph.shape, move: .up, isOn: false)
                for place in places.dropFirst() { graph.mouseDragged(with: try event(.leftMouseDragged, place, in: graph)) }
                graph.mouseUp(with: try event(.leftMouseUp, places[places.count - 1], in: graph))
                XCTAssertEqual(turnsOn.first, !wasOn)
                XCTAssertFalse(turnsOn.dropFirst().contains(true), "only the first edit")
            }
        }
    }

    func testTheBandsAreClickedByColumn() throws {
        let bands = FXBandPicker(frame: NSRect(x: 0, y: 0, width: 220, height: FXShapeGraph.height))
        var picked: [FXAutomation.Shape] = []
        bands.picked = { picked.append($0) }
        for index in 0..<4 {
            let rect = bands.rect(of: index)
            bands.mouseDown(with: try event(.leftMouseDown, NSPoint(x: rect.midX, y: rect.midY), in: bands))
        }
        XCTAssertEqual(picked, FXAutomation.Shape.soundShapes)
    }
}
