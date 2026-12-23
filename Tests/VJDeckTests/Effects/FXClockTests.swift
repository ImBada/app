import Metal
import QuartzCore
import XCTest

final class FXClockTests: XCTestCase {
    private static let width = 320
    private static let height = 180

    /// One frame of Clock over flat gray, at a time of day in seconds.
    private func frame(at seconds: Double, _ parameters: [String: FXValue] = [:], width: Int = FXClockTests.width,
                       height: Int = FXClockTests.height, input pixel: [UInt8] = [90, 90, 90, 255]) throws -> [UInt8] {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let processor = FXProcessor(pipelines: try FXPipelines.shared(device: device))
        processor.timeOfDay = { _ in seconds }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.storageMode = .shared
        let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let copy = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let region = MTLRegionMake2D(0, 0, width, height)
        let bytes = [[UInt8]](repeating: pixel, count: width * height).flatMap { $0 }
        input.replace(region: region, mipmapLevel: 0, withBytes: bytes, bytesPerRow: width * 4)
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let result = processor.process(input: input, chain: FXChain([FXInstance(.clock, parameters: parameters)]),
                                       targetTimestamp: FXProcessor.timeEpoch + 100, commandBuffer: buffer)
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: result, to: copy)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        var pixels = [UInt8](repeating: 0, count: bytes.count)
        copy.getBytes(&pixels, bytesPerRow: width * 4, from: region, mipmapLevel: 0)
        return pixels
    }

    private struct Box: Equatable {
        var minX = Int.max, maxX = Int.min, minY = Int.max, maxY = Int.min
        var midX: Double { Double(minX + maxX) / 2 }
        var midY: Double { Double(minY + maxY) / 2 }
    }

    /// The box around the pixels that `test` picks, by their offset.
    private func box(width: Int = FXClockTests.width, height: Int = FXClockTests.height, _ test: (Int) -> Bool) -> Box {
        var box = Box()
        for y in 0..<height {
            for x in 0..<width where test((y * width + x) * 4) {
                box = Box(minX: min(box.minX, x), maxX: max(box.maxX, x), minY: min(box.minY, y), maxY: max(box.maxY, y))
            }
        }
        return box
    }

    /// Without glow, only the digits are this light.
    private func ink(_ frame: [UInt8], width: Int = FXClockTests.width, height: Int = FXClockTests.height) -> Box {
        box(width: width, height: height) { frame[$0 + 1] > 200 }
    }

    private func time(_ hour: Int, _ minute: Int, _ second: Double) -> Double {
        Double(hour * 3600 + minute * 60) + second
    }

    private let flat: [String: FXValue] = ["glow": .slider(0)]
    private let twelve: [String: FXValue] = ["glow": .slider(0), "format": .dropdown("12-hour")]

    /// The digits and letters fit their cells, and every digit takes as much room.
    func testCharactersFitTheirCells() {
        let sheet = FXClockShapes.sheet(FXText(string: FXClockShapes.characters, font: FXFont.expandedBlack))
        let cell = sheet.width / 5
        XCTAssertEqual(sheet.height, 3 * cell + 1)
        for index in 0..<13 {
            var ink = 0, atEdge = false
            for y in 0..<cell {
                for x in 0..<cell where sheet.values[(index / 5 * cell + y) * sheet.width + index % 5 * cell + x] < 0 {
                    ink += 1
                    atEdge = atEdge || x == 0 || y == 0 || x == cell - 1 || y == cell - 1
                }
            }
            XCTAssertGreaterThan(ink, cell * cell / 20, "\(index)")
            XCTAssertFalse(atEdge, "\(index)")
        }
        let advances = sheet.values.suffix(sheet.width).prefix(13)
        XCTAssertEqual(Set(advances.prefix(10)).count, 1)
        XCTAssertEqual(Set(advances.dropFirst(10).prefix(2)).count, 1)
        XCTAssertTrue(advances.allSatisfy { $0 > 0.5 && $0 < Float(FXCountdownShapes.cellHeights) }, "\(advances)")
    }

    /// The step's time is the time of day, wherever the display's own clock is.
    func testStepTakesTheTimeOfDay() throws {
        XCTAssertTrue(try XCTUnwrap(FXChain([FXInstance(.clock)]).steps.first).timeOfDay)
        XCTAssertFalse(try XCTUnwrap(FXChain([FXInstance(.countdown)]).steps.first).timeOfDay)
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let now = CACurrentMediaTime()
        let apart = FXProcessor(device: device).timeOfDay(now + 2) - TimecodeClock.localTimeOfDay(at: now)
        XCTAssertEqual((apart + 86_400).truncatingRemainder(dividingBy: 86_400), 2, accuracy: 0.5)
    }

    /// Hours, minutes and seconds each change their own digits.
    func testDigitsFollowTheTime() throws {
        let start = try frame(at: time(13, 25, 47.2), flat)
        XCTAssertEqual(try frame(at: time(13, 25, 47.9), flat), start, "within a second")
        func changed(_ seconds: Double) throws -> Box {
            let other = try frame(at: seconds, flat)
            return box { abs(Int(other[$0 + 1]) - Int(start[$0 + 1])) > 60 }
        }
        let whole = ink(start)
        XCTAssertEqual(whole.midX, Double(Self.width) / 2, accuracy: 3)
        XCTAssertEqual(whole.midY, Double(Self.height) / 2, accuracy: 2)
        let third = (whole.maxX - whole.minX) / 3
        XCTAssertLessThan(try changed(time(14, 25, 47)).maxX, whole.minX + third)
        let minute = try changed(time(13, 26, 47))
        XCTAssertGreaterThan(minute.minX, whole.minX + third)
        XCTAssertLessThan(minute.maxX, whole.maxX - third)
        XCTAssertGreaterThan(try changed(time(13, 25, 48)).minX, whole.maxX - third)
    }

    /// Midnight and noon are both 12 and 1 PM is 1, told apart by the letters.
    func testTwelveHourShowsAMAndPM() throws {
        for (morning, afternoon) in [(0, 12), (1, 13), (11, 23)] {
            let am = try frame(at: time(morning, 30, 5), twelve), pm = try frame(at: time(afternoon, 30, 5), twelve)
            let whole = ink(am), changed = box { abs(Int(am[$0 + 1]) - Int(pm[$0 + 1])) > 60 }
            XCTAssertGreaterThan(changed.minX, whole.minX + (whole.maxX - whole.minX) * 3 / 4, "\(morning)")
        }
        let one = ink(try frame(at: time(1, 30, 5), twelve)), twelveOClock = ink(try frame(at: time(0, 30, 5), twelve))
        XCTAssertLessThan(one.maxX - one.minX, twelveOClock.maxX - twelveOClock.minX - 8, "no leading zero")
    }

    /// Without seconds the time is shorter, and its colon fades once a second.
    func testSecondsCanBeHidden() throws {
        var hidden = flat
        hidden["seconds"] = .toggle(false)
        let shown = try frame(at: time(13, 25, 47.2), hidden)
        XCTAssertEqual(try frame(at: time(13, 25, 48.2), hidden), shown)
        XCTAssertLessThan(ink(shown).maxX - ink(shown).minX, 180)
        let faded = try frame(at: time(13, 25, 47.7), hidden)
        let colon = box { abs(Int(shown[$0 + 1]) - Int(faded[$0 + 1])) > 60 }
        XCTAssertEqual(colon.midX, Double(Self.width) / 2, accuracy: 3)
        XCTAssertLessThan(colon.maxX - colon.minX, 15)
    }

    /// Milliseconds follow the seconds, and only show with them.
    func testMillisecondsFollowTheSeconds() throws {
        var fine = flat
        fine["milliseconds"] = .dropdown("3 digits")
        let start = try frame(at: time(13, 25, 47.1235), fine)
        let whole = ink(start), width = whole.maxX - whole.minX
        XCTAssertGreaterThan(width, ink(try frame(at: time(13, 25, 47.1235), flat)).maxX - whole.minX)
        // Each place changes further right.
        var left = whole.minX + width * 3 / 4
        for later in [47.8235, 47.1835, 47.1285] {
            let other = try frame(at: time(13, 25, later), fine)
            let changed = box { abs(Int(other[$0 + 1]) - Int(start[$0 + 1])) > 60 }
            XCTAssertGreaterThan(changed.minX, left, "\(later)")
            XCTAssertLessThan(changed.maxX - changed.minX, width / 12, "\(later): one digit")
            left = changed.minX
        }
        var hidden = fine
        hidden["seconds"] = .toggle(false)
        let short = try frame(at: time(13, 25, 47.1235), hidden)
        hidden["milliseconds"] = .dropdown("Off")
        XCTAssertEqual(short, try frame(at: time(13, 25, 47.1235), hidden))
    }

    /// One, two or three digits, cut off rather than rounded.
    func testMillisecondsShowAsManyDigitsAsChosen() throws {
        func shown(_ digits: String, _ second: Double) throws -> [UInt8] {
            try frame(at: time(13, 25, second), ["glow": .slider(0), "milliseconds": .dropdown(digits)])
        }
        var width = 0
        for (digits, same, next) in [("Off", 47.9996, 48.0), ("1 digit", 47.9996, 47.8995), ("2 digits", 47.9996, 47.9895),
                                     ("3 digits", 47.9996, 47.9985)] {
            let start = try shown(digits, 47.9992), box = ink(start)
            XCTAssertGreaterThan(box.maxX - box.minX, width, digits)
            width = box.maxX - box.minX
            XCTAssertEqual(try shown(digits, same), start, digits)
            XCTAssertNotEqual(try shown(digits, next), start, digits)
        }
        XCTAssertEqual(try shown("1 digit", 47.9), try shown("1 digit", 47.9996), "the rest does not matter")
    }

    /// Center is a place in the frame, from the top left, as in the other effects.
    func testCenterAndSizeMoveTheTime() throws {
        var parameters = flat
        parameters["size"] = .slider(0.1)
        let middle = ink(try frame(at: time(10, 9, 58), parameters))
        parameters["center"] = .point(SIMD2(0.3, 0.8))
        let moved = ink(try frame(at: time(10, 9, 58), parameters))
        XCTAssertEqual(moved.midX - middle.midX, -0.2 * Double(Self.width), accuracy: 1.5)
        XCTAssertEqual(moved.midY - middle.midY, 0.3 * Double(Self.height), accuracy: 1.5)
        XCTAssertEqual(Double(moved.maxY - moved.minY), 0.1 * Double(Self.height), accuracy: 2.5)
    }

    /// At the default size the whole time fits a frame of any shape.
    func testFitsFramesOfOtherShapes() throws {
        for (width, height) in [(180, 320), (640, 180), (200, 200)] {
            var longest = twelve
            longest["milliseconds"] = .dropdown("3 digits")
            for parameters in [flat, twelve, longest] {
                let ink = ink(try frame(at: time(22, 48, 38), parameters, width: width, height: height), width: width, height: height)
                XCTAssertGreaterThan(ink.minX, width / 100, "\(width) × \(height)")
                XCTAssertLessThan(ink.maxX, width - width / 100, "\(width) × \(height)")
            }
        }
    }

    /// Glow lights the picture and dim takes it out, both only behind the digits.
    func testGlowAndDim() throws {
        let corner = 0, middle = (Self.height / 2 * Self.width + Self.width / 2) * 4
        let plain = try frame(at: time(10, 9, 58), flat)
        XCTAssertEqual(plain[corner], 90)
        let dark = try frame(at: time(10, 9, 58), ["glow": .slider(0), "dim": .slider(1)])
        XCTAssertEqual(dark[corner], 0)
        XCTAssertEqual(ink(dark).midX, ink(plain).midX, accuracy: 1)
        let lit = try frame(at: time(10, 9, 58), ["glow": .slider(1), "color": .color(SIMD4(1, 0, 0, 1))])
        // Just above the digits.
        let above = middle - Self.height / 8 * Self.width * 4
        XCTAssertGreaterThan(lit[above + 2], plain[above + 2])
        XCTAssertGreaterThan(Int(lit[above + 2]), Int(lit[above]) + 40, "in the set color")
        // White digits on white.
        let white = try frame(at: time(10, 9, 58), input: [255, 255, 255, 255])
        XCTAssertLessThan(white[above], 215, "a shadow sets them off")
        XCTAssertGreaterThan(white[corner], 245)
    }

    /// Over a picture with gaps, only what the time lights is covered, and its colors stay premultiplied.
    func testGapsStayClearAwayFromTheTime() throws {
        let frame = try frame(at: time(10, 9, 58), input: [0, 0, 0, 0])
        for index in stride(from: 0, to: frame.count, by: 4) {
            XCTAssertLessThanOrEqual(max(frame[index], frame[index + 1], frame[index + 2]), frame[index + 3])
        }
        XCTAssertLessThan(frame[3], 30, "the corner")
        XCTAssertEqual(box { frame[$0 + 3] == 255 }.midX, Double(Self.width) / 2, accuracy: 4)
    }
}
