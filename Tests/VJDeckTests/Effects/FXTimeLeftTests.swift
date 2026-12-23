import Metal
import XCTest

final class FXTimeLeftTests: XCTestCase {
    private static let width = 320
    private static let height = 180

    /// One frame of an effect over flat gray, at a time of day in seconds.
    private func frame(of definition: FXDefinition = .timeLeft, at seconds: Double, _ parameters: [String: FXValue] = [:],
                       width: Int = FXTimeLeftTests.width, height: Int = FXTimeLeftTests.height) throws -> [UInt8] {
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
        let bytes = [[UInt8]](repeating: [90, 90, 90, 255], count: width * height).flatMap { $0 }
        input.replace(region: region, mipmapLevel: 0, withBytes: bytes, bytesPerRow: width * 4)
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let all = parameters.merging(["glow": .slider(0)]) { own, _ in own }
        let result = processor.process(input: input, chain: FXChain([FXInstance(definition, parameters: all)]),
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

    /// The columns that `test` picks a pixel in, by its offset.
    private func columns(width: Int = FXTimeLeftTests.width, _ frame: [UInt8], _ test: (Int) -> Bool) -> ClosedRange<Int>? {
        let columns = (0..<frame.count / 4).filter { test($0 * 4) }.map { $0 % width }
        guard let first = columns.min(), let last = columns.max() else { return nil }
        return first...last
    }

    private func ink(_ frame: [UInt8], width: Int = FXTimeLeftTests.width) throws -> ClosedRange<Int> {
        try XCTUnwrap(columns(width: width, frame) { frame[$0 + 1] > 200 })
    }

    private func time(_ hour: Int, _ minute: Int, _ second: Double) -> Double {
        Double(hour * 3600 + minute * 60) + second
    }

    /// Clock's frame at the time that should be left: both draw the same digits.
    private func digits(_ hour: Int, _ minute: Int, _ second: Double, _ decimals: String = "Off") throws -> [UInt8] {
        try frame(of: .clock, at: time(hour, minute, second), ["milliseconds": .dropdown(decimals)])
    }

    /// The same digits: two shaders may round a color differently.
    private func assertShows(_ frame: [UInt8], _ expected: [UInt8], _ message: String = "", line: UInt = #line) {
        let apart = zip(frame, expected).map { abs(Int($0) - Int($1)) }.max()
        XCTAssertLessThanOrEqual(apart ?? 255, 2, message, line: line)
    }

    func testReadsTypedTimes() {
        for (text, seconds) in [("18", 64_800), ("7", 25_200), ("18:30", 66_600), ("18:30:15", 66_615), ("1830", 66_600),
                                ("930", 34_200), ("183015", 66_615), ("9.05", 32_700), (" 9 5 7 ", 32_707), ("0", 0),
                                ("24:00", 0), ("23:59:59", 86_399)] {
            XCTAssertEqual(FXParameter.time(text), seconds, text)
        }
        for text in ["", " ", "24:01", "25", "12:60", "12:00:60", "12:", ":30", "1:2:3:4", "1234567", "noon", "-1", "12:030", "１８"] {
            XCTAssertNil(FXParameter.time(text), text)
        }
        for seconds in [0, 59, 3600, 45_296, 86_399] {
            XCTAssertEqual(FXParameter.time(FXParameter.timeText(seconds)), seconds)
        }
        XCTAssertEqual(FXParameter.timeText(45_296), "12:34:56")
    }

    /// The value is a text, which versions without this parameter can read, and an unreadable one is the default.
    func testValueIsAText() throws {
        let until = try XCTUnwrap(FXDefinition.timeLeft.parameters.first { $0.id == "until" })
        XCTAssertEqual(until.uniform(.text("23:59:59")).x, 86_399)
        XCTAssertEqual(until.uniform(nil).x, 0)
        XCTAssertEqual(until.uniform(.text("soon")).x, 0)
        XCTAssertEqual(until.uniform(.slider(5)).x, 0)
        let instance = FXInstance(.timeLeft, parameters: ["until": .text("18:30:00")])
        let decoded = try JSONDecoder().decode(FXInstance.self, from: JSONEncoder().encode(instance))
        XCTAssertEqual(decoded.parameters["until"], .text("18:30:00"))
    }

    func testCountsDownToTheTime() throws {
        let until: [String: FXValue] = ["until": .text("18:30:00")]
        assertShows(try frame(at: time(6, 4, 3), until), try digits(12, 25, 57))
        assertShows(try frame(at: time(18, 29, 50), until), try digits(0, 0, 10))
        // A second counts until it is over, and zero comes on time.
        assertShows(try frame(at: time(18, 29, 59.9), until), try digits(0, 0, 1))
        assertShows(try frame(at: time(18, 30, 0), until), try digits(0, 0, 0))
    }

    /// Zero stays for an hour, then the next day's time is what is left.
    func testStaysAtZeroForAnHour() throws {
        let until: [String: FXValue] = ["until": .text("18:30:00"), "milliseconds": .dropdown("3 digits")]
        let zero = try digits(0, 0, 0, "3 digits")
        assertShows(try frame(at: time(18, 30, 0.5), until), zero)
        assertShows(try frame(at: time(19, 29, 59.9), until), zero)
        assertShows(try frame(at: time(19, 30, 0), until), try digits(23, 0, 0, "3 digits"))
    }

    /// The default counts to the end of the day, and a time of tomorrow counts over midnight.
    func testCountsOverMidnight() throws {
        assertShows(try frame(at: time(23, 59, 57)), try digits(0, 0, 3))
        assertShows(try frame(at: time(0, 0, 0)), try digits(0, 0, 0))
        assertShows(try frame(at: time(0, 30, 0)), try digits(0, 0, 0))
        let early: [String: FXValue] = ["until": .text("00:00:05")]
        assertShows(try frame(at: time(23, 59, 58), early), try digits(0, 0, 7))
        assertShows(try frame(at: time(0, 0, 2), early), try digits(0, 0, 3))
        assertShows(try frame(at: time(0, 59, 59), early), try digits(0, 0, 0))
    }

    /// Each number of digits reaches zero on time too. A quarter is exact in the time's fraction.
    func testMillisecondsCountDown() throws {
        for (digits, left) in [("Off", 3.0), ("1 digit", 2.8), ("2 digits", 2.75), ("3 digits", 2.75)] {
            let parameters: [String: FXValue] = ["until": .text("18:30:00"), "milliseconds": .dropdown(digits)]
            // Clock cuts off: half a thousandth more keeps it on the digit.
            assertShows(try frame(at: time(18, 29, 57.25), parameters),
                           try self.digits(0, 0, left == 3 ? 3 : left + 0.0005, digits), digits)
            assertShows(try frame(at: time(18, 30, 0), parameters), try self.digits(0, 0, 0, digits), digits)
        }
    }

    /// The sign goes before the digits, and goes away at zero without moving them.
    func testMinusSign() throws {
        func shown(_ seconds: Double, _ minus: Bool) throws -> [UInt8] {
            try frame(at: seconds, ["until": .text("18:30:00"), "minus": .toggle(minus)])
        }
        let ten = try shown(time(18, 29, 50), true), zero = try shown(time(18, 30, 0), true)
        let plain = try ink(shown(time(18, 29, 50), false)), signed = try ink(ten), without = try ink(zero)
        XCTAssertGreaterThan(signed.count, plain.count + 8)
        XCTAssertEqual(Double(signed.lowerBound + signed.upperBound) / 2, Double(Self.width) / 2, accuracy: 3)
        XCTAssertGreaterThan(without.lowerBound, signed.lowerBound + 8, "no sign at zero")
        XCTAssertEqual(without.upperBound, signed.upperBound, accuracy: 1)
        // Only the sign and the digit that changed differ.
        let changed = (0..<ten.count / 4).filter { abs(Int(ten[$0 * 4 + 1]) - Int(zero[$0 * 4 + 1])) > 60 }.map { $0 % Self.width }
        XCTAssertTrue(changed.allSatisfy { $0 < without.lowerBound || $0 > without.lowerBound + without.count * 2 / 3 })
    }

    /// At the default size the longest time fits a frame of any shape.
    func testFitsFramesOfOtherShapes() throws {
        for (width, height) in [(180, 320), (640, 180), (200, 200), (320, 180)] {
            let parameters: [String: FXValue] = ["minus": .toggle(true), "milliseconds": .dropdown("3 digits")]
            let ink = try ink(frame(at: time(1, 11, 11), parameters, width: width, height: height), width: width)
            XCTAssertGreaterThan(ink.lowerBound, width / 100, "\(width) × \(height)")
            XCTAssertLessThan(ink.upperBound, width - width / 100, "\(width) × \(height)")
        }
    }

    func testCenterMovesTheTime() throws {
        let middle = try ink(frame(at: time(10, 9, 58), ["size": .slider(0.1)]))
        let moved = try ink(frame(at: time(10, 9, 58), ["size": .slider(0.1), "center": .point(SIMD2(0.3, 0.8))]))
        XCTAssertEqual(Double(moved.lowerBound - middle.lowerBound), -0.2 * Double(Self.width), accuracy: 1.5)
    }
}
