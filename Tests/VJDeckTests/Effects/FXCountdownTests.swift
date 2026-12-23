import CoreGraphics
import Metal
import XCTest

final class FXCountdownTests: XCTestCase {
    // MARK: Shapes

    /// Distances run from the edge, negative inside, and an edge inside a texel counts by its coverage.
    func testDistanceFieldMeasuresFromTheEdge() {
        // CoreGraphics counts rows from the bottom, the field from the top.
        let field = FXDistanceField(width: 64, height: 40) { context in
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 20, y: 4, width: 20.5, height: 20))
        }
        func at(_ x: Int, _ y: Int) -> Float { field.values[y * field.width + x] }
        // Texel centers: x 10 is at 10.5, and the ink spans 20...40.5 by 16...36 from the top.
        XCTAssertEqual(at(10, 26), 9.5, accuracy: 0.51)
        XCTAssertEqual(at(23, 26), -3.5, accuracy: 0.51)
        XCTAssertEqual(at(30, 5), 10.5, accuracy: 0.51)
        XCTAssertEqual(at(40, 26), 0, accuracy: 0.01, "the edge crosses the texel's middle")
        XCTAssertEqual(at(16, 12), hypot(3.5, 3.5), accuracy: 0.8, "around a corner")
        XCTAssertGreaterThan(at(30, 38), 0, "below the ink")
    }

    func testDistanceFieldWithoutInkIsFarEverywhere() {
        let field = FXDistanceField(width: 8, height: 4) { _ in }
        XCTAssertEqual(Set(field.values), [FXDistanceField.far])
        XCTAssertTrue(field.halfFloats().allSatisfy { $0 & 0x7C00 != 0x7C00 }, "finite as half floats")
    }

    /// Every digit has ink inside its cell only, and an advance.
    func testDigitsFillTheirCells() {
        let sheet = FXCountdownShapes.digits(FXText(string: "0123456789", font: FXFont.expandedBlack))
        let cell = FXCountdownShapes.cell
        XCTAssertLessThanOrEqual(sheet.height, FXCountdownShapes.height)
        for digit in 0..<10 {
            let left = digit % 5 * cell, top = digit / 5 * cell
            var ink = 0, atEdge = false
            for y in 0..<cell {
                for x in 0..<cell where sheet.values[(top + y) * sheet.width + left + x] < 0 {
                    ink += 1
                    atEdge = atEdge || x == 0 || y == 0 || x == cell - 1 || y == cell - 1
                }
            }
            XCTAssertGreaterThan(ink, cell * cell / 20, "\(digit)")
            XCTAssertFalse(atEdge, "\(digit) fits its cell")
            XCTAssertEqual(sheet.values[2 * cell * sheet.width + digit], 0.9, accuracy: 0.45, "\(digit)'s advance")
        }
    }

    func testTextBreaksIntoLinesThatFillTheFrame() {
        func lines(_ text: String) -> [[String]] {
            Dictionary(grouping: FXCountdownShapes.layout(FXText(string: text, font: FXFont.expandedBlack))) { ($0.origin.y * 1000).rounded() }
                .sorted { $0.key > $1.key }.map { $0.value.map(\.string) }
        }
        XCTAssertEqual(lines("HAPPY NEW YEAR"), [["HAPPY"], ["NEW"], ["YEAR"]])
        XCTAssertEqual(lines("2027"), [["2027"]])
        XCTAssertEqual(lines("  \n "), [])
        XCTAssertEqual(lines("새해 복 많이 받으세요").flatMap { $0 }.joined(separator: " "), "새해 복 많이 받으세요")
        let long = lines("ONE TWO THREE FOUR FIVE SIX SEVEN EIGHT NINE TEN")
        XCTAssertLessThanOrEqual(long.count, 3)
        XCTAssertEqual(long.flatMap { $0 }.joined(separator: " "), "ONE TWO THREE FOUR FIVE SIX SEVEN EIGHT NINE TEN")
    }

    /// The ink of any text stays inside the frame.
    func testTextStaysInsideTheFrame() {
        for text in ["HAPPY NEW YEAR", "GO", "새해 복 많이 받으세요", "SUPERCALIFRAGILISTIC"] {
            let field = FXCountdownShapes.text(FXText(string: text, font: FXFont.expandedBlack))
            var box = (minX: Int.max, maxX: 0, minY: Int.max, maxY: 0)
            for index in field.values.indices where field.values[index] < 0 {
                let x = index % field.width, y = index / field.width
                box = (min(box.minX, x), max(box.maxX, x), min(box.minY, y), max(box.maxY, y))
            }
            XCTAssertGreaterThan(box.maxX, box.minX, text)
            XCTAssertGreaterThan(box.minX, field.width / 20, text)
            XCTAssertLessThan(box.maxX, field.width * 19 / 20, text)
            XCTAssertGreaterThan(box.minY, field.height / 20, text)
            XCTAssertLessThan(box.maxY, field.height * 19 / 20, text)
            XCTAssertEqual(box.minX + box.maxX, field.width, accuracy: 40, "\(text) is centered")
            // A row of texels without ink between each two lines.
            let lines = Set(FXCountdownShapes.layout(FXText(string: text, font: FXFont.expandedBlack)).map(\.origin.y)).count
            let inked = (box.minY...box.maxY).map { y in
                field.values[y * field.width..<(y + 1) * field.width].contains { $0 < 0 }
            }
            let gaps = zip(inked, inked.dropFirst()).count { $0 && !$1 }
            XCTAssertGreaterThanOrEqual(gaps, lines - 1, "\(text): its lines stay apart")
        }
    }

    // MARK: The count

    private static let width = 160
    private static let height = 90

    /// Frames of one Countdown over flat gray, `times` seconds after it appears.
    private func frames(_ times: [Double], _ parameters: [String: FXValue] = [:], width: Int = FXCountdownTests.width,
                        height: Int = FXCountdownTests.height, input pixel: [UInt8] = [90, 90, 90, 255]) throws -> [[UInt8]] {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let processor = FXProcessor(pipelines: try FXPipelines.shared(device: device))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.storageMode = .shared
        let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let copy = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let region = MTLRegionMake2D(0, 0, width, height)
        let bytes = [[UInt8]](repeating: pixel, count: width * height).flatMap { $0 }
        input.replace(region: region, mipmapLevel: 0, withBytes: bytes, bytesPerRow: width * 4)
        let chain = FXChain([FXInstance(.countdown, parameters: parameters)])
        return try ([0] + times).map { time in
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let result = processor.process(input: input, chain: chain,
                                           targetTimestamp: FXProcessor.timeEpoch + 100 + time, commandBuffer: buffer)
            let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
            blit.copy(from: result, to: copy)
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
            var pixels = [UInt8](repeating: 0, count: bytes.count)
            copy.getBytes(&pixels, bytesPerRow: width * 4, from: region, mipmapLevel: 0)
            return pixels
        }.dropFirst().map { $0 }
    }

    /// The share of the frame whose three channels are all at least `level`.
    private func share(_ frame: [UInt8], over level: UInt8) -> Double {
        let count = stride(from: 0, to: frame.count, by: 4)
            .count { frame[$0] >= level && frame[$0 + 1] >= level && frame[$0 + 2] >= level }
        return Double(count) * 4 / Double(frame.count)
    }

    /// Small in the middle until Big from, then one that fills the frame, then the text.
    func testCountGoesFromSmallToBigToTheText() throws {
        let shown = try frames([5.5, 19.5, 20.5, 29.5, 31.5, 100])
        let white = shown.map { share($0, over: 200) }
        XCTAssertGreaterThan(white[0], 0.001, "25")
        XCTAssertLessThan(white[0], 0.03, "25 is small")
        XCTAssertLessThan(white[1], 0.03, "11 is small")
        XCTAssertGreaterThan(white[2], 0.2, "10 is big")
        XCTAssertNotEqual(shown[2], shown[3])
        // It settles from white to a pale gold.
        XCTAssertGreaterThan(share(shown[4], over: 150), 0.1, "the text")
        XCTAssertGreaterThan(share(shown[5], over: 150), 0.1, "the text stays")
    }

    /// Both are whole numbers to mappings, so each step of an encoder moves one.
    func testLengthAndBigFromAreWholeNumbers() {
        for id in ["length", "bigFrom"] {
            let target = FXMappingTarget(scope: .master, kindID: "countdown", number: 1, control: .parameter(id))
            guard case .range(_, let whole) = target.role else { return XCTFail(id) }
            XCTAssertTrue(whole, id)
        }
    }

    /// Length and Big from move the same moments, by whole seconds.
    func testLengthAndBigFromMoveTheMoments() throws {
        let white = try frames([1.5, 4.5, 5.5, 9.5, 10.5], ["length": .slider(10.3), "bigFrom": .slider(5)])
            .map { share($0, over: 200) }
        XCTAssertLessThan(white[0], 0.03, "9 is small")
        XCTAssertLessThan(white[1], 0.03, "6 is small")
        XCTAssertGreaterThan(white[2], 0.1, "5 is big")
        XCTAssertGreaterThan(white[4], 0.2, "the text at 10 s, still flashing")
        // Shorter than Big from, it starts with a big number.
        let short = try frames([0.1], ["length": .slider(3)])
        XCTAssertGreaterThan(share(short[0], over: 150), 0.2)
    }

    /// The same frame always draws the same picture, and Celebration only adds to the text.
    func testCelebrationAddsOnlyToTheText() throws {
        let off: [String: FXValue] = ["celebration": .toggle(false)]
        XCTAssertEqual(try frames([24.4, 32]), try frames([24.4, 32]))
        XCTAssertEqual(try frames([24.4]), try frames([24.4], off))
        XCTAssertNotEqual(try frames([32]), try frames([32], off))
    }

    /// The picture's edges stay as light in a tall or wide frame as in a 16:9 one.
    func testEdgesStayLightInFramesOfOtherShapes() throws {
        func edges(_ width: Int, _ height: Int) throws -> [Double] {
            let frame = try frames([5.5], width: width, height: height)[0]
            // The mean of a few pixels, over the grain, at the middle of the top and left edges.
            func mean(_ xs: Range<Int>, _ ys: Range<Int>) -> Double {
                let values = ys.flatMap { y in xs.map { Double(frame[(y * width + $0) * 4 + 1]) } }
                return values.reduce(0, +) / Double(values.count)
            }
            return [mean(width / 2 - 10..<width / 2 + 10, 0..<4), mean(0..<4, height / 2 - 10..<height / 2 + 10)]
        }
        let usual = try edges(160, 90)
        XCTAssertGreaterThan(usual[0], 40)
        for (width, height) in [(90, 160), (320, 90)] {
            for (edge, value) in zip(usual, try edges(width, height)) {
                XCTAssertEqual(value, edge, accuracy: 6, "\(width) × \(height)")
            }
        }
    }

    /// A new text shows once its texture is made, and the one before it until then.
    func testTextIsMadeOffTheRenderThread() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        var processor = FXProcessor(pipelines: try FXPipelines.shared(device: device))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Self.width,
                                                                  height: Self.height, mipmapped: false)
        descriptor.storageMode = .shared
        let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let copy = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let region = MTLRegionMake2D(0, 0, Self.width, Self.height)
        input.replace(region: region, mipmapLevel: 0, withBytes: [UInt8](repeating: 0, count: Self.width * Self.height * 4),
                      bytesPerRow: Self.width * 4)
        let id = UUID()
        func frame(_ text: String?, at time: Double) throws -> [UInt8] {
            var parameters: [String: FXValue] = ["length": .slider(3), "celebration": .toggle(false)]
            if let text { parameters["text"] = .text(text) }
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let result = processor.process(input: input, chain: FXChain([FXInstance(.countdown, id: id, parameters: parameters)]),
                                           targetTimestamp: FXProcessor.timeEpoch + 100 + time, commandBuffer: buffer)
            let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
            blit.copy(from: result, to: copy)
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            var pixels = [UInt8](repeating: 0, count: Self.width * Self.height * 4)
            copy.getBytes(&pixels, bytesPerRow: Self.width * 4, from: region, mipmapLevel: 0)
            return pixels
        }
        _ = try frame(nil, at: 0)
        let usual = try frame(nil, at: 6)
        let held = processor.heldBytes
        XCTAssertEqual(try frame("GO", at: 6), usual, "the text before until the first is ready")
        processor.waitForTexts()
        let go = try frame("GO", at: 6)
        XCTAssertNotEqual(go, usual)
        XCTAssertGreaterThan(processor.heldBytes, held)
        // Typed on: only the last text asked for has to come.
        XCTAssertEqual(try frame("GO!", at: 6), go, "the text before until the next is ready")
        _ = try frame("GO!!", at: 6)
        processor.waitForTexts()
        let last = try frame("GO!!", at: 6)
        XCTAssertNotEqual(last, go)
        // No text at all: nothing is lit.
        _ = try frame("", at: 6)
        processor.waitForTexts()
        XCTAssertLessThan(share(try frame("", at: 6), over: 100), 0.001)
        // Back to the default, which the pipelines hold.
        XCTAssertEqual(try frame(nil, at: 6), usual)
        processor.prepareHistory(for: FXChain())
        XCTAssertEqual(processor.heldBytes, held, "a removed effect frees its text")

        // A view that starts to draw late shows no text, not the default, until its own is ready.
        processor = FXProcessor(pipelines: try FXPipelines.shared(device: device))
        _ = try frame("GO!!", at: 0)
        XCTAssertLessThan(share(try frame("GO!!", at: 6), over: 100), 0.001)
        processor.waitForTexts()
        XCTAssertEqual(try frame("GO!!", at: 6), last)
    }

    /// Background dim takes the picture out behind the count, down to black.
    func testDimTakesThePictureOut() throws {
        func corner(_ dim: Float) throws -> Int {
            let frame = try frames([5.5], ["dim": .slider(dim)])[0]
            // A quarter in from the left, on the middle row, clear of the number.
            let at = (Self.height / 2 * Self.width + Self.width / 4) * 4
            return Int(frame[at]) + Int(frame[at + 1]) + Int(frame[at + 2])
        }
        let shown = try corner(0), half = try corner(0.5), black = try corner(1)
        XCTAssertGreaterThan(shown, 150)
        XCTAssertLessThan(half, shown * 3 / 4)
        XCTAssertLessThan(black, 20)
    }

    /// Over a picture with gaps, only what the count lights is covered, and its colors stay premultiplied.
    func testGapsStayClearAwayFromTheCount() throws {
        for frame in try frames([5.5, 20.5, 32], input: [0, 0, 0, 0]) {
            var covered = 0
            for index in stride(from: 0, to: frame.count, by: 4) {
                let alpha = Int(frame[index + 3])
                XCTAssertLessThanOrEqual(Int(max(frame[index], frame[index + 1], frame[index + 2])), alpha + 1)
                covered += alpha > 200 ? 1 : 0
            }
            XCTAssertGreaterThan(covered, 10)
            XCTAssertLessThan(frame[3], 60, "the corner")
        }
    }
}
