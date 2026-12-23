import AppKit
import Metal
import XCTest

final class FXTitleTests: XCTestCase {
    // MARK: Layout

    private func lines(_ string: String, font: String = "System-Black") -> [String] {
        FXTitleShapes.layout(FXText(string: string, font: font)).lines.map(\.string)
    }

    func testLongLinesBreakBetweenWordsAndTypedBreaksStay() {
        XCTAssertEqual(lines("TITLE"), ["TITLE"])
        XCTAssertEqual(lines("  NIGHT \t DRIVE "), ["NIGHT DRIVE"])
        XCTAssertEqual(lines("DJ\nTITLE"), ["DJ", "TITLE"])
        XCTAssertEqual(lines("\nDJ\n\nTITLE\n"), ["DJ", "", "TITLE"])
        XCTAssertEqual(lines(" \n "), [])
        let long = "ONE TWO THREE FOUR FIVE SIX SEVEN EIGHT NINE TEN"
        let broken = lines(long)
        XCTAssertGreaterThan(broken.count, 1)
        XCTAssertEqual(broken.joined(separator: " "), long)
        // About as long as each other.
        let lengths = broken.map(\.count)
        XCTAssertLessThan(lengths.max()! - lengths.min()!, 8, "\(broken)")
        XCTAssertEqual(lines("MIDNIGHT DRIVE through the neon city tonight", font: "Futura-Bold").count, 4)
        XCTAssertNotEqual(lines("MIDNIGHT DRIVE through the neon city tonight", font: "Futura-Bold").last, "tonight")
        // One long word stays whole. Korean breaks at its spaces while its words fit.
        XCTAssertEqual(lines("SUPERCALIFRAGILISTICEXPIALIDOCIOUS").count, 1)
        XCTAssertEqual(lines("새해 복 많이 받으세요 새해 복 많이 받으세요").joined(separator: " "), "새해 복 많이 받으세요 새해 복 많이 받으세요")
        // Japanese has no spaces.
        let japanese = String(repeating: "今日はいい天気です", count: 4)
        XCTAssertGreaterThan(lines(japanese).count, 1)
        XCTAssertEqual(lines(japanese).joined(), japanese)
    }

    /// The text's center comes from its capitals, so letters that reach below do not move it.
    func testTheCenterStaysWhateverIsTyped() {
        func baseline(_ string: String) -> CGFloat { FXTitleShapes.layout(FXText(string: string, font: "System-Black")).lines[0].origin.y }
        XCTAssertEqual(baseline("AAA"), -0.5, accuracy: 0.001)
        XCTAssertEqual(baseline("gypq"), -0.5, accuracy: 0.001)
        let two = FXTitleShapes.layout(FXText(string: "A\nA", font: "System-Black")).lines
        XCTAssertEqual(two[0].origin.y + 1, -two[1].origin.y, accuracy: 0.001)
    }

    /// The field holds all the ink, whatever the font does, and states its scale below.
    func testTheFieldHoldsAllTheInk() {
        for (string, font) in [("TITLE", "System-Black"), ("fjord", "Zapfino"), ("새해 복 많이 받으세요", "Helvetica-Bold"),
                               (String(repeating: "W", count: 80), "Times-Roman"), ("A\nB\nC\nD\nE\nF\nG\nH", "Menlo-Regular"),
                               ("abc", "ZapfDingbatsITC"), ("X", "No Such Font")] {
            let sheet = FXTitleShapes.sheet(FXText(string: string, font: font))
            XCTAssertLessThanOrEqual(sheet.width, 2400, font)
            XCTAssertLessThanOrEqual(sheet.height, 1350 + 338 + 1, font)
            let row = (sheet.height - 1) * sheet.width
            XCTAssertGreaterThanOrEqual(sheet.values[row], 1, font)
            XCTAssertEqual(sheet.values[row], sheet.values[row].rounded(), font)
            var ink = 0
            let height = Int(sheet.values[row + 3])
            for y in 0..<height {
                for x in 0..<sheet.width where sheet.values[y * sheet.width + x] < 0 {
                    ink += 1
                    if x == 0 || y == 0 || x == sheet.width - 1 || y == height - 1 { return XCTFail("\(font) is cut off") }
                }
            }
            XCTAssertGreaterThan(ink, 100, font)
        }
    }

    /// Softening keeps a straight edge where it is and rounds off the crease between two.
    func testTheLightsFieldIsSoftOnlyAtCreases() {
        var field = FXDistanceField(width: 80, height: 40) { context in
            context.setFillColor(gray: 1, alpha: 1)
            context.fill([CGRect(x: 0, y: 0, width: 10, height: 40), CGRect(x: 70, y: 0, width: 10, height: 40)])
        }
        let sharp = field.values
        field.soften(radius: 2)
        XCTAssertEqual(field.values.count, sharp.count)
        XCTAssertEqual(field.values[20 * 80 + 20], sharp[20 * 80 + 20], accuracy: 0.01)
        XCTAssertLessThan(field.values[20 * 80 + 40], sharp[20 * 80 + 40] - 0.5)
        let small = field.reduced(by: 4)
        XCTAssertEqual(small.width, 20)
        XCTAssertEqual(small.height, 10)
        XCTAssertEqual(small.values[5 * 20 + 5], (field.values[22 * 80 + 21] + field.values[22 * 80 + 22]) / 2, accuracy: 0.01)
    }

    // MARK: Drawing

    private static let width = 320
    private static let height = 180

    private struct Rig {
        let queue: MTLCommandQueue
        let processor: FXProcessor
        let input: MTLTexture
        let copy: MTLTexture
        let id = UUID()
    }

    private func rig(_ pixel: [UInt8] = [60, 60, 60, 255], width: Int = FXTitleTests.width,
                     height: Int = FXTitleTests.height) throws -> Rig {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        input.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                      withBytes: [[UInt8]](repeating: pixel, count: width * height).flatMap { $0 }, bytesPerRow: width * 4)
        return Rig(queue: try XCTUnwrap(device.makeCommandQueue()),
                   processor: FXProcessor(pipelines: try FXPipelines.shared(device: device)),
                   input: input, copy: try XCTUnwrap(device.makeTexture(descriptor: descriptor)))
    }

    private func draw(_ rig: Rig, _ parameters: [String: FXValue]) throws -> [UInt8] {
        let buffer = try XCTUnwrap(rig.queue.makeCommandBuffer())
        let result = rig.processor.process(input: rig.input, chain: FXChain([FXInstance(.title, id: rig.id, parameters: parameters)]),
                                           targetTimestamp: FXProcessor.timeEpoch + 100, commandBuffer: buffer)
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: result, to: rig.copy)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        var pixels = [UInt8](repeating: 0, count: rig.copy.width * rig.copy.height * 4)
        rig.copy.getBytes(&pixels, bytesPerRow: rig.copy.width * 4,
                          from: MTLRegionMake2D(0, 0, rig.copy.width, rig.copy.height), mipmapLevel: 0)
        return pixels
    }

    /// Drawn once its text is made.
    private func settled(_ rig: Rig, _ parameters: [String: FXValue]) throws -> [UInt8] {
        _ = try draw(rig, parameters)
        rig.processor.waitForTexts()
        let frame = try draw(rig, parameters)
        XCTAssertFalse(rig.processor.isAwaitingText)
        return frame
    }

    /// The box of the pixels that are nearly white, and how many there are.
    private func white(_ frame: [UInt8], width: Int = FXTitleTests.width) -> (box: CGRect, count: Int) {
        var box = CGRect.null
        var count = 0
        for index in stride(from: 0, to: frame.count, by: 4) where frame[index..<index + 3].allSatisfy({ $0 > 230 }) {
            count += 1
            box = box.union(CGRect(x: index / 4 % width, y: index / 4 / width, width: 1, height: 1))
        }
        return (box, count)
    }

    func testSizeAndCenterPlaceTheText() throws {
        let rig = try rig()
        let plain: [String: FXValue] = ["text": .text("HHH"), "glow": .slider(0)]
        let usual = white(try settled(rig, plain)).box
        XCTAssertEqual(usual.height, 0.14 * 180, accuracy: 2, "Size is the capitals' height")
        XCTAssertEqual(usual.midX, 160, accuracy: 2)
        XCTAssertEqual(usual.midY, 90, accuracy: 1.5)
        let moved = white(try settled(rig, plain.merging(["center": .point(SIMD2(0.25, 0.75)), "size": .slider(0.28)]) { $1 })).box
        XCTAssertEqual(moved.height, 2 * usual.height, accuracy: 2)
        XCTAssertEqual(moved.midX, 80, accuracy: 2)
        XCTAssertEqual(moved.midY, 135, accuracy: 1.5)
        // The same share of the width in a tall frame.
        let tall = try self.rig(width: 180, height: 320)
        let narrow = white(try settled(tall, plain), width: 180).box
        XCTAssertEqual(narrow.width / 180, usual.width / 320, accuracy: 0.03)
    }

    func testFontChangesTheLettersAndAMissingOneIsTheSystems() throws {
        let rig = try rig()
        let black = try settled(rig, ["text": .text("GO")])
        XCTAssertNotEqual(try settled(rig, ["text": .text("GO"), "font": .text("Times-Roman")]), black)
        XCTAssertEqual(try settled(rig, ["text": .text("GO"), "font": .text("No Such Font")]), black)
        XCTAssertEqual(try settled(rig, ["text": .text("GO"), "font": .text("System-Black")]), black)
    }

    /// The outline grows outward in its own color, and the letters stay as they are.
    func testOutlineGrowsAroundTheLetters() throws {
        let rig = try rig()
        let frames = try [0, 0.01, 0.3, 1].map { (outline: Float) in
            try settled(rig, ["text": .text("OO"), "size": .slider(0.6), "glow": .slider(0), "outline": .slider(outline),
                              "outlineColor": .color(SIMD4(1, 0, 0, 1))])
        }
        let letters = frames.map { white($0).count }
        XCTAssertGreaterThan(letters[0], 500)
        for count in letters { XCTAssertEqual(Double(count), Double(letters[0]), accuracy: Double(letters[0]) * 0.03) }
        let red = frames.map { frame in
            stride(from: 0, to: frame.count, by: 4).count { frame[$0 + 2] > 200 && frame[$0 + 1] < 40 && frame[$0] < 40 }
        }
        XCTAssertEqual(Array(red.prefix(2)), [0, 0], "none, and thinner than a pixel")
        XCTAssertGreaterThan(red[2], 300)
        XCTAssertGreaterThan(red[3], red[2] * 2)
        // Without one, its color shows nowhere, not even in the letters' soft edge.
        XCTAssertEqual(frames[0], try settled(rig, ["text": .text("OO"), "size": .slider(0.6), "glow": .slider(0)]))
    }

    /// No color is clear, not black: the picture shows through the letters, and through the outline.
    func testClearColorsShowThePicture() throws {
        let rig = try rig()
        func frame(_ color: SIMD4<Float>, _ outline: SIMD4<Float>, width: Float = 0.3, glow: Float = 0) throws -> [UInt8] {
            try settled(rig, ["text": .text("I"), "size": .slider(0.8), "glow": .slider(glow), "outline": .slider(width),
                              "color": .color(color), "outlineColor": .color(outline)])
        }
        let none = SIMD4<Float>.zero, red = SIMD4<Float>(1, 0, 0, 1), white = SIMD4<Float>(1, 1, 1, 1)
        // The middle of the letter.
        let middle = (Self.height / 2 * Self.width + Self.width / 2) * 4
        func isRed(_ frame: [UInt8]) -> Int { stride(from: 0, to: frame.count, by: 4).count { frame[$0 + 2] > 200 && frame[$0 + 1] < 40 } }

        let hollow = try frame(none, red), filled = try frame(white, red)
        XCTAssertEqual(Array(hollow[middle..<middle + 3]), [60, 60, 60])
        XCTAssertEqual(Array(filled[middle..<middle + 3]), [255, 255, 255])
        XCTAssertGreaterThan(isRed(filled), 200)
        XCTAssertEqual(Double(isRed(hollow)), Double(isRed(filled)), accuracy: Double(isRed(filled)) * 0.1, "the outline stays")
        // Nothing is left to light the picture either.
        for (outline, width) in [(none, Float(0.3)), (red, 0)] {
            let empty = try frame(none, outline, width: width, glow: 1)
            XCTAssertTrue(stride(from: 0, to: empty.count, by: 4).allSatisfy { abs(Int(empty[$0]) - 60) <= 1 && abs(Int(empty[$0 + 2]) - 60) <= 1 })
        }
        // Around filled letters it is as if there were none, also in the light.
        XCTAssertEqual(try frame(white, none, width: 1, glow: 0.5), try frame(white, red, width: 0, glow: 0.5))
        // Half clear.
        XCTAssertEqual(Double(try frame(SIMD4(1, 1, 1, 0.5), red)[middle]), 157.5, accuracy: 2)
        // The outline shines when the letters do not, in its color.
        let lit = try frame(none, red, glow: 1)
        XCTAssertGreaterThan(Int(lit[middle + 2]), Int(lit[middle]) + 10)
    }

    /// Over a picture with gaps, half clear letters cover half of what is left.
    func testHalfClearLettersOverAGap() throws {
        let rig = try rig([128, 128, 128, 128])
        let frame = try settled(rig, ["text": .text("I"), "size": .slider(0.8), "glow": .slider(0), "color": .color(SIMD4(0, 0, 0, 0.5))])
        let middle = (Self.height / 2 * Self.width + Self.width / 2) * 4
        XCTAssertEqual(Double(frame[middle + 3]), 191.5, accuracy: 2)
        XCTAssertEqual(Double(frame[middle]), 64, accuracy: 2)
    }

    /// Without a text, or with all of it off, the picture is as it was.
    func testNoTextLeavesThePicture() throws {
        let rig = try rig()
        let frame = try settled(rig, ["text": .text("")])
        XCTAssertTrue(stride(from: 0, to: frame.count, by: 4).allSatisfy { abs(Int(frame[$0]) - 60) <= 1 })
        // Glow lights the picture around the text only.
        let lit = try settled(rig, ["text": .text("HI"), "glow": .slider(1)])
        XCTAssertGreaterThan(lit[(90 * Self.width + 125) * 4], 70)
        XCTAssertLessThan(lit[0], 75)
    }

    // MARK: Standing still

    /// Title does not move, so a paused deck keeps its result, but not one with the text before.
    func testAPausedDeckShowsATextOnceItIsMade() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let renderer = try XCTUnwrap(MetalRenderer(commandQueue: MetalRenderer.deckCommandQueue))
        _ = try FXPipelines.shared(device: renderer.device)
        let output = DeckFXOutput(renderer: renderer)
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        let frame = MediaFrameSnapshot(pixelBuffer: try XCTUnwrap(pixels), renderState: .identity, sourceID: nil, fxOutput: output)
        func revision(at time: Double) throws -> UInt64 {
            let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
            let result = try XCTUnwrap(DeckFXOutput.encode(frame, at: time, into: buffer).0)
            buffer.commit()
            buffer.waitUntilCompleted()
            return UInt64(result.revision)
        }
        output.setChain(FXChain([FXInstance(.title)]))
        let usual = try revision(at: 1)
        XCTAssertEqual(try revision(at: 2), usual, "the default text comes with the pipelines")
        output.setChain(FXChain([FXInstance(.title, parameters: ["text": .text("ANOTHER")])]))
        var last = try revision(at: 3)
        // Made on another thread: drawn again until it is there, then kept.
        var time = 4.0
        let deadline = Date(timeIntervalSinceNow: 20)
        while true {
            let next = try revision(at: time)
            time += 1
            if next == last { break }
            last = next
            guard Date() < deadline else { return XCTFail("the text never came") }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertGreaterThan(last, usual + 1, "drawn once more with the new text")
    }

    // MARK: Values

    func testFontIsKeptWithTheEffect() throws {
        let font = try XCTUnwrap(FXDefinition.title.parameters.first { $0.id == "font" })
        XCTAssertEqual(font.font(nil), "System-Black")
        XCTAssertEqual(font.font(.slider(1)), "System-Black", "another type takes the default")
        XCTAssertNil(font.text(.text("Menlo-Bold")))
        XCTAssertNil(FXDefinition.title.parameters[0].font(.text("Menlo-Bold")))
        let instance = FXInstance(.title, parameters: ["font": .text("Menlo-Bold")])
        let decoded = try JSONDecoder().decode(FXInstance.self, from: JSONEncoder().encode(instance))
        XCTAssertEqual(decoded.parameters["font"], .text("Menlo-Bold"))
        XCTAssertFalse(instance.hasSameContent(as: FXInstance(.title)))
        XCTAssertTrue(FXInstance(.title, parameters: ["font": .text("System-Black")]).hasSameContent(as: FXInstance(.title)))
        XCTAssertNil(FXMappingTarget(scope: .master, kindID: "title", number: 1, control: .parameter("font")).role)
        XCTAssertFalse(FXDefinition.title.canAutomate(.parameter("font")))
    }
}
