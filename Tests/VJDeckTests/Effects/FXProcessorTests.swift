import Metal
import XCTest

final class FXProcessorTests: XCTestCase {
    /// Whole seconds, so every clock rate used below repeats its phase.
    private static let week: TimeInterval = 7 * 86_400
    private var device: MTLDevice!
    private var queue: MTLCommandQueue!
    private var processor: FXProcessor!
    private let bgra: [UInt8] = [32, 96, 192, 255]

    override func setUpWithError() throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        device = gpu
        queue = try XCTUnwrap(gpu.makeCommandQueue())
        _ = try FXPipelines.shared(device: gpu)
        processor = FXProcessor(device: gpu)
    }

    func testShaderTimePreservesFrameIntervalsAfterAWeek() {
        let epoch = 1_200_000.0
        func seconds(_ time: FXTime) -> Double { Double(time.seconds) + Double(time.fraction) }
        let early = FXProcessor.shaderTime(epoch + 12.25, since: epoch)
        XCTAssertEqual(early.seconds, 12)
        XCTAssertEqual(early.fraction, 0.25)
        for rate in [60.0, 120.0] {
            for frame in 0..<Int(rate) {
                let start = epoch + Self.week + Double(frame) / rate
                let first = FXProcessor.shaderTime(start, since: epoch)
                let next = FXProcessor.shaderTime(start + 1 / rate, since: epoch)
                XCTAssertEqual(seconds(next) - seconds(first), 1 / rate, accuracy: 0.000001, "\(rate) Hz frame \(frame)")
                XCTAssertLessThan(first.fraction, 1)
            }
        }
        // Just under a whole second, and before the epoch.
        let edge = FXProcessor.shaderTime(epoch + 5 - 1e-9, since: epoch)
        XCTAssertEqual(edge.seconds, 5)
        XCTAssertEqual(edge.fraction, 0)
        XCTAssertEqual(FXProcessor.shaderTime(epoch - 1, since: epoch).seconds, 0)
        XCTAssertEqual(FXProcessor.shaderTime(epoch - 1, since: epoch).fraction, 0)
        XCTAssertEqual(MemoryLayout<FXUniforms>.stride, 192)
    }

    func testEmptyAndDisabledChainsReturnInputWithoutEncoding() throws {
        let input = try texture()
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        for chain in [FXChain(), FXChain([FXInstance(.invert, enabled: false)])] {
            let output = processor.process(input: input, chain: chain, targetTimestamp: 0, commandBuffer: buffer)
            XCTAssertTrue(output === input)
        }
        XCTAssertEqual(processor.encoderCount, 0)
        XCTAssertEqual(processor.textureCount, 0)
        XCTAssertEqual(buffer.status, .notEnqueued)
    }

    func testInvertAndMixPreserveAlphaInOnePass() throws {
        let input = try texture()
        try check(input, [FXInstance(.invert, enabled: false)], expected: bgra)
        let dry = try check(input, [FXInstance(.invert, mix: 0)], expected: bgra)
        XCTAssertTrue(dry === input)
        XCTAssertEqual(processor.encoderCount, 0)
        XCTAssertEqual(processor.textureCount, 0)
        try check(input, [FXInstance(.invert, mix: 0.5)], expected: [128, 128, 128, 255])
        try check(input, [FXInstance(.invert)], expected: [223, 159, 63, 255])
        XCTAssertEqual(processor.encoderCount, 2)
    }

    func testColorAdjustDefaultsOrderHueAndMix() throws {
        let input = try texture()
        try check(input, [FXInstance(.colorAdjust)], expected: bgra)
        try check(input, [FXInstance(.colorAdjust, parameters: ["saturation": .slider(0)])],
                  expected: [112, 112, 112, 255])
        let settings: [String: FXValue] = [
            "brightness": .slider(0.1), "contrast": .slider(1.2), "saturation": .slider(0.5),
            "gamma": .slider(2), "hue": .slider(120)
        ]
        // Before the 120° hue rotation, adjusted BGR is (153, 182, 219).
        try check(input, [FXInstance(.colorAdjust, parameters: settings)], expected: [182, 219, 153, 255])
        try check(input, [FXInstance(.colorAdjust, mix: 0.5, parameters: settings)], expected: [107, 157, 172, 255])
        try check(texture(pixel: [0, 0, 255, 255]),
                  [FXInstance(.colorAdjust, parameters: ["hue": .slider(-60)])], expected: [255, 0, 255, 255])
        XCTAssertEqual(processor.encoderCount, 5)
    }

    func testDuotoneInterpolatesBetweenColorsByRec709Luma() throws {
        let effect = FXInstance(.duotone)
        try check(texture(pixel: [0, 0, 0, 255]), [effect], expected: [82, 23, 15, 255])
        try check(texture(pixel: [255, 255, 255, 255]), [effect], expected: [56, 168, 255, 255])
        try check(texture(), [effect], expected: [70, 87, 120, 255])
        let gray: [String: FXValue] = ["shadows": .color(SIMD4(0, 0, 0, 1)), "highlights": .color(.one)]
        try check(texture(pixel: [0, 0, 255, 255]), [FXInstance(.duotone, mix: 0.5, parameters: gray)],
                  expected: [27, 27, 155, 255])
        XCTAssertEqual(processor.encoderCount, 4)
    }

    func testLegacyInvertDefaultsToRGBAndLumaOnlyRetainsHue() throws {
        let legacy = """
        {"formatVersion":1,"effects":[{"id":"00000000-0000-0000-0000-000000000001","kindID":"invert",
        "enabled":true,"mix":1,"blendMode":0,"parameters":{}}]}
        """
        let decoded = try JSONDecoder().decode(FXChain.self, from: Data(legacy.utf8))
        try check(texture(), decoded.effects, expected: [223, 159, 63, 255])
        let luma = FXInstance(.invert, parameters: ["channel": .dropdown("Luma only")])
        try check(texture(), [luma], expected: [64, 128, 223, 255])
        try check(texture(pixel: [64, 64, 64, 255]), [luma], expected: [191, 191, 191, 255])
        try check(texture(pixel: [0, 0, 255, 255]), [luma], expected: [186, 186, 255, 255])
        try check(texture(pixel: [255, 255, 255, 255]), [luma], expected: [0, 0, 0, 255])
        XCTAssertEqual(processor.encoderCount, 5)
    }

    func testPosterizeUsesWholeLevelsIncludingEndpoints() throws {
        let input = try texture()
        try check(input, [FXInstance(.posterize)], expected: [51, 102, 204, 255])
        let two: [String: FXValue] = ["levels": .slider(2.4)]
        try check(input, [FXInstance(.posterize, parameters: two)], expected: [0, 0, 255, 255])
        try check(input, [FXInstance(.posterize, mix: 0.5, parameters: two)], expected: [16, 48, 224, 255])
        try check(input, [FXInstance(.posterize, parameters: ["levels": .slider(16)])],
                  expected: [34, 102, 187, 255])
        XCTAssertEqual(processor.encoderCount, 4)
    }

    func testLumaKeyPremultipliesSoftEdgesAndCanKeyEitherEnd() throws {
        let dark = try texture(pixel: [16, 32, 48, 255])
        let bright = try texture(pixel: [220, 192, 240, 255])
        let key = FXInstance(.lumaKey)
        let reversed = FXInstance(.lumaKey, parameters: ["invert": .toggle(true), "softness": .slider(0)])
        try check(dark, [key], expected: [0, 0, 0, 0])
        try check(bright, [key], expected: [220, 192, 240, 255])
        try check(dark, [reversed], expected: [16, 32, 48, 255])
        try check(bright, [reversed], expected: [0, 0, 0, 0])
        try check(dark, [FXInstance(.lumaKey, mix: 0.5)], expected: [8, 16, 24, 128])
        let soft = FXInstance(.lumaKey, parameters: ["threshold": .slider(Float(128) / 255), "softness": .slider(0.4)])
        try check(texture(pixel: [128, 128, 128, 255]), [soft], expected: [64, 64, 64, 128])
        try check(texture(pixel: [64, 64, 64, 128]), [soft], expected: [32, 32, 32, 64])
        XCTAssertEqual(processor.encoderCount, 7)
    }

    /// #136: the key goes by hue and saturation, so a dimmer green goes too,
    /// and what stays is unchanged unless Spill takes the key's hue out of it.
    func testChromaKeyRemovesTheKeyColorDownToAQuarterOfItsBrightness() throws {
        let key = FXInstance(.chromaKey)
        try check(try texture(pixel: [0, 255, 0, 255]), [key], expected: [0, 0, 0, 0])
        try check(try texture(pixel: [0, 64, 0, 255]), [key], expected: [0, 0, 0, 0])
        // An eighth of the key's brightness is half way into the 0.4...0.6 edge
        // (0.498), and a tenth is almost through it (0.592).
        try check(try texture(pixel: [0, 32, 0, 255]), [key], expected: [0, 16, 0, 124])
        try check(try texture(pixel: [0, 26, 0, 255]), [key], expected: [0, 26, 0, 254])
        try check(try texture(pixel: [200, 200, 200, 255]), [key], expected: [200, 200, 200, 255])
        try check(try texture(), [key], expected: bgra)
        try check(try texture(pixel: [0, 255, 0, 255]), [FXInstance(.chromaKey, mix: 0.5)], expected: [0, 128, 0, 128])

        // A studio green screen goes in shadow, lit brighter and in a hot spot
        // that clipping has washed out; what stands in front of it stays,
        // neutrals included, though their Cb-Cr distance from the key (0.356)
        // is less than the default tolerance.
        let screen = FXInstance(.chromaKey, parameters: ["keyColor": .color(SIMD4(0, 0.694, 0.251, 1))])
        let shades: [[UInt8]] = [[64, 177, 0, 255], [32, 89, 0, 255], [16, 44, 0, 255], [92, 255, 0, 255], [153, 255, 115, 255]]
        for shade in shades {
            try check(try texture(pixel: shade), [screen], expected: [0, 0, 0, 0])
        }
        for subject: [UInt8] in [[255, 255, 255, 255], [128, 128, 128, 255], [0, 0, 0, 255], [153, 179, 230, 255]] {
            try check(try texture(pixel: subject), [screen], expected: subject)
        }
        // Neutrals are as far as Tolerance + Softness reaches at 1.
        let wide = FXInstance(.chromaKey, parameters: ["tolerance": .slider(0.9), "softness": .slider(0.2)])
        try check(try texture(pixel: [200, 200, 200, 255]), [wide], expected: [100, 100, 100, 128])

        // Neutrals measure exactly 1, so at the edge of the widest hard key
        // every gray level stays, whatever float rounding does to its chroma.
        let ramp = try texture(width: 256)
        let levels = (0..<256).flatMap { level -> [UInt8] in [UInt8(level), UInt8(level), UInt8(level), 255] }
        ramp.replace(region: MTLRegionMake2D(0, 0, 256, 1), mipmapLevel: 0, withBytes: levels, bytesPerRow: 256 * 4)
        let hardest = FXInstance(.chromaKey, parameters: ["tolerance": .slider(1), "softness": .slider(0)])
        XCTAssertEqual(try readAllPixels(run(ramp, [hardest])), levels)

        // A dark violet is far more colorful than a shadow of this blue would
        // be, so it stays.
        let blue = FXInstance(.chromaKey, parameters: ["keyColor": .color(SIMD4(0.315, 0.325, 0.6, 1))])
        try check(try texture(pixel: [84, 15, 43, 255]), [blue], expected: [84, 15, 43, 255])

        // A dark key goes, and so does a brighter shade of it.
        let dark = FXInstance(.chromaKey, parameters: ["keyColor": .color(SIMD4(0, 0, 0.12, 1))])
        try check(try texture(pixel: [31, 0, 0, 255]), [dark], expected: [0, 0, 0, 0])
        try check(try texture(pixel: [51, 0, 0, 255]), [dark], expected: [0, 0, 0, 0])

        let off = FXInstance(.chromaKey, parameters: ["tolerance": .slider(0), "softness": .slider(0)])
        let input = try texture(pixel: [0, 255, 0, 255])
        XCTAssertTrue(try run(input, [off]) === input, "no tolerance and no softness keep every pixel")
    }

    func testChromaKeyInvertMatteAndSpill() throws {
        let green = try texture(pixel: [0, 255, 0, 255])
        let gray = try texture(pixel: [200, 200, 200, 255])
        let inverted = FXInstance(.chromaKey, parameters: ["invert": .toggle(true)])
        try check(green, [inverted], expected: [0, 255, 0, 255])
        try check(gray, [inverted], expected: [0, 0, 0, 0])

        let matte = FXInstance(.chromaKey, parameters: ["matte": .toggle(true)])
        try check(green, [matte], expected: [0, 0, 0, 255])
        try check(gray, [matte], expected: [255, 255, 255, 255])
        XCTAssertTrue(FXChain([FXInstance(.chromaKey)]).producesAlpha)
        XCTAssertFalse(FXChain([matte]).producesAlpha, "the matte is opaque")
        let none: [String: FXValue] = ["tolerance": .slider(0), "softness": .slider(0), "spill": .slider(0.5)]
        XCTAssertFalse(FXChain([FXInstance(.chromaKey, parameters: none)]).producesAlpha, "nothing goes")
        var all = none
        all["invert"] = .toggle(true)
        XCTAssertTrue(FXChain([FXInstance(.chromaKey, parameters: all)]).producesAlpha, "everything goes")

        // A green-tinted gray loses its tint and keeps its luma; a pink has
        // none of the key's hue. Inverted, what stays is the green itself,
        // which spill leaves alone.
        let tinted = try texture(pixel: [110, 130, 110, 255])
        let pink = try texture(pixel: [140, 77, 255, 255])
        let spill = FXInstance(.chromaKey, parameters: ["spill": .slider(1)])
        try check(tinted, [FXInstance(.chromaKey)], expected: [110, 130, 110, 255])
        try check(tinted, [spill], expected: [124, 124, 124, 255])
        try check(pink, [spill], expected: [140, 77, 255, 255])
        let invertedSpill = FXInstance(.chromaKey, parameters: ["spill": .slider(1), "invert": .toggle(true)])
        try check(green, [invertedSpill], expected: [0, 255, 0, 255])
    }

    func testKeyedBlackStaysTransparentThroughColorEffects() throws {
        let dark = try texture(pixel: [16, 32, 48, 255])
        let effects = [
            FXInstance(.duotone), FXInstance(.invert),
            FXInstance(.invert, parameters: ["channel": .dropdown("Luma only")]),
            FXInstance(.colorAdjust, parameters: ["brightness": .slider(0.5)]),
            FXInstance(.posterize)
        ]
        for effect in effects {
            try check(dark, [FXInstance(.lumaKey), effect], expected: [0, 0, 0, 0])
        }
        XCTAssertEqual(processor.encoderCount, effects.count * 2)
    }

    func testStackedKeysMeasureStraightLumaAndScaleCoverageOncePerKey() throws {
        let edge = try texture(pixel: [128, 128, 128, 255])
        var upper = FXInstance(.lumaKey, parameters: [
            "threshold": .slider(Float(128) / 255), "softness": .slider(0.4), "invert": .toggle(true)
        ])
        let lower = FXInstance(.lumaKey, parameters: ["threshold": .slider(Float(128) / 255), "softness": .slider(0.4)])
        // Each key keeps half of the original middle gray. Rounding the first
        // result to 8 bits changes the straight luma by less than one code.
        try check(edge, [lower, upper], expected: [32, 32, 32, 64])
        upper.parameters["threshold"] = .slider(0.75)
        try check(edge, [lower, upper], expected: [64, 64, 64, 128])
    }

    func testKeyerBlendsUseWetCoverageAndPreservePremultipliedEdges() throws {
        let dark = try texture(pixel: [16, 32, 48, 255])
        let edge = try texture(pixel: [128, 128, 128, 255])
        for (mode, gray) in [(FXBlendMode.add, UInt8(128)), (.multiply, 32), (.screen, 96)] {
            let key = FXInstance(.lumaKey, blendMode: mode, parameters: ["threshold": .slider(Float(128) / 255)])
            try check(dark, [key], expected: [0, 0, 0, 0])
            try check(edge, [key], expected: [gray, gray, gray, 128])
        }
        let translucent = try texture(pixel: [16, 48, 96, 128])
        try check(translucent, [FXInstance(.invert)], expected: [112, 80, 32, 128])
        try check(translucent, [FXInstance(.invert, blendMode: .add)], expected: [128, 128, 128, 128])
    }

    func testBlendModesAndEffectOrder() throws {
        let input = try texture()
        let add = FXInstance(.invert, blendMode: .add)
        try check(input, [add], expected: [255, 255, 255, 255])
        try check(input, [FXInstance(.invert, blendMode: .multiply)], expected: [28, 60, 47, 255])
        try check(input, [FXInstance(.invert, mix: 0.5, blendMode: .multiply)], expected: [30, 78, 120, 255])
        try check(input, [FXInstance(.invert, blendMode: .screen)], expected: [227, 195, 208, 255])
        try check(input, [add, FXInstance(.invert, enabled: false), FXInstance(.invert)],
                  expected: [0, 0, 0, 255])
        try check(input, [FXInstance(.invert), add], expected: [255, 255, 255, 255])
        XCTAssertEqual(processor.encoderCount, 8)
    }

    /// The modes shared with the Master layers, each over and under black and white too.
    func testSharedBlendModesMatchTheirFormulas() throws {
        // A Duotone of one color twice is that color everywhere.
        func paint(_ bgra: [UInt8], _ mode: FXBlendMode, mix: Float = 1) -> FXInstance {
            let color = SIMD4(Float(bgra[2]), Float(bgra[1]), Float(bgra[0]), 255) / 255
            return FXInstance(.duotone, mix: mix, blendMode: mode,
                              parameters: ["shadows": .color(color), "highlights": .color(color)])
        }
        for expected in SharedBlendExpectation.all {
            let mode = try XCTUnwrap(FXBlendMode(rawValue: UInt32(expected.mode.rawValue)))
            XCTAssertEqual(mode.title, expected.mode.title, "both lists number the modes alike")
            for (base, top, result) in expected.cases {
                try check(texture(pixel: base), [paint(top, mode)], expected: result)
            }
        }
        // Mix fades the blended color in, and coverage stays the input's.
        try check(texture(pixel: [32, 96, 192, 255]), [paint([192, 96, 224, 255], .difference, mix: 0.5)],
                  expected: [96, 48, 112, 255])
        try check(texture(pixel: [16, 48, 96, 128]), [paint([192, 96, 224, 255], .difference)],
                  expected: [80, 0, 16, 128])
        try check(texture(pixel: [0, 0, 0, 0]), [paint([255, 255, 255, 255], .divide)], expected: [0, 0, 0, 0])
    }

    func testSharedPipelinesAndPingPongReuseUntilResize() throws {
        let library = try FXPipelines.shared(device: device)
        XCTAssertTrue(try FXPipelines.shared(device: device) === library)
        let input = try texture()
        let invert = FXInstance(.invert)
        let first = try check(input, [invert], expected: [223, 159, 63, 255])
        let second = try check(input, [invert, invert], expected: bgra)
        XCTAssertFalse(first === second)
        let third = try check(input, [invert, invert, invert], expected: [223, 159, 63, 255])
        XCTAssertTrue(first === third)
        XCTAssertEqual(processor.textureCount, 2)
        let resized = try check(texture(width: 7), [invert, invert], expected: bgra)
        XCTAssertFalse(resized === second)
        XCTAssertEqual(resized.width, 7)
        XCTAssertEqual(processor.textureCount, 4)
    }

    func testInputPassesThroughUntilPipelinesFinishCompiling() throws {
        let loader = FXPipelines.Loader(device: device)
        processor = FXProcessor(loader: loader)
        let input = try texture()
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertFalse(processor.isReady)
        XCTAssertTrue(processor.process(input: input, chain: FXChain([FXInstance(.invert)]),
                                        targetTimestamp: 1, commandBuffer: buffer) === input)
        XCTAssertEqual(processor.encoderCount, 0)
        XCTAssertEqual(processor.textureCount, 0)
        loader.finish(.success(try FXPipelines.shared(device: device)))
        XCTAssertTrue(processor.isReady)
        try check(input, [FXInstance(.invert)], expected: [223, 159, 63, 255])

        let failed = FXPipelines.Loader(device: device)
        failed.finish(.failure(FXPipelines.SetupError.missingFunction("fxMissing")))
        XCTAssertFalse(FXProcessor(loader: failed).isReady)
    }

    func testReducedScratchPassesAndFinalMixAgainstOriginal() throws {
        let definition = FXDefinition(id: "test-composite", parameters: [
            FXParameter(id: "amount", kind: .slider(range: 0...1, default: 0.25)),
            FXParameter(id: "center", kind: .point(default: .zero))
        ], scratchFragments: Array(repeating: "fxTestScratch", count: 3),
           fragment: "fxTestComposite", animated: true)
        processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [definition]))
        let effect = FXInstance(definition, mix: 0.5, parameters: ["center": .point(SIMD2(0, 0.25))])
        let input = try texture(width: 8, height: 4)
        for _ in 0..<2 {
            let result = try check(input, [effect], expected: [40, 112, 105, 255])
            XCTAssertEqual(result.width, 8)
            XCTAssertEqual(result.height, 4)
        }
        XCTAssertEqual(processor.encoderCount, 8)
        XCTAssertEqual(processor.textureCount, 4)
    }

    private func feedbackProcessor() throws -> FXDefinition {
        let definition = FXDefinition(id: "test-history", fragment: "fxTestPrevious", needsPreviousFrame: true)
        processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [definition, .invert]))
        return definition
    }

    func testFeedbackKeepsItsOwnOutputBeforeInvertAndResetsOnBypassAndResize() throws {
        let feedback = FXInstance(try feedbackProcessor())
        let invert = FXInstance(.invert)
        let input = try texture()
        let other: [UInt8] = [80, 90, 100, 255]
        let changed = try texture(pixel: other)
        try check(input, [feedback, invert], expected: [223, 159, 63, 255])
        try check(changed, [feedback, invert], expected: [223, 159, 63, 255])
        try check(changed, [feedback], expected: bgra)
        XCTAssertEqual(processor.encoderCount, 5)
        XCTAssertEqual(processor.textureCount, 3)
        // Removal frees the history, so adding it back allocates again.
        try check(input, [], expected: bgra)
        try check(changed, [feedback], expected: other)
        XCTAssertEqual(processor.textureCount, 4)
        try check(texture(width: 3), [feedback], expected: bgra)
        XCTAssertEqual(processor.textureCount, 7)
    }

    /// A history left by a pause, such as a closed output window or an
    /// unloaded deck, never shows: Feedback starts again from its input.
    func testFeedbackStartsFreshAfterAPause() throws {
        let feedback = FXInstance(try feedbackProcessor())
        let input = try texture()
        let other: [UInt8] = [80, 90, 100, 255]
        let changed = try texture(pixel: other)
        try check(input, [feedback], expected: bgra, at: 10)
        try check(changed, [feedback], expected: bgra, at: 10.5)
        let allocated = processor.textureCount
        try check(changed, [feedback], expected: other, at: 12)
        try check(input, [feedback], expected: other, at: 12 + 1.0 / 60)
        XCTAssertEqual(processor.textureCount, allocated, "the old history is reused as storage")
    }

    func testFeedbackTrailsFollowInstanceIDsThroughReordering() throws {
        let definition = try feedbackProcessor()
        let a = FXInstance(definition)
        let b = FXInstance(definition)
        let input = try texture()
        let changed = try texture(pixel: [80, 90, 100, 255])
        // Seed A with the dry pixel and B with its inverse.
        try check(input, [a, FXInstance(.invert), b], expected: [223, 159, 63, 255])
        try check(changed, [b, a], expected: bgra)
        try check(changed, [a, b], expected: [223, 159, 63, 255])
        try check(changed, [b, a], expected: bgra)
        XCTAssertEqual(processor.textureCount, 4)
        XCTAssertEqual(processor.encoderCount, 9)
    }

    func testFeedbackLosesItsTrailOnRemovalDisableAndZeroMixWhileOtherStepsRun() throws {
        var feedback = FXInstance(try feedbackProcessor())
        let invert = FXInstance(.invert)
        let input = try texture()
        let other: [UInt8] = [80, 90, 100, 255]
        let changed = try texture(pixel: other)
        try check(input, [feedback], expected: bgra)
        try check(input, [invert], expected: [223, 159, 63, 255])
        try check(changed, [feedback], expected: other)
        feedback.enabled = false
        try check(input, [feedback, invert], expected: [223, 159, 63, 255])
        feedback.enabled = true
        try check(input, [feedback], expected: bgra)
        feedback.mix = 0
        XCTAssertFalse(FXChain([feedback]).isAnimated)
        try check(input, [feedback, invert], expected: [223, 159, 63, 255])
        feedback.mix = 1
        try check(changed, [feedback], expected: other)
        XCTAssertEqual(processor.encoderCount, 7)
        // Only the removal reallocated.
        XCTAssertEqual(processor.textureCount, 4)
    }

    func testRemovingFeedbackFreesItsStorageAndBypassKeepsIt() throws {
        let definition = try feedbackProcessor()
        var a = FXInstance(definition)
        var b = FXInstance(definition)
        let input = try texture()
        try check(input, [a, b], expected: bgra)
        XCTAssertEqual(processor.textureCount, 4)
        a.enabled = false
        b.mix = 0
        try check(input, [a, b, FXInstance(.invert)], expected: [223, 159, 63, 255])
        a.enabled = true
        b.mix = 1
        try check(input, [a, b], expected: bgra)
        XCTAssertEqual(processor.textureCount, 4)

        // Removing B, even while bypassed, frees one texture: a new Feedback allocates.
        b.enabled = false
        try check(input, [a, b], expected: bgra)
        try check(input, [a], expected: bgra)
        try check(input, [a, FXInstance(definition)], expected: bgra)
        XCTAssertEqual(processor.textureCount, 5)
        // An empty chain skips rendering but still frees every history.
        try check(input, [], expected: bgra)
        try check(input, [a, b], expected: bgra)
        XCTAssertEqual(processor.textureCount, 6)
    }

    // MARK: - Idle release (#140)

    /// Turning the only effect off and on again within `idleRelease` keeps
    /// the textures. Once no step has run for that long they are released,
    /// and the next ones are made off the render thread while the chain
    /// passes its input through.
    func testIdleTexturesAreReleasedAndTheNextOnesPreparedOffTheRenderThread() throws {
        let input = try texture()
        let inverted: [UInt8] = [223, 159, 63, 255]
        try check(input, [FXInstance(.invert)], expected: inverted, at: 12)
        let held = processor.heldBytes
        XCTAssertGreaterThan(held, 0)
        try check(input, [FXInstance(.invert, enabled: false)], expected: bgra, at: 41)
        try check(input, [FXInstance(.invert)], expected: inverted, at: 41.5)
        XCTAssertEqual(processor.textureCount, 2, "back on within the delay")
        let idle = 41.5 + FXProcessor.idleRelease
        try check(input, [], expected: bgra, at: idle - 0.01)
        XCTAssertEqual(processor.heldBytes, held)
        XCTAssertFalse(processor.isReleased)
        try check(input, [], expected: bgra, at: idle)
        XCTAssertEqual(processor.heldBytes, 0)
        XCTAssertTrue(processor.isReleased)

        XCTAssertTrue(try check(input, [FXInstance(.invert)], expected: bgra, at: 100) === input)
        XCTAssertEqual(processor.preparationCount, 1)
        processor.waitForPreparedTextures()
        try check(input, [FXInstance(.invert)], expected: inverted, at: 100 + 1.0 / 60)
        XCTAssertEqual(processor.textureCount, 2, "none made on the render thread")
        XCTAssertEqual(processor.preparationCount, 1)
        XCTAssertFalse(processor.isReleased)
        XCTAssertEqual(processor.heldBytes, held)
    }

    /// The prepared pair, pyramid and Feedback storage, with the mip levels
    /// Tile needs, draw what new textures draw.
    func testPreparedTexturesDrawLikeNewOnes() throws {
        let input = try customTexture(width: 16, height: 8) { x, y in [UInt8(x * 16), UInt8(y * 32), 128, 255] }
        let effects = [FXInstance(.feedback), FXInstance(.blur, parameters: ["radius": .slider(0.1)]),
                       FXInstance(.tile, parameters: ["columns": .slider(3)])]
        _ = try run(input, effects, time: 12)
        let made = processor.textureCount
        XCTAssertEqual(made, 5, "the pair, the pyramid and one history")
        _ = try run(input, [], time: 12 + FXProcessor.idleRelease)
        XCTAssertTrue(processor.isReleased)
        XCTAssertTrue(try run(input, effects, time: 100) === input)
        processor.waitForPreparedTextures()
        let prepared = try readAllPixels(run(input, effects, time: 100 + 1.0 / 60))
        XCTAssertEqual(processor.textureCount, made)

        processor = FXProcessor(device: device)
        let new = try readAllPixels(run(input, effects, time: 100 + 1.0 / 60))
        XCTAssertEqual(processor.textureCount, made)
        XCTAssertEqual(prepared, new)
    }

    /// The scratch pair of a step without a pyramid is prepared too, and goes with its effect.
    func testScratchPairsArePreparedAndFreedWithTheirEffect() throws {
        let input = try customTexture(width: 16, height: 8) { x, y in [UInt8(x * 16), UInt8(y * 32), 128, 255] }
        let effects = [FXInstance(.blur, parameters: ["radius": .slider(0.1)]), FXInstance(.countdown), FXInstance(.feedback)]
        _ = try run(input, effects, time: 12)
        let made = processor.textureCount
        XCTAssertEqual(made, 7, "the pair, the pyramid, the scratch pair and one history")
        let held = processor.heldBytes
        _ = try run(input, [], time: 12 + FXProcessor.idleRelease)
        XCTAssertTrue(processor.isReleased)
        XCTAssertTrue(try run(input, effects, time: 100) === input)
        processor.waitForPreparedTextures()
        _ = try run(input, effects, time: 100 + 1.0 / 60)
        XCTAssertEqual(processor.textureCount, made, "none made on the render thread")
        XCTAssertEqual(processor.heldBytes, held)

        _ = try run(input, [effects[0], effects[2]], time: 100 + 2.0 / 60)
        XCTAssertLessThan(processor.heldBytes, held)
        _ = try run(input, effects, time: 100 + 3.0 / 60)
        XCTAssertEqual(processor.textureCount, made + 2)
        XCTAssertEqual(processor.heldBytes, held)
    }

    /// A bypassed Feedback gets its storage when it first runs, after a
    /// release as before it.
    func testPreparingLeavesOutBypassedFeedback() throws {
        let input = try texture()
        let inverted: [UInt8] = [223, 159, 63, 255]
        let effects = [FXInstance(.feedback, enabled: false), FXInstance(.invert)]
        let off = effects.map { var effect = $0; effect.enabled = false; return effect }
        try check(input, effects, expected: inverted, at: 12)
        let held = processor.heldBytes
        try check(input, off, expected: bgra, at: 13)
        try check(input, off, expected: bgra, at: 13 + FXProcessor.idleRelease)
        XCTAssertTrue(processor.isReleased)
        try check(input, effects, expected: bgra, at: 100)
        processor.waitForPreparedTextures()
        try check(input, effects, expected: inverted, at: 100 + 1.0 / 60)
        XCTAssertEqual(processor.heldBytes, held)
    }

    func testAFailedPreparationMakesTheTexturesOnTheRenderThread() throws {
        let input = try texture()
        try check(input, [FXInstance(.invert)], expected: [223, 159, 63, 255], at: 12)
        try check(input, [], expected: bgra, at: 12 + FXProcessor.idleRelease)
        processor.preparationFailures = 1
        try check(input, [FXInstance(.invert)], expected: bgra, at: 100)
        processor.waitForPreparedTextures()
        try check(input, [FXInstance(.invert)], expected: [223, 159, 63, 255], at: 100 + 1.0 / 60)
        XCTAssertEqual(processor.textureCount, 4)
        XCTAssertEqual(processor.preparationCount, 1)
    }

    /// A frame of another size while the textures are being made starts
    /// again at that size.
    func testANewSizeWhilePreparingPreparesThatSize() throws {
        let input = try texture()
        let wide = try texture(width: 7)
        try check(input, [FXInstance(.invert)], expected: [223, 159, 63, 255], at: 12)
        try check(input, [], expected: bgra, at: 12 + FXProcessor.idleRelease)
        try check(input, [FXInstance(.invert)], expected: bgra, at: 100)
        XCTAssertTrue(try check(wide, [FXInstance(.invert)], expected: bgra, at: 100 + 1.0 / 60) === wide)
        XCTAssertEqual(processor.preparationCount, 2)
        processor.waitForPreparedTextures()
        let result = try check(wide, [FXInstance(.invert)], expected: [223, 159, 63, 255], at: 100 + 2.0 / 60)
        XCTAssertEqual(result.width, 7)
        XCTAssertEqual(processor.textureCount, 2)
    }

    /// Bypassed Echo keeps its ring like Feedback keeps its storage, until
    /// the chain has been idle long enough.
    func testAnIdleChainReleasesBypassedRingsToo() throws {
        let input = try texture()
        var echo = FXInstance(.echo)
        try check(input, [echo], expected: bgra, at: 12)
        processor.waitForFrameRings()
        try check(input, [echo], expected: bgra, at: 12 + 1.0 / 60)
        XCTAssertGreaterThan(processor.ringBytes, 0)
        echo.enabled = false
        try check(input, [echo], expected: bgra, at: 20)
        XCTAssertGreaterThan(processor.ringBytes, 0)
        try check(input, [echo], expected: bgra, at: 12 + 1.0 / 60 + FXProcessor.idleRelease)
        XCTAssertEqual(processor.ringBytes, 0)
        XCTAssertEqual(processor.heldBytes, 0)
    }

    private func clockDefinitions() throws -> (age: FXDefinition, clock: FXDefinition) {
        let age = FXDefinition(id: "test-age", fragment: "fxTestClock", needsPreviousFrame: true)
        let clock = FXDefinition(id: "test-clock", fragment: "fxTestClock", timeFromAppearance: true)
        processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [age, clock, .invert]))
        return (age, clock)
    }

    func testHistoryAgeIsTheTimeSinceTheLastWriteWhateverTheCallRate() throws {
        let definitions = try clockDefinitions()
        let feedback = FXInstance(definitions.age)
        let input = try texture()
        func age(at time: TimeInterval, _ effects: [FXInstance]? = nil) throws -> Double {
            let pixel = try readAllPixels(run(input, effects ?? [feedback], time: time))
            XCTAssertEqual(pixel[0], 0, "negative at \(time)")
            return Double(pixel[2]) / 255 * 0.2
        }
        XCTAssertEqual(try age(at: 10), 0)
        XCTAssertEqual(try age(at: 10 + 1.0 / 60), 1.0 / 60, accuracy: 0.0005)
        XCTAssertEqual(try age(at: 10 + 1.0 / 60 + 1.0 / 120), 1.0 / 120, accuracy: 0.0005)
        // A second display link slightly behind ages nothing, and the next
        // frame ages from the latest time written.
        XCTAssertEqual(try age(at: 10 + 1.0 / 60), 0)
        XCTAssertEqual(try age(at: 10 + 2.0 / 60), 1.0 / 120, accuracy: 0.0005)
        XCTAssertEqual(try age(at: 10.5), 0.1, accuracy: 0.0005, "a hitch bridges at most 0.1 s")
        XCTAssertEqual(try age(at: 12), 0, "a pause starts fresh")
        XCTAssertEqual(try age(at: 12 + 1.0 / 60), 1.0 / 60, accuracy: 0.0005)
        // Steps without history, and a Feedback coming back from bypass, read 0.
        XCTAssertEqual(try age(at: 13, [FXInstance(definitions.clock)]), 0)
        XCTAssertEqual(try age(at: 14), 0)
        XCTAssertEqual(try age(at: 14.05), 0.05, accuracy: 0.0005)
    }

    func testAppearanceClocksStartOnTheFirstDrawnFrame() throws {
        var effect = FXInstance(try clockDefinitions().clock)
        let input = try texture()
        func time(at time: TimeInterval, _ effects: [FXInstance]? = nil) throws -> Double {
            let pixel = try readAllPixels(run(input, effects ?? [effect], time: time))
            XCTAssertEqual(pixel[0], 0, "negative at \(time)")
            return Double(pixel[1]) / 255 * 4
        }
        XCTAssertEqual(try time(at: 100), 0)
        XCTAssertEqual(try time(at: 99.95), 0)
        XCTAssertEqual(try time(at: 101.5), 1.5, accuracy: 0.01)
        // Edits and reordering keep the clock running.
        effect.blendMode = .screen
        XCTAssertEqual(try time(at: 102, [FXInstance(.invert), effect]), 2, accuracy: 0.01)
        effect.blendMode = .normal

        // Bypass seen only through prepareHistory, as when a deck edit arrives
        // while the renderer skips this processor, still restarts it.
        effect.enabled = false
        processor.prepareHistory(for: FXChain([effect]))
        effect.enabled = true
        XCTAssertEqual(try time(at: 103), 0)
        XCTAssertEqual(try time(at: 103.25), 0.25, accuracy: 0.01)
        effect.mix = 0
        processor.prepareHistory(for: FXChain([effect]))
        effect.mix = 1
        XCTAssertEqual(try time(at: 104), 0)
        processor.prepareHistory(for: FXChain())
        XCTAssertEqual(try time(at: 105), 0)
        XCTAssertEqual(try time(at: 106), 1, accuracy: 0.01)
    }

    func testTransformIdentityScalePositionAspectRotationAndMix() throws {
        let tl: [UInt8] = [20, 40, 220, 255]
        let tr: [UInt8] = [40, 220, 20, 255]
        let bl: [UInt8] = [220, 60, 40, 255]
        let br: [UInt8] = [200, 200, 40, 255]
        let input = try quadTexture(width: 16, height: 8, tl: tl, tr: tr, bl: bl, br: br)

        let identity = try run(input, [FXInstance(.transform)])
        try assertPixel(identity, x: 2, y: 1, expected: tl)
        try assertPixel(identity, x: 13, y: 1, expected: tr)
        try assertPixel(identity, x: 2, y: 6, expected: bl)
        try assertPixel(identity, x: 13, y: 6, expected: br)

        let shrunk = try run(input, [FXInstance(.transform, parameters: ["scale": .slider(0.5)])])
        try assertPixel(shrunk, x: 0, y: 0, expected: [0, 0, 0, 0])
        try assertPixel(shrunk, x: 5, y: 2, expected: tl)

        let shrunkHalf = try run(input, [FXInstance(.transform, mix: 0.5, parameters: ["scale": .slider(0.5)])])
        try assertPixel(shrunkHalf, x: 0, y: 0, expected: [10, 20, 110, 128])

        let shifted = try run(input, [FXInstance(.transform, parameters: ["position": .point(SIMD2(0.75, 0.5))])])
        try assertPixel(shifted, x: 1, y: 1, expected: [0, 0, 0, 0])
        try assertPixel(shifted, x: 10, y: 1, expected: tl)

        // A 2× zoom panned to the bottom-left corner still covers every pixel.
        let zoomed = try run(input, [FXInstance(.transform, parameters: [
            "scale": .slider(2), "position": .point(SIMD2(1, 0))
        ])])
        try assertPixel(zoomed, x: 0, y: 1, expected: bl)
        try assertPixel(zoomed, x: 14, y: 7, expected: bl)

        // +90° clockwise on 2:1 aspect moves TL into TR and leaves wide sides transparent.
        let rotated = try run(input, [FXInstance(.transform, parameters: ["rotation": .slider(90)])])
        try assertPixel(rotated, x: 9, y: 2, expected: tl)
        try assertPixel(rotated, x: 15, y: 4, expected: [0, 0, 0, 0])
    }

    func testCropCutsEachSideAndMix() throws {
        let color: [UInt8] = [40, 120, 200, 255]
        let clear: [UInt8] = [0, 0, 0, 0]
        let input = try quadTexture(width: 16, height: 8, tl: color, tr: color, bl: color, br: color)
        func crop(_ sides: [String: Float], mix: Float = 1) throws -> MTLTexture {
            try run(input, [FXInstance(.crop, mix: mix, parameters: sides.mapValues { .slider($0) })])
        }

        // A quarter of each side in turn: the last pixel cut, and the first one kept beside it.
        let sides: [(String, cut: (Int, Int), kept: (Int, Int))] = [
            ("left", (3, 4), (4, 4)), ("right", (12, 4), (11, 4)), ("top", (8, 1), (8, 2)), ("bottom", (8, 6), (8, 5))
        ]
        for (side, cut, kept) in sides {
            let output = try crop([side: 0.25])
            try assertPixel(output, x: cut.0, y: cut.1, expected: clear)
            try assertPixel(output, x: kept.0, y: kept.1, expected: color)
        }

        // An edge in the middle of a pixel keeps half of it.
        try assertPixel(crop(["left": 2.5 / 16]), x: 2, y: 4, expected: [20, 60, 100, 128])

        // Where opposite sides meet or pass each other, nothing is left.
        for (left, right) in [(0.53, 0.47), (0.7, 0.7), (1, 0), (0, 1)] as [(Float, Float)] {
            let output = try crop(["left": left, "right": right])
            for x in 0..<16 { try assertPixel(output, x: x, y: 4, expected: clear) }
        }

        // Mix lets what was cut show through.
        try assertPixel(crop(["left": 0.25], mix: 0.5), x: 1, y: 4, expected: [20, 60, 100, 128])
    }

    func testMirrorModesAndMix() throws {
        let tl: [UInt8] = [20, 40, 220, 255]
        let tr: [UInt8] = [40, 220, 20, 255]
        let bl: [UInt8] = [220, 60, 40, 255]
        let br: [UInt8] = [200, 200, 40, 255]
        let input = try quadTexture(width: 8, height: 8, tl: tl, tr: tr, bl: bl, br: br)

        let lr = try run(input, [FXInstance(.mirror)])
        try assertPixel(lr, x: 1, y: 1, expected: tl)
        try assertPixel(lr, x: 6, y: 1, expected: tl)
        try assertPixel(lr, x: 1, y: 6, expected: bl)
        try assertPixel(lr, x: 6, y: 6, expected: bl)

        let tb = try run(input, [FXInstance(.mirror, parameters: ["mode": .dropdown("Top → Bottom")])])
        try assertPixel(tb, x: 1, y: 1, expected: tl)
        try assertPixel(tb, x: 6, y: 1, expected: tr)
        try assertPixel(tb, x: 1, y: 6, expected: tl)
        try assertPixel(tb, x: 6, y: 6, expected: tr)

        let quad = try run(input, [FXInstance(.mirror, parameters: ["mode": .dropdown("Quad")])])
        for (x, y) in [(1, 1), (6, 1), (1, 6), (6, 6)] {
            try assertPixel(quad, x: x, y: y, expected: tl)
        }

        let half = try run(input, [FXInstance(.mirror, mix: 0.5)])
        try assertPixel(half, x: 6, y: 1, expected: [30, 130, 120, 255])
    }

    func testKaleidoscopeWedgesAngleMixAndMirrorRepeatEdges() throws {
        let tl: [UInt8] = [20, 40, 220, 255]
        let tr: [UInt8] = [40, 220, 20, 255]
        let bl: [UInt8] = [220, 60, 40, 255]
        let br: [UInt8] = [200, 200, 40, 255]
        let square = try quadTexture(width: 16, height: 16, tl: tl, tr: tr, bl: bl, br: br)

        let defaultKaleido = try run(square, [FXInstance(.kaleidoscope)])
        try assertPixel(defaultKaleido, x: 2, y: 2, expected: br)

        let rotated = try run(square, [FXInstance(.kaleidoscope, parameters: [
            "segments": .slider(4), "angle": .slider(-90)
        ])])
        try assertPixel(rotated, x: 2, y: 2, expected: tr)

        let half = try run(square, [FXInstance(.kaleidoscope, mix: 0.5)])
        try assertPixel(half, x: 2, y: 2, expected: [110, 120, 130, 255])

        // Wide 2:1 frame rotated into vertical axis pushes sampleUV.y > 1; mirror-repeat keeps it opaque.
        let wide = try quadTexture(width: 16, height: 8, tl: tl, tr: tr, bl: bl, br: br)
        let edge = try run(wide, [FXInstance(.kaleidoscope, parameters: [
            "segments": .slider(4), "angle": .slider(90)
        ])])
        try assertPixel(edge, x: 14, y: 4, expected: bl)
    }

    func testTileIdentityRepeatMirrorAndMix() throws {
        let tl: [UInt8] = [20, 40, 220, 255]
        let tr: [UInt8] = [40, 220, 20, 255]
        let bl: [UInt8] = [220, 60, 40, 255]
        let br: [UInt8] = [200, 200, 40, 255]
        let input = try quadTexture(width: 8, height: 8, tl: tl, tr: tr, bl: bl, br: br)

        for mirror in [false, true] {
            let identity = try run(input, [FXInstance(.tile, parameters: [
                "columns": .slider(1), "rows": .slider(1), "mirror": .toggle(mirror)
            ])])
            try assertPixel(identity, x: 1, y: 1, expected: tl)
            try assertPixel(identity, x: 6, y: 6, expected: br)
        }

        let repeated = try run(input, [FXInstance(.tile)])
        try assertPixel(repeated, x: 0, y: 0, expected: tl)
        try assertPixel(repeated, x: 2, y: 0, expected: tr)
        try assertPixel(repeated, x: 4, y: 0, expected: tl)
        try assertPixel(repeated, x: 6, y: 0, expected: tr)

        let mirrored = try run(input, [FXInstance(.tile, parameters: ["mirror": .toggle(true)])])
        try assertPixel(mirrored, x: 4, y: 0, expected: tr)
        try assertPixel(mirrored, x: 7, y: 0, expected: tl)

        let half = try run(input, [FXInstance(.tile, mix: 0.5)])
        try assertPixel(half, x: 4, y: 0, expected: [30, 130, 120, 255])
    }

    func testWaveWarpIdentityDirectionTimeMirrorEdgesAndMix() throws {
        let tl: [UInt8] = [20, 40, 220, 255]
        let tr: [UInt8] = [40, 220, 20, 255]
        let bl: [UInt8] = [220, 60, 40, 255]
        let br: [UInt8] = [200, 200, 40, 255]
        let input = try quadTexture(width: 16, height: 16, tl: tl, tr: tr, bl: bl, br: br)

        let identity = try run(input, [FXInstance(.waveWarp, parameters: ["amount": .slider(0)])], time: 0)
        try assertPixel(identity, x: 5, y: 3, expected: tl)
        try assertPixel(identity, x: 10, y: 11, expected: br)

        let horizontal = try run(input, [FXInstance(.waveWarp, parameters: [
            "amount": .slider(0.25), "frequency": .slider(1), "speed": .slider(0), "direction": .dropdown("Horizontal")
        ])], time: 0)
        try assertPixel(horizontal, x: 5, y: 3, expected: tr)
        // Out-of-bounds right and left edges mirror-repeat instead of going transparent.
        try assertPixel(horizontal, x: 14, y: 3, expected: tr)
        try assertPixel(horizontal, x: 1, y: 11, expected: bl)

        // Half a cycle later (time = 0.5 at speed = 1), displacement reverses sign.
        let animated = try run(input, [FXInstance(.waveWarp, parameters: [
            "amount": .slider(0.25), "frequency": .slider(1), "speed": .slider(1), "direction": .dropdown("Horizontal")
        ])], time: 0.5)
        try assertPixel(animated, x: 10, y: 3, expected: tl)

        let vertical = try run(input, [FXInstance(.waveWarp, parameters: [
            "amount": .slider(0.25), "frequency": .slider(1), "speed": .slider(0), "direction": .dropdown("Vertical")
        ])], time: 0)
        try assertPixel(vertical, x: 3, y: 5, expected: bl)

        let half = try run(input, [FXInstance(.waveWarp, mix: 0.5, parameters: [
            "amount": .slider(0.25), "frequency": .slider(1), "speed": .slider(0)
        ])], time: 0)
        try assertPixel(half, x: 5, y: 3, expected: [30, 130, 120, 255])
    }

    private func displace(_ parameters: [String: FXValue], mix: Float = 1) -> FXInstance {
        FXInstance(.displace, mix: mix, parameters: ["source": .dropdown("Deck 2"), "amount": .slider(0.25)]
                   .merging(parameters) { $1 })
    }

    private func run(_ input: MTLTexture, _ effects: [FXInstance], sources: [Int: MTLTexture],
                     ownDeck: Int? = nil) throws -> MTLTexture {
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let result = processor.process(input: input, chain: FXChain(effects), targetTimestamp: FXProcessor.timeEpoch,
                                       commandBuffer: buffer, sources: sources, ownDeck: ownDeck)
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        return result
    }

    func testDisplaceMovesThePictureByTheSourceDecksLumaOrRedGreenAlongTheAngle() throws {
        let tl: [UInt8] = [20, 40, 220, 255]
        let tr: [UInt8] = [40, 220, 20, 255]
        let bl: [UInt8] = [220, 60, 40, 255]
        let br: [UInt8] = [200, 200, 40, 255]
        let input = try quadTexture(width: 16, height: 16, tl: tl, tr: tr, bl: bl, br: br)
        func source(_ pixel: [UInt8]) throws -> [Int: MTLTexture] { [2: try texture(width: 2, height: 2, pixel: pixel)] }
        let white = try source([255, 255, 255, 255])
        let black = try source([0, 0, 0, 255])

        // White moves the picture along the angle, right at 0°, by Amount
        // (a quarter of 16 pixels), and black the other way.
        try assertPixel(try run(input, [displace([:])], sources: white), x: 10, y: 3, expected: tl)
        try assertPixel(try run(input, [displace([:])], sources: black), x: 5, y: 3, expected: tr)
        // 90° is up.
        try assertPixel(try run(input, [displace(["angle": .slider(90)])], sources: white), x: 3, y: 5, expected: bl)
        // Mid gray and transparent areas move nothing.
        try assertPixel(try run(input, [displace([:])], sources: try source([128, 128, 128, 255])), x: 5, y: 3, expected: tl)
        let clear = try run(input, [displace([:])], sources: try source([0, 0, 0, 0]))
        try assertPixel(clear, x: 5, y: 3, expected: tl)
        try assertPixel(clear, x: 10, y: 3, expected: tr)

        // Red moves it right and green up, both turned by the angle. BGRA.
        let red = try source([128, 128, 255, 255])
        let green = try source([128, 255, 128, 255])
        let redGreen = FXValue.dropdown("Red/Green")
        try assertPixel(try run(input, [displace(["mode": redGreen])], sources: red), x: 10, y: 3, expected: tl)
        try assertPixel(try run(input, [displace(["mode": redGreen])], sources: green), x: 3, y: 5, expected: bl)
        try assertPixel(try run(input, [displace(["mode": redGreen, "angle": .slider(90)])], sources: red),
                        x: 3, y: 5, expected: bl)

        // Amount is a share of the height: on a wide frame the picture moves
        // as many pixels sideways as it would up.
        let wide = try customTexture(width: 32, height: 16) { x, _ in x < 16 ? tl : tr }
        let moved = try run(wide, [displace([:])], sources: white)
        try assertPixel(moved, x: 18, y: 8, expected: tl)
        try assertPixel(moved, x: 21, y: 8, expected: tr)

        let half = try run(input, [displace([:], mix: 0.5)], sources: white)
        try assertPixel(half, x: 10, y: 3, expected: [30, 130, 120, 255])
    }

    func testDisplaceReadsTheSourceByFrameUVAtAnySize() throws {
        let left: [UInt8] = [20, 40, 220, 255]
        let right: [UInt8] = [40, 220, 20, 255]
        let input = try customTexture(width: 16, height: 16) { x, _ in x < 8 ? left : right }
        // A 2 × 1 source, black on the left half and white on the right,
        // spread over the whole frame: the halves move apart, so near the
        // middle each side shows the other.
        let map = try customTexture(width: 2, height: 1) { x, _ in x == 0 ? [0, 0, 0, 255] : [255, 255, 255, 255] }
        let result = try run(input, [displace(["amount": .slider(0.4)])], sources: [2: map])
        try assertPixel(result, x: 6, y: 8, expected: right)
        try assertPixel(result, x: 9, y: 8, expected: left)
    }

    func testDisplaceOnItsOwnDeckReadsItsInputAndWithoutAPictureIsSkipped() throws {
        let white: [UInt8] = [255, 255, 255, 255]
        let black: [UInt8] = [0, 0, 0, 255]
        let input = try customTexture(width: 16, height: 16) { x, _ in x < 8 ? black : white }
        // Its own black half moves left, and the white half comes after it.
        let own = try run(input, [displace([:])], sources: [:], ownDeck: 2)
        try assertPixel(own, x: 5, y: 8, expected: white)
        // Only its own deck's number reads the input.
        let gray = try texture(width: 1, height: 1, pixel: [128, 128, 128, 255])
        try assertPixel(try run(input, [displace([:])], sources: [2: gray], ownDeck: 1), x: 5, y: 8, expected: black)

        // No picture: the step is left out, and the steps around it still
        // alternate their textures (Invert twice is the input).
        try assertPixel(try run(input, [displace([:])], sources: [:]), x: 5, y: 8, expected: black)
        let around = try run(input, [FXInstance(.invert), displace([:]), FXInstance(.invert)], sources: [:])
        try assertPixel(around, x: 5, y: 8, expected: black)
        try assertPixel(around, x: 12, y: 8, expected: white)
        let afterward = try run(input, [displace([:]), FXInstance(.invert)], sources: [3: gray])
        try assertPixel(afterward, x: 5, y: 8, expected: white)
    }

    func testPixelateIdentitySquareBlocksAndMix() throws {
        let base: [UInt8] = [20, 40, 220, 255]
        let topBlock: [UInt8] = [40, 220, 20, 255]
        let bottomBlock: [UInt8] = [220, 60, 40, 255]
        let input = try customTexture(width: 16, height: 8) { x, y in
            if (1...2).contains(x) && (1...2).contains(y) { return topBlock }
            if (1...2).contains(x) && (5...6).contains(y) { return bottomBlock }
            return base
        }

        let identity = try run(input, [FXInstance(.pixelate, parameters: ["size": .slider(0)])])
        try assertPixel(identity, x: 0, y: 0, expected: base)
        try assertPixel(identity, x: 1, y: 1, expected: topBlock)

        // On 16×8 (aspect 2), size 0.25 yields 4×4 square blocks.
        let pixelated = try run(input, [FXInstance(.pixelate, parameters: ["size": .slider(0.25)])])
        try assertPixel(pixelated, x: 0, y: 0, expected: topBlock)
        try assertPixel(pixelated, x: 3, y: 3, expected: topBlock)
        try assertPixel(pixelated, x: 0, y: 4, expected: bottomBlock)
        try assertPixel(pixelated, x: 3, y: 7, expected: bottomBlock)

        let half = try run(input, [FXInstance(.pixelate, mix: 0.5, parameters: ["size": .slider(0.25)])])
        try assertPixel(half, x: 0, y: 0, expected: [30, 130, 120, 255])
    }

    func testASCIIArtDrawsEachCellsToneAsInkInItsColor() throws {
        // At the largest size, cells are 6.4 pixels tall in a 64-pixel frame.
        func ascii(_ pixel: [UInt8], _ values: [String: FXValue]) throws -> [[UInt8]] {
            let input = try texture(width: 64, height: 64, pixel: pixel)
            let parameters = values.merging(["size": .slider(0.1), "characters": .dropdown("Blocks")]) { value, _ in value }
            let bytes = try readAllPixels(run(input, [FXInstance(.asciiArt, parameters: parameters)]))
            return stride(from: 0, to: bytes.count, by: 4).map { Array(bytes[$0..<$0 + 4]) }
        }
        // White fills every cell with the full block, edge to edge; black is a space.
        XCTAssertEqual(Set(try ascii([255, 255, 255, 255], [:])), [[255, 255, 255, 255]])
        XCTAssertEqual(Set(try ascii([0, 0, 0, 255], [:])), [[0, 0, 0, 255]])
        // Each tone takes a tenth of the range, so the top tenth draws the densest character.
        let standard: [String: FXValue] = ["characters": .dropdown("Standard")]
        XCTAssertEqual(try ascii([242, 242, 242, 255], standard), try ascii([255, 255, 255, 255], standard))
        XCTAssertNotEqual(try ascii([228, 228, 228, 255], standard), try ascii([255, 255, 255, 255], standard))
        XCTAssertEqual(Set(try ascii([255, 255, 255, 255], ["color": .dropdown("Green")])), [[102, 255, 51, 255]])
        // Inverted, a dark red has the most ink, drawn in its hue at full brightness.
        XCTAssertEqual(Set(try ascii([0, 0, 128, 255], ["invert": .toggle(true)])), [[0, 0, 255, 255]])
        // Inverted, black and near-black draw it in white, not in their noise's hue.
        XCTAssertEqual(Set(try ascii([0, 0, 0, 255], ["invert": .toggle(true)])), [[255, 255, 255, 255]])
        for pixel in try Set(ascii([3, 1, 2, 255], ["invert": .toggle(true)])) {
            XCTAssertGreaterThan(pixel.min() ?? 0, 230, "\(pixel)")
        }
        // Inverted, white is a space, with half the picture behind it.
        XCTAssertEqual(Set(try ascii([255, 255, 255, 255], ["invert": .toggle(true), "background": .slider(0.5)])),
                       [[128, 128, 128, 255]])
        // Behind spaces, the whole picture shows with its own alpha, even in
        // cells that are half transparent.
        let keyed = try customTexture(width: 64, height: 64) { x, y in
            (x + y).isMultiple(of: 2) ? [20, 20, 20, 255] : [0, 0, 0, 0]
        }
        XCTAssertEqual(try readAllPixels(run(keyed, [FXInstance(.asciiArt, parameters: ["background": .slider(1)])])),
                       try readAllPixels(keyed))

        // Each cell reads its mean, so a fine pattern draws as its flat mean does.
        let pattern = try customTexture(width: 64, height: 64) { x, y in
            (x + y).isMultiple(of: 2) ? [128, 128, 128, 255] : [192, 192, 192, 255]
        }
        let flat = try texture(width: 64, height: 64, pixel: [160, 160, 160, 255])
        for characters in ["Standard", "Blocks", "Binary"] {
            let effect = FXInstance(.asciiArt, parameters: ["size": .slider(0.1), "characters": .dropdown(characters)])
            let drawn = try readAllPixels(run(pattern, [effect]))
            XCTAssertNotEqual(Set(drawn).count, 1, characters)
            XCTAssertEqual(drawn, try readAllPixels(run(flat, [effect])), characters)
        }
    }

    func testASCIIGlyphsAreSortedByInkAndSpreadOverTheTones() {
        for (set, glyphs) in zip(FXASCIIAtlas.sets, FXASCIIAtlas.glyphs()) {
            XCTAssertEqual(Set(glyphs.map(\.character)), Set(set.characters), set.name)
            XCTAssertEqual(glyphs.first?.character, " ", set.name)
            XCTAssertEqual(glyphs.map(\.ink), glyphs.map(\.ink).sorted(), set.name)
            let shown = (0..<Int(FX_ASCII_TONES)).map { FXASCIIAtlas.character(forTone: $0, count: glyphs.count) }
            XCTAssertEqual(shown, shown.sorted(), set.name)
            XCTAssertEqual(Set(shown), Set(glyphs.indices), "\(set.name) shows every character")
        }
        let block = FXASCIIAtlas.glyphs()[1].last
        XCTAssertEqual(block?.character, "█")
        XCTAssertEqual(block?.pixels.allSatisfy { $0 == 255 }, true, "the full block fills its cell")
    }

    func testASCIIGlyphMipsKeepTheLeftoverRowAndColumn() {
        XCTAssertEqual(FXASCIIAtlas.halve([0, 0, 255], (3, 1)).0, [85])
        XCTAssertEqual(FXASCIIAtlas.halve([0, 0, 255], (1, 3)).0, [85])
        XCTAssertEqual(FXASCIIAtlas.halve([10, 20, 30, 40, 50, 60, 70, 80, 90, 100], (5, 2)).0, [40, 65])
        let full = FXASCIIAtlas.halve([UInt8](repeating: 0, count: 4 * 4) + [255, 255, 255, 255], (4, 5))
        XCTAssertEqual(full.0, [0, 0, 85, 85])
        XCTAssertTrue(full.1 == (2, 2))
    }

    func testHalftoneKeepsBlackWhiteAndMeanToneInEveryModeAndShape() throws {
        // 256 pixels tall at the largest dots: 10 cells, enough for a mean.
        let white = try texture(width: 256, height: 256, pixel: [255, 255, 255, 255])
        let black = try texture(width: 256, height: 256, pixel: [0, 0, 0, 255])
        let clear = try texture(width: 256, height: 256, pixel: [0, 0, 0, 0])
        // Light grays need the circle past its cell's sides, toward the corners.
        let grays = try [64, 128, 192, 230].map { level in
            (level, try texture(width: 256, height: 256, pixel: [UInt8(level), UInt8(level), UInt8(level), 255]))
        }
        for mode in ["Mono", "CMYK", "RGB"] {
            for shape in ["Circle", "Line", "Square"] {
                let halftone = FXInstance(.halftone, parameters: [
                    "size": .slider(0.1), "mode": .dropdown(mode), "shape": .dropdown(shape)
                ])
                let name = "\(mode) \(shape)"
                XCTAssertEqual(Set(try readAllPixels(run(white, [halftone]))), [255], name)
                XCTAssertEqual(Set(try readAllPixels(run(black, [halftone]))), [0, 255], name)
                XCTAssertEqual(Set(try readAllPixels(run(clear, [halftone]))), [0], name)
                for (level, gray) in grays {
                    let bytes = try readAllPixels(run(gray, [halftone]))
                    for channel in 0..<3 {
                        let values = stride(from: channel, to: bytes.count, by: 4).map { Double(bytes[$0]) }
                        XCTAssertEqual(values.reduce(0, +) / Double(values.count), Double(level), accuracy: 6,
                                       "\(name) \(level) channel \(channel)")
                    }
                }
            }
        }
        // However wide the soft edge, a nearly black or white cell keeps its
        // mean: a dot or hole smaller than the edge does not spread over it.
        for level in [2, 253] {
            let input = try texture(width: 256, height: 256, pixel: [UInt8(level), UInt8(level), UInt8(level), 255])
            for mode in ["Mono", "CMYK", "RGB"] {
                for (size, softness) in [(0.1, 1), (0.005, 0)] as [(Float, Float)] {
                    let halftone = FXInstance(.halftone, parameters: [
                        "size": .slider(size), "softness": .slider(softness), "mode": .dropdown(mode)
                    ])
                    let bytes = try readAllPixels(run(input, [halftone]))
                    let values = bytes.indices.filter { $0 % 4 != 3 }.map { Double(bytes[$0]) }
                    XCTAssertEqual(values.reduce(0, +) / Double(values.count), Double(level), accuracy: 1.5,
                                   "\(mode) \(level) size \(size) softness \(softness)")
                }
            }
        }
        // Each dot is sized for its cell's mean, so a fine pattern prints as
        // its flat mean does.
        let pattern = try customTexture(width: 256, height: 256) { x, y in
            (x + y).isMultiple(of: 2) ? [64, 128, 192, 255] : [192, 128, 64, 255]
        }
        let flat = try texture(width: 256, height: 256, pixel: [128, 128, 128, 255])
        for mode in ["Mono", "CMYK", "RGB"] {
            let halftone = FXInstance(.halftone, parameters: ["size": .slider(0.1), "mode": .dropdown(mode)])
            XCTAssertEqual(try readAllPixels(run(pattern, [halftone])), try readAllPixels(run(flat, [halftone])), mode)
        }
        // Primaries print and add as themselves.
        let red = try texture(width: 64, height: 64, pixel: [0, 0, 255, 255])
        let cyan = try texture(width: 64, height: 64, pixel: [255, 255, 0, 255])
        for mode in ["CMYK", "RGB"] {
            let halftone = FXInstance(.halftone, parameters: ["mode": .dropdown(mode)])
            XCTAssertEqual(Set(try readAllPixels(run(red, [halftone]))), [0, 255], mode)
            try assertPixel(run(red, [halftone]), x: 10, y: 10, expected: [0, 0, 255, 255], accuracy: 0)
            try assertPixel(run(cyan, [halftone]), x: 10, y: 10, expected: [255, 255, 0, 255], accuracy: 0)
        }
    }

    func testStylizeEffectsSkipTheirDryReadOnlyWhereItCannotShow() throws {
        let input = try customTexture(width: 72, height: 40) { x, y in
            [UInt8(x * 3), UInt8(y * 6), UInt8((x + 2 * y) * 2 % 256), 255]
        }
        let dry = try readAllPixels(input)
        let effects: [(FXDefinition, [String: FXValue])] = [
            (.asciiArt, ["size": .slider(0.1)]),
            (.halftone, ["size": .slider(0.1), "mode": .dropdown("CMYK")])
        ]
        for (definition, values) in effects {
            func effect(mix: Float = 1) -> FXInstance { FXInstance(definition, mix: mix, parameters: values) }
            let wet = try readAllPixels(run(input, [effect()]))
            XCTAssertNotEqual(wet, dry)
            // Glyph edges take any value, so a few can round the other way.
            let nearlyWet = try readAllPixels(run(input, [effect(mix: Float(1).nextDown)]))
            let half = try readAllPixels(run(input, [effect(mix: 0.5)]))
            for index in dry.indices {
                XCTAssertEqual(Int(nearlyWet[index]), Int(wet[index]), accuracy: 1, "\(definition.id) byte \(index)")
            }
            for index in dry.indices where index % 4 != 3 {
                XCTAssertEqual(Int(half[index]), (Int(dry[index]) + Int(wet[index]) + 1) / 2, accuracy: 1,
                               "\(definition.id) byte \(index)")
            }
        }
    }

    func testStylizeSizeSlidersNeverAllocate() throws {
        let input = try texture(width: 640, height: 360, pixel: bgra)
        _ = try run(input, [FXInstance(.asciiArt), FXInstance(.halftone)])
        let allocated = processor.textureCount
        for size in [0.005, 0.013, 0.05, 0.1] as [Float] {
            _ = try run(input, [FXInstance(.asciiArt, parameters: ["size": .slider(size)]),
                                FXInstance(.halftone, parameters: ["size": .slider(size)])])
        }
        XCTAssertEqual(processor.textureCount, allocated)
    }

    func testGeometryEffectsMatchAcrossResolutions() throws {
        func gradient(width: Int, height: Int) throws -> MTLTexture {
            try customTexture(width: width, height: height) { x, y in
                let u = (Float(x) + 0.5) / Float(width)
                let v = (Float(y) + 0.5) / Float(height)
                return [
                    UInt8((u * 255).rounded()),
                    UInt8((v * 255).rounded()),
                    UInt8(((u * 0.5 + v * 0.5) * 255).rounded()),
                    255
                ]
            }
        }
        let low = try gradient(width: 64, height: 36)
        let high = try gradient(width: 128, height: 72)
        let effects: [FXInstance] = [
            FXInstance(.transform, parameters: [
                "position": .point(SIMD2(0.6, 0.45)), "scale": .slider(0.75), "rotation": .slider(35)
            ]),
            FXInstance(.crop, parameters: ["left": .slider(0.1), "bottom": .slider(0.2)]),
            FXInstance(.mirror, parameters: ["mode": .dropdown("Quad")]),
            FXInstance(.kaleidoscope, parameters: [
                "segments": .slider(5), "angle": .slider(25), "center": .point(SIMD2(0.45, 0.55))
            ]),
            FXInstance(.tile, parameters: ["columns": .slider(3), "rows": .slider(2), "mirror": .toggle(true)]),
            FXInstance(.waveWarp, parameters: [
                "amount": .slider(0.08), "frequency": .slider(3), "speed": .slider(1), "direction": .dropdown("Horizontal")
            ]),
            FXInstance(.pixelate, parameters: ["size": .slider(0.1)])
        ]
        // Sample interior points away from hard block/tile seams.
        let probes: [(Int, Int)] = [(2, 2), (18, 8), (34, 14), (50, 26), (10, 31)]
        for effect in effects {
            let lowOut = try readAllPixels(run(low, [effect], time: 1.25))
            let highOut = try readAllPixels(run(high, [effect], time: 1.25))
            for (lx, ly) in probes {
                let lowIdx = (ly * 64 + lx) * 4
                let highIdx = ((ly * 2) * 128 + (lx * 2)) * 4
                for c in 0..<4 {
                    XCTAssertEqual(Int(lowOut[lowIdx + c]), Int(highOut[highIdx + c]), accuracy: 4,
                                   "Mismatch for \(effect.kindID) at (\(lx),\(ly)) channel \(c)")
                }
            }
        }
    }

    func testTileAndShrunkTransformAverageAOnePixelCheckerboard() throws {
        let input = try customTexture(width: 64, height: 64) { x, y in
            (x + y).isMultiple(of: 2) ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        let gray: [UInt8] = [128, 128, 128, 255]
        for mirror in [false, true] {
            let tiled = try run(input, [FXInstance(.tile, parameters: [
                "columns": .slider(8), "rows": .slider(8), "mirror": .toggle(mirror)
            ])])
            // Seams at multiples of 8, their neighbours and tile interiors.
            for (x, y) in [(0, 0), (7, 8), (8, 7), (8, 8), (12, 13), (31, 32), (63, 63)] {
                try assertPixel(tiled, x: x, y: y, expected: gray, accuracy: 2)
            }
        }

        let shrunk = try run(input, [FXInstance(.transform, parameters: ["scale": .slider(0.25)])])
        for (x, y) in [(25, 25), (30, 33), (38, 38)] {
            try assertPixel(shrunk, x: x, y: y, expected: gray, accuracy: 2)
        }
        try assertPixel(shrunk, x: 4, y: 4, expected: [0, 0, 0, 0], accuracy: 0)
    }

    func testTileSeamsMatchTileInteriors() throws {
        let flat: [UInt8] = [30, 140, 200, 255]
        let flatInput = try texture(width: 48, height: 48, pixel: flat)
        for mirror in [false, true] {
            let tiled = try readAllPixels(run(flatInput, [FXInstance(.tile, parameters: [
                "columns": .slider(4), "rows": .slider(4), "mirror": .toggle(mirror)
            ])]))
            for (x, y) in [(11, 5), (12, 5), (5, 11), (5, 12), (11, 12), (24, 24), (6, 6)] {
                let index = (y * 48 + x) * 4
                XCTAssertEqual(Array(tiled[index..<index + 4]), flat, "mirror \(mirror) at (\(x),\(y))")
            }
        }

        // 9-pixel tiles put some seams inside a 2 × 2 shading quad, where
        // derivatives of fract() would jump. Every tile must still match.
        let gradient = try customTexture(width: 36, height: 36) { x, y in
            [UInt8(x * 7), UInt8(y * 7), UInt8((x + y) * 3), 255]
        }
        let repeated = try readAllPixels(run(gradient, [FXInstance(.tile, parameters: [
            "columns": .slider(4), "rows": .slider(4)
        ])]))
        let mirrored = try readAllPixels(run(gradient, [FXInstance(.tile, parameters: [
            "columns": .slider(4), "rows": .slider(4), "mirror": .toggle(true)
        ])]))
        func assertSame(_ pixels: [UInt8], _ a: (Int, Int), _ b: (Int, Int), line: UInt = #line) {
            for channel in 0..<4 {
                XCTAssertEqual(Int(pixels[(a.1 * 36 + a.0) * 4 + channel]),
                               Int(pixels[(b.1 * 36 + b.0) * 4 + channel]), accuracy: 1,
                               "\(a) vs \(b) channel \(channel)", line: line)
            }
        }
        for y in [0, 4, 8, 9, 17, 26, 35] {
            for x in 0..<27 { assertSame(repeated, (x, y), (x + 9, y)) }
            for x in 0..<9 { assertSame(mirrored, (x, y), (17 - x, y)) }
        }
        for x in [0, 8, 9, 20] {
            for y in 0..<27 { assertSame(repeated, (x, y), (x, y + 9)) }
        }
    }

    /// #128: Tile skips its dry read at Normal and full Mix. That must match a
    /// Mix just under 1, which still reads it, and other Mixes and blend modes
    /// must still combine the input. Codes in steps of 4 keep the filtered
    /// values off half codes, where the two Mixes could round apart.
    func testTileWithoutItsDryReadMatchesTheDryPath() throws {
        let input = try customTexture(width: 36, height: 20) { x, y in
            [UInt8(x * 16 % 256), UInt8(y * 12), UInt8((x + 3 * y) * 8 % 256), 255]
        }
        let dry = try readAllPixels(input)
        for mirror in [false, true] {
            func tile(mix: Float = 1, blendMode: FXBlendMode = .normal) -> FXInstance {
                FXInstance(.tile, mix: mix, blendMode: blendMode, parameters: [
                    "columns": .slider(3), "rows": .slider(2), "mirror": .toggle(mirror)
                ])
            }
            let wet = try readAllPixels(run(input, [tile()]))
            XCTAssertNotEqual(wet, dry)
            XCTAssertEqual(wet, try readAllPixels(run(input, [tile(mix: Float(1).nextDown)])), "mirror \(mirror)")
            let half = try readAllPixels(run(input, [tile(mix: 0.5)]))
            let added = try readAllPixels(run(input, [tile(blendMode: .add)]))
            for index in dry.indices where index % 4 != 3 {
                XCTAssertEqual(Int(half[index]), (Int(dry[index]) + Int(wet[index]) + 1) / 2, accuracy: 1,
                               "mirror \(mirror) byte \(index)")
                XCTAssertEqual(Int(added[index]), min(Int(dry[index]) + Int(wet[index]), 255), accuracy: 1,
                               "mirror \(mirror) byte \(index)")
            }
        }
    }

    func testNonSquareTilesKeepTheShortAxisSharpAndFilterTheLongOne() throws {
        let rows = try customTexture(width: 48, height: 32) { _, y in
            y.isMultiple(of: 2) ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        let columns = try customTexture(width: 48, height: 32) { x, _ in
            x.isMultiple(of: 2) ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        for count in [3, 16] {
            let tile = [FXInstance(.tile, parameters: ["columns": .slider(Float(count)), "rows": .slider(1)])]
            // Rows map 1:1, so one-pixel lines stay black and white.
            let sharp = try readAllPixels(run(rows, tile))
            // Columns shrink count times. Point sampling would hit only odd or
            // only even columns at 3 × 1 and alias to pure black and white.
            let averaged = try readAllPixels(run(columns, tile))
            for y in [0, 1, 6, 17, 31] {
                for x in [0, 1, 2, 7, 15, 16, 30, 47] {
                    let index = (y * 48 + x) * 4
                    XCTAssertEqual(Int(sharp[index]), y.isMultiple(of: 2) ? 0 : 255, accuracy: 4,
                                   "\(count) × 1 rows at (\(x),\(y))")
                    XCTAssertTrue((64...192).contains(Int(averaged[index])),
                                  "\(count) × 1 columns at (\(x),\(y)): \(averaged[index])")
                }
            }
        }
    }

    func testFirstStepGeneratesMipsInPlaceOnAMipmappedInput() throws {
        var seed: UInt32 = 11
        let plain = try customTexture(width: 64, height: 40) { _, _ in
            seed = seed &* 1664525 &+ 1013904223
            return [UInt8(seed >> 24), UInt8((seed >> 16) & 255), UInt8((seed >> 8) & 255), 255]
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 64, height: 40, mipmapped: true
        )
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .renderTarget]
        let mipmapped = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let fill = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(fill.makeBlitCommandEncoder())
        blit.copy(from: plain, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: 64, height: 40, depth: 1),
                  to: mipmapped, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        blit.endEncoding()
        fill.commit()
        fill.waitUntilCompleted()

        for effect in [
            FXInstance(.tile, parameters: ["columns": .slider(3), "rows": .slider(2), "mirror": .toggle(true)]),
            FXInstance(.transform, parameters: ["scale": .slider(0.6), "rotation": .slider(20)])
        ] {
            let (copies, mips, encoders) = (processor.copyCount, processor.mipmapCount, processor.encoderCount)
            let copied = try readAllPixels(run(plain, [effect]))
            XCTAssertEqual(processor.copyCount - copies, 1, effect.kindID)
            XCTAssertEqual(processor.encoderCount - encoders, 2, effect.kindID)
            let inPlace = try readAllPixels(run(mipmapped, [effect]))
            XCTAssertEqual(processor.copyCount - copies, 1, effect.kindID)
            XCTAssertEqual(processor.encoderCount - encoders, 3, effect.kindID)
            XCTAssertEqual(processor.mipmapCount - mips, 2, effect.kindID)
            XCTAssertEqual(copied, inPlace, effect.kindID)
        }
    }

    func testMipWorkRunsOnlyPastThresholdsAndMipsAreAllocatedPerChain() throws {
        let input = try texture(width: 32, height: 16, pixel: bgra)
        func mipmaps(_ effects: [FXInstance]) throws -> (count: Int, encoders: Int, output: MTLTexture) {
            let (mips, encoders) = (processor.mipmapCount, processor.encoderCount)
            let output = try run(input, effects)
            return (processor.mipmapCount - mips, processor.encoderCount - encoders, output)
        }

        // Chains without a mip-capable effect never get mip levels.
        XCTAssertEqual(try mipmaps([FXInstance(.invert)]).output.mipmapLevelCount, 1)
        XCTAssertEqual(processor.textureCount, 2)

        // Below the threshold: mipmapped textures, but no mip or copy work.
        for effect in [
            FXInstance(.tile, parameters: ["columns": .slider(1), "rows": .slider(1)]),
            FXInstance(.transform),
            FXInstance(.transform, parameters: ["scale": .slider(2)])
        ] {
            let result = try mipmaps([effect])
            XCTAssertEqual(result.count, 0, effect.kindID)
            XCTAssertEqual(result.encoders, 1, effect.kindID)
            XCTAssertGreaterThan(result.output.mipmapLevelCount, 1)
        }
        XCTAssertEqual(processor.textureCount, 4)

        // Crossing the threshold only adds per-frame work. As the first step,
        // the external input is drawn into a pair texture before its mips.
        for effect in [
            FXInstance(.tile, parameters: ["columns": .slider(2), "rows": .slider(1)]),
            FXInstance(.transform, parameters: ["scale": .slider(0.5)])
        ] {
            let first = try mipmaps([effect])
            XCTAssertEqual(first.count, 1, effect.kindID)
            XCTAssertEqual(first.encoders, 2, effect.kindID)
            let later = try mipmaps([FXInstance(.invert, mix: 0.5), effect])
            XCTAssertEqual(later.count, 1, effect.kindID)
            XCTAssertEqual(later.encoders, 2, effect.kindID)
        }
        XCTAssertEqual(processor.textureCount, 4)

        // A bypassed mip-capable effect keeps the allocation, so turning it
        // back on or dragging its mix never allocates.
        _ = try mipmaps([FXInstance(.invert), FXInstance(.tile, enabled: false)])
        _ = try mipmaps([FXInstance(.invert), FXInstance(.tile, mix: 0.3)])
        XCTAssertEqual(processor.textureCount, 4)
    }

    func testPyramidLevelsFollowFrameHeightAndNeverAllocateWhileTheyChange() throws {
        let definition = FXDefinition(id: "test-pyramid", parameters: [
            FXParameter(id: "texel", kind: .slider(range: 0...1, default: 0))
        ], scratchFragments: ["fxTestPyramidDown", "fxTestPyramidLevel"],
           fragment: "fxTestPyramidFinal", pyramidTexelWhen: { $0.float("texel") })
        processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [definition, .invert]))
        // Level 0 holds 100×60 inside the margin, 256×192 in all. Stripes are 20 pixels wide.
        func stripes(width: Int, height: Int) throws -> MTLTexture {
            try customTexture(width: width, height: height) { x, _ in [0, 0, UInt8(x * 200 / width / 20 * 25), 255] }
        }
        let input = try stripes(width: 200, height: 120)
        func level(_ texelPixels: Float, input: MTLTexture) throws -> (level: Int, reductions: Int, output: MTLTexture) {
            let reductions = processor.reduceCount
            let texel = texelPixels / Float(input.height)
            let output = try run(input, [FXInstance(definition, parameters: ["texel": .slider(texel)])])
            let pixels = try readAllPixels(output)
            return (Int((Float(pixels[0]) / 255 * 8).rounded()), processor.reduceCount - reductions, output)
        }

        // Level n texels span 2 << n frame pixels, n reductions from level 0.
        for (texel, expected) in [(0, 0), (1.9, 0), (2.1, 1), (3.9, 1), (4.1, 2), (60, 5), (65, 6), (1000, 6)]
            as [(Float, Int)] {
            let result = try level(texel, input: input)
            XCTAssertEqual(result.level, expected, "texel \(texel)")
            XCTAssertEqual(result.reductions, expected, "texel \(texel)")
        }
        XCTAssertEqual(processor.textureCount, 4)

        // Up to level 1, every stripe center reads only its own stripe, but
        // only if the margin is mapped out.
        for texel in [0, 2.1] as [Float] {
            let pixels = try readAllPixels(level(texel, input: input).output)
            for stripe in 0..<10 {
                let offset = (60 * 200 + stripe * 20 + 10) * 4
                XCTAssertEqual(Int(pixels[offset + 2]), stripe * 25, accuracy: 1, "texel \(texel) stripe \(stripe)")
            }
        }

        // The same fraction of a frame twice as tall is one level deeper.
        XCTAssertEqual(try level(8.2, input: stripes(width: 400, height: 240)).level, 3)
        XCTAssertEqual(try level(4.1, input: input).level, 2)
        XCTAssertEqual(processor.textureCount, 12)

        // A bypassed pyramid effect keeps the pyramid. A chain without one
        // releases it, so adding the effect back allocates once.
        _ = try run(input, [FXInstance(.invert), FXInstance(definition, enabled: false)])
        XCTAssertEqual(processor.textureCount, 12)
        _ = try run(input, [FXInstance(.invert)])
        _ = try level(4.1, input: input)
        XCTAssertEqual(processor.textureCount, 14)
    }

    // MARK: Blur · Light

    private func blur(_ radius: Float) -> FXInstance { FXInstance(.blur, parameters: ["radius": .slider(radius)]) }

    private func step(width: Int, height: Int, edge: Int, _ before: [UInt8], _ after: [UInt8],
                      vertical: Bool = true) throws -> MTLTexture {
        try customTexture(width: width, height: height) { x, y in (vertical ? x : y) < edge ? before : after }
    }

    private func largestDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
    }

    func testBlurAtZeroSkipsTheStepAndOtherRadiiRunFourPassesPlusReductions() throws {
        let input = try texture(width: 640, height: 360, pixel: bgra)
        XCTAssertTrue(try run(input, [blur(0)]) === input)
        XCTAssertEqual(processor.encoderCount, 0)
        // Sigma 0.18, 3.6 and 36 pixels: level 3 has texels of 16 ≥ 36 / 3.
        for (radius, reductions) in [(0.0005, 0), (0.01, 0), (0.1, 3)] as [(Float, Int)] {
            let (encoders, reduced) = (processor.encoderCount, processor.reduceCount)
            _ = try run(input, [blur(radius)])
            XCTAssertEqual(processor.reduceCount - reduced, reductions, "radius \(radius)")
            XCTAssertEqual(processor.encoderCount - encoders, 4 + reductions, "radius \(radius)")
        }
    }

    func testBlurUnderOtherBlendModesIsContinuousAtZero() throws {
        let input = try customTexture(width: 640, height: 360) { x, y in
            (x / 5 + y / 5) % 2 == 0 ? [30, 60, 90, 255] : [120, 90, 60, 255]
        }
        for mode in FXBlendMode.allCases where mode != .normal && mode != .colorBurn && mode != .divide {
            let zero = try readAllPixels(run(input, [FXInstance(.blur, blendMode: mode, parameters: ["radius": .slider(0)])]))
            let tiny = try readAllPixels(run(input, [FXInstance(.blur, blendMode: mode, parameters: ["radius": .slider(0.0001)])]))
            XCTAssertLessThanOrEqual(largestDifference(zero, tiny), 1, "\(mode)")
        }
    }

    func testBlurKeepsFlatColorFlatAndOpaqueUpToTheFrameEdges() throws {
        let color: [UInt8] = [40, 160, 220, 255]
        let input = try texture(width: 200, height: 120, pixel: color)
        let flat = Array(repeating: color, count: 200 * 120).flatMap { $0 }
        for radius in [0.002, 0.01, 0.1] as [Float] {
            let pixels = try readAllPixels(run(input, [blur(radius)]))
            XCTAssertLessThanOrEqual(largestDifference(pixels, flat), 1, "radius \(radius)")
        }
    }

    func testBlurStepEdgeCrossesHalfwayAtTheEdgeAndStaysPremultiplied() throws {
        // On and off the pyramid's power-of-two grid.
        for edge in [320, 333] {
            let input = try step(width: 640, height: 360, edge: edge, [0, 0, 0, 255], [255, 255, 255, 255])
            for radius in [0.005, 0.02, 0.08] as [Float] {
                let pixels = try readAllPixels(run(input, [blur(radius)]))
                let row = Array(pixels[(180 * 640 * 4)..<(181 * 640 * 4)])
                let before = Int(row[(edge - 1) * 4 + 1]), after = Int(row[edge * 4 + 1])
                XCTAssertEqual(before + after, 255, accuracy: 4, "edge \(edge) radius \(radius)")
                XCTAssertLessThan(before, 128, "edge \(edge) radius \(radius)")
                XCTAssertGreaterThan(after, 127, "edge \(edge) radius \(radius)")
                for x in 1..<640 { XCTAssertGreaterThanOrEqual(row[x * 4 + 1], row[(x - 1) * 4 + 1]) }
                XCTAssertTrue(stride(from: 3, to: row.count, by: 4).allSatisfy { row[$0] == 255 })
            }
        }

        // Transparent beside opaque red: coverage spreads, the color stays red.
        let keyed = try step(width: 640, height: 360, edge: 320, [0, 0, 0, 0], [0, 0, 255, 255])
        let pixels = try readAllPixels(run(keyed, [blur(0.02)]))
        for x in 290..<350 {
            let p = (180 * 640 + x) * 4
            XCTAssertEqual(pixels[p], 0)
            XCTAssertEqual(pixels[p + 1], 0)
            XCTAssertEqual(Int(pixels[p + 2]), Int(pixels[p + 3]), accuracy: 1, "x \(x)")
        }
        XCTAssertGreaterThan(pixels[(180 * 640 + 300) * 4 + 3], 0)
        XCTAssertLessThan(pixels[(180 * 640 + 325) * 4 + 3], 255)
    }

    func testBlurLevelSwitchesAreInvisible() throws {
        let height = 360
        let input = try customTexture(width: 640, height: height) { x, y in
            if x > 400 && x < 470 && y > 100 && y < 170 { return [255, 255, 255, 255] }
            return (x / 7 + y / 7) % 2 == 0 ? [30, 60, 90, 255] : [200, 160, 120, 255]
        }
        // The fade-in ends where the half-size path's own variance is reached,
        // then level n serves sigmas up to 2.5 of its 2 << n pixel texels.
        var switches = [Float(0.25 + 4.0 / 3.0).squareRoot() / Float(height)]
        for level in 0..<3 { switches.append(3 * Float(2 << level) / Float(height)) }
        for radius in switches {
            let below = try readAllPixels(run(input, [blur(radius * 0.999)]))
            let reductions = processor.reduceCount
            let above = try readAllPixels(run(input, [blur(radius * 1.001)]))
            if radius == switches[1] { XCTAssertEqual(processor.reduceCount - reductions, 1) }
            XCTAssertLessThanOrEqual(largestDifference(below, above), 2, "radius \(radius)")
        }
    }

    func testBlurMatchesAcrossResolutions() throws {
        // A deck at 540 lines against Master at 1080. Below a few pixels of
        // sigma the fixed half-size path shapes the smaller frame's kernel.
        let (width, height) = (288, 540)
        // The larger frame repeats every pixel of the smaller one 2 × 2.
        func scene(scale: Int) throws -> MTLTexture {
            try customTexture(width: width * scale, height: height * scale) { x, y in
                let (x, y) = (x / scale, y / scale)
                if x >= 86 && x < 158 && y >= 108 && y < 324 { return [255, 255, 255, 255] }
                return x < 216 ? [0, 0, 0, 255] : [0, 128, 255, 255]
            }
        }
        let small = try scene(scale: 1), large = try scene(scale: 2)
        for radius in [0.01, 0.03, 0.1] as [Float] {
            let a = try readAllPixels(run(small, [blur(radius)]))
            let b = try readAllPixels(run(large, [blur(radius)]))
            var worst = 0
            for y in 0..<height {
                for x in 0..<width {
                    for c in 0..<4 {
                        let quad = [(0, 0), (1, 0), (0, 1), (1, 1)].reduce(0) {
                            $0 + Int(b[((2 * y + $1.1) * 2 * width + 2 * x + $1.0) * 4 + c])
                        }
                        worst = max(worst, abs((quad + 2) / 4 - Int(a[(y * width + x) * 4 + c])))
                    }
                }
            }
            XCTAssertLessThanOrEqual(worst, 2, "radius \(radius)")
        }
    }

    func testBlurMovesThinFeaturesSmoothlyThroughCoarseLevels() throws {
        // Sigma 13.5 pixels runs at level 2, texels of 8 pixels. A 2 × 2 box
        // would snap a 2-pixel band to the middle of its texel, then jump 8
        // pixels. Eight-bit pyramid levels leave a fraction of a pixel.
        var centers: [Double] = []
        for offset in 0..<8 {
            let input = try customTexture(width: 16, height: 270) { _, y in
                y == 100 + offset || y == 101 + offset ? [255, 255, 255, 255] : [0, 0, 0, 255]
            }
            let pixels = try readAllPixels(run(input, [blur(0.05)]))
            let column = (0..<270).map { Double(pixels[($0 * 16 + 8) * 4 + 1]) }
            let total = column.reduce(0, +)
            let center = zip(0..., column).reduce(0) { $0 + (Double($1.0) + 0.5) * $1.1 } / total
            XCTAssertEqual(center, 101 + Double(offset), accuracy: 0.75, "offset \(offset)")
            centers.append(center)
        }
        for (a, b) in zip(centers, centers.dropFirst()) { XCTAssertEqual(b - a, 1, accuracy: 0.6) }
    }

    func testBlurAndGlowSlidersNeverAllocate() throws {
        let input = try texture(width: 640, height: 360, pixel: bgra)
        _ = try run(input, [FXInstance(.blur), FXInstance(.glow)])
        XCTAssertEqual(processor.textureCount, 4)
        for radius in [0.0005, 0.003, 0.02, 0.05, 0.1, 0, 0.04] as [Float] {
            _ = try run(input, [blur(radius), FXInstance(.glow, parameters: [
                "radius": .slider(radius), "intensity": .slider(radius == 0 ? 0 : 1.5)
            ])])
        }
        XCTAssertEqual(processor.textureCount, 4)
    }

    func testGlowLeavesDarkerImagesAloneAndSkipsAtZeroIntensity() throws {
        // Every channel stays under the default threshold of 0.7.
        let input = try customTexture(width: 160, height: 90) { x, y in [UInt8(x), UInt8(y), 170, 255] }
        let original = try readAllPixels(input)
        XCTAssertEqual(try readAllPixels(run(input, [FXInstance(.glow)])), original)
        let encoders = processor.encoderCount
        XCTAssertTrue(try run(input, [FXInstance(.glow, parameters: ["intensity": .slider(0)])]) === input)
        XCTAssertEqual(processor.encoderCount, encoders)
    }

    func testGlowFromAOnePixelLineAtTheReferenceHeight() throws {
        let input = try customTexture(width: 128, height: 1080) { _, y in
            y == 540 ? [255, 255, 255, 255] : [0, 0, 0, 255]
        }
        let pixels = try readAllPixels(run(input, [FXInstance(.glow)]))
        func value(_ y: Int) -> Int { Int(pixels[(y * 128 + 64) * 4 + 1]) }
        XCTAssertEqual(value(540), 255)
        for distance in [1, 4, 8] {
            XCTAssertGreaterThanOrEqual(value(540 - distance), 8, "distance \(distance)")
            XCTAssertEqual(value(540 - distance), value(540 + distance), accuracy: 2, "distance \(distance)")
        }
        XCTAssertEqual(value(100), 0)
        XCTAssertTrue(stride(from: 3, to: pixels.count, by: 4).allSatisfy { pixels[$0] == 255 })
    }

    func testGlowSpreadsPremultipliedCoverageIntoTransparency() throws {
        let input = try customTexture(width: 320, height: 180) { x, y in
            x >= 140 && x < 180 && y >= 70 && y < 110 ? [255, 255, 255, 255] : [0, 0, 0, 0]
        }
        let pixels = try readAllPixels(run(input, [FXInstance(.glow, parameters: ["radius": .slider(0.05)])]))
        let halo = (90 * 320 + 185) * 4
        XCTAssertGreaterThan(pixels[halo + 3], 0)
        XCTAssertLessThan(pixels[halo + 3], 255)
        for p in stride(from: 0, to: pixels.count, by: 4) {
            XCTAssertLessThanOrEqual(pixels[p ..< p + 3].max()!, pixels[p + 3])
        }
    }

    func testEdgeDetectTurnsFlatImagesBlackAndDrawsStepsInTheLineColor() throws {
        let flat = try texture(width: 64, height: 1080, pixel: [40, 160, 220, 255])
        let black = Array(repeating: [0, 0, 0, 255] as [UInt8], count: 64 * 1080).flatMap { $0 }
        XCTAssertEqual(try readAllPixels(run(flat, [FXInstance(.edgeDetect)])), black)

        let orange = FXInstance(.edgeDetect, parameters: ["color": .color(SIMD4(1, 0.5, 0, 1))])
        let lineColor: [UInt8] = [0, 128, 255, 255]
        let vertical = try step(width: 64, height: 1080, edge: 32, [0, 0, 0, 255], [255, 255, 255, 255])
        for x in [31, 32] { try assertPixel(run(vertical, [orange]), x: x, y: 540, expected: lineColor) }
        for x in [29, 34] { try assertPixel(run(vertical, [orange]), x: x, y: 540, expected: [0, 0, 0, 255]) }
        let horizontal = try step(width: 64, height: 1080, edge: 540, [255, 255, 255, 255], [0, 0, 0, 255],
                                  vertical: false)
        for y in [539, 540] { try assertPixel(run(horizontal, [orange]), x: 32, y: y, expected: lineColor) }
        for y in [537, 542] { try assertPixel(run(horizontal, [orange]), x: 32, y: y, expected: [0, 0, 0, 255]) }
        // Screen lays the lines over the image.
        let screen = FXInstance(.edgeDetect, blendMode: .screen)
        try assertPixel(run(vertical, [screen]), x: 31, y: 540, expected: [255, 255, 255, 255])
        try assertPixel(run(vertical, [screen]), x: 20, y: 540, expected: [0, 0, 0, 255])
        try assertPixel(run(vertical, [screen]), x: 40, y: 540, expected: [255, 255, 255, 255])
    }

    func testEdgeDetectLinesKeepTheirShareOfTheFrame() throws {
        func profile(height: Int) throws -> [Int] {
            let width = height * 64 / 1080
            let input = try step(width: width, height: height, edge: width / 2, [0, 0, 0, 255], [255, 255, 255, 255])
            let pixels = try readAllPixels(run(input, [FXInstance(.edgeDetect, parameters: ["strength": .slider(1)])]))
            return (0..<width).map { Int(pixels[((height / 2) * width + $0) * 4 + 1]) }
        }
        let reference = try profile(height: 1080), double = try profile(height: 2160)
        XCTAssertEqual(reference.filter { $0 > 127 }.count, 2)
        XCTAssertEqual(double.filter { $0 > 127 }.count, 4)
        for x in 0..<reference.count {
            XCTAssertEqual(reference[x], (double[2 * x] + double[2 * x + 1] + 1) / 2, accuracy: 1, "x \(x)")
        }
    }

    // MARK: Glitch · Motion

    private func mean(_ pixels: [UInt8], channel: Int) -> Double {
        Double(stride(from: channel, to: pixels.count, by: 4).reduce(0) { $0 + Int(pixels[$1]) }) / Double(pixels.count / 4)
    }

    /// Sum of one channel along row y, or along column x, in units of 255.
    private func lineSum(_ pixels: [UInt8], width: Int, height: Int, channel: Int,
                         row: Int? = nil, column: Int? = nil) -> Double {
        let indices = row.map { y in (0..<width).map { y * width + $0 } } ?? (0..<height).map { $0 * width + column! }
        return Double(indices.reduce(0) { $0 + Int(pixels[$1 * 4 + channel]) }) / 255
    }

    func testRGBShiftMovesRedAndBlueTheSameShareOfTheFrameAtAnyResolution() throws {
        for height in [1080, 2160] {
            let width = height / 10
            let vertical = try step(width: width, height: height, edge: width / 2, [0, 0, 0, 255], [255, 255, 255, 255])
            let horizontal = try step(width: width, height: height, edge: height / 2, [0, 0, 0, 255],
                                      [255, 255, 255, 255], vertical: false)
            // Red moves right by 1% of the height and blue left. BGRA channels.
            let right = try readAllPixels(run(vertical, [FXInstance(.rgbShift)]))
            let row = height / 3
            let shift = Double(height) * 0.01
            XCTAssertEqual(lineSum(right, width: width, height: height, channel: 2, row: row),
                           Double(width / 2) - shift, accuracy: 0.05, "height \(height)")
            XCTAssertEqual(lineSum(right, width: width, height: height, channel: 0, row: row),
                           Double(width / 2) + shift, accuracy: 0.05, "height \(height)")
            XCTAssertEqual(lineSum(right, width: width, height: height, channel: 1, row: row), Double(width / 2))
            // +90° turns clockwise, so red moves down.
            let down = try readAllPixels(run(horizontal, [FXInstance(.rgbShift, parameters: ["angle": .slider(90)])]))
            XCTAssertEqual(lineSum(down, width: width, height: height, channel: 2, column: width / 3),
                           Double(height / 2) - shift, accuracy: 0.05, "height \(height)")
            XCTAssertEqual(lineSum(down, width: width, height: height, channel: 0, column: width / 3),
                           Double(height / 2) + shift, accuracy: 0.05, "height \(height)")
            XCTAssertTrue(stride(from: 3, to: right.count, by: 4).allSatisfy { right[$0] == 255 && down[$0] == 255 })
        }
    }

    func testRGBShiftTakesAlphaFromTheMostOpaqueChannelSample() throws {
        let input = try step(width: 100, height: 100, edge: 50, [0, 0, 0, 0], [255, 255, 255, 255])
        let pixels = try readAllPixels(run(input, [FXInstance(.rgbShift, parameters: ["distance": .slider(0.05)])]))
        let row = 50 * 100 * 4
        // Left of the edge only the blue sample is opaque, right of it red is missing.
        XCTAssertEqual(Array(pixels[(row + 47 * 4)..<(row + 48 * 4)]), [255, 0, 0, 255])
        XCTAssertEqual(Array(pixels[(row + 52 * 4)..<(row + 53 * 4)]), [255, 255, 0, 255])
        XCTAssertEqual(Array(pixels[(row + 40 * 4)..<(row + 41 * 4)]), [0, 0, 0, 0])
        for p in stride(from: 0, to: pixels.count, by: 4) {
            XCTAssertLessThanOrEqual(max(pixels[p], pixels[p + 1], pixels[p + 2]), pixels[p + 3])
        }
        XCTAssertTrue(try run(input, [FXInstance(.rgbShift, parameters: ["distance": .slider(0)])]) === input)
    }

    private func glitchInput() throws -> MTLTexture {
        try customTexture(width: 192, height: 108) { x, y in
            [UInt8(x * 255 / 191), UInt8((x / 4 + y / 4) % 2 * 200), UInt8(y * 255 / 107), 255]
        }
    }

    func testGlitchDependsOnlyOnTheSharedClockAndHoldsEachPeriod() throws {
        let input = try glitchInput()
        let glitch = [FXInstance(.glitch, parameters: ["amount": .slider(1)])]
        // 8 Hz: 12.01 s and 12.1 s share period 96, 12.13 s is period 97.
        let first = try readAllPixels(run(input, glitch, time: 12.01))
        let other = FXProcessor(device: device)
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let shared = other.process(input: input, chain: FXChain(glitch),
                                   targetTimestamp: FXProcessor.timeEpoch + 12.01, commandBuffer: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(try readAllPixels(shared), first)
        XCTAssertEqual(try readAllPixels(run(input, glitch, time: 12.1)), first)
        let next = try readAllPixels(run(input, glitch, time: 12.13))
        XCTAssertNotEqual(next, first)
        XCTAssertNotEqual(first, try readAllPixels(input))
        let frozen = [FXInstance(.glitch, parameters: ["amount": .slider(1), "speed": .slider(0)])]
        XCTAssertEqual(try readAllPixels(run(input, frozen, time: 12)), try readAllPixels(run(input, frozen, time: 500)))
    }

    func testAnimatedEffectsKeepMovingSmoothlyAfterAWeek() throws {
        let input = try glitchInput()
        let week = Self.week
        // Speeds whose phase a week of whole seconds brings back to the start.
        for speed in [1, -2.5] as [Float] {
            let wave = [FXInstance(.waveWarp, parameters: ["amount": .slider(0.1), "speed": .slider(speed)])]
            let early = try readAllPixels(run(input, wave, time: 12.3))
            XCTAssertEqual(try readAllPixels(run(input, wave, time: week + 12.3)), early, "speed \(speed)")
            for frame in 0..<12 {
                let time = week + 12 + Double(frame) / 120
                XCTAssertNotEqual(try readAllPixels(run(input, wave, time: time)),
                                  try readAllPixels(run(input, wave, time: time + 1.0 / 120)),
                                  "speed \(speed) frame \(frame)")
            }
        }
        // VHS grain holds within each 1/60 s and changes on the next. Without
        // wobble nothing else moves.
        let vhs = [FXInstance(.vhs, parameters: ["wobble": .slider(0)])]
        for frame in 12..<20 {
            let start = week + Double(frame) / 60
            let pixels = try readAllPixels(run(input, vhs, time: start + 0.25 / 60))
            XCTAssertEqual(try readAllPixels(run(input, vhs, time: start + 0.75 / 60)), pixels, "frame \(frame)")
            XCTAssertNotEqual(try readAllPixels(run(input, vhs, time: start + 1.25 / 60)), pixels, "frame \(frame)")
        }
        // Glitch holds each 8 Hz period, and a second processor, as Master
        // beside a deck, draws the same pattern at the same moment.
        let glitch = [FXInstance(.glitch, parameters: ["amount": .slider(1)])]
        let first = try readAllPixels(run(input, glitch, time: week + 12.01))
        XCTAssertEqual(try readAllPixels(run(input, glitch, time: week + 12.1)), first)
        XCTAssertNotEqual(try readAllPixels(run(input, glitch, time: week + 12.13)), first)
        let other = FXProcessor(device: device)
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let shared = other.process(input: input, chain: FXChain(glitch),
                                   targetTimestamp: FXProcessor.timeEpoch + week + 12.01, commandBuffer: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(try readAllPixels(shared), first)
    }

    func testGlitchKeepsOpaqueFramesOpaqueAndSkipsAtZeroAmount() throws {
        let input = try glitchInput()
        for block in [0.01, 0.05, 0.25] as [Float] {
            for time in stride(from: 12.0, to: 14.0, by: 0.25) {
                let pixels = try readAllPixels(run(input, [FXInstance(.glitch, parameters: [
                    "amount": .slider(1), "block": .slider(block)
                ])], time: time))
                XCTAssertTrue(stride(from: 3, to: pixels.count, by: 4).allSatisfy { pixels[$0] == 255 },
                              "block \(block) time \(time)")
            }
        }
        let encoders = processor.encoderCount
        XCTAssertTrue(try run(input, [FXInstance(.glitch, parameters: ["amount": .slider(0)])]) === input)
        XCTAssertEqual(processor.encoderCount, encoders)
    }

    func testVHSKeepsMeanBrightnessAcrossResolutionsWithoutMoire() throws {
        var means: [Double] = []
        for height in [1080, 2160] {
            let input = try texture(width: height / 10, height: height, pixel: [128, 128, 128, 255])
            let pixels = try readAllPixels(run(input, [FXInstance(.vhs)]))
            means.append(mean(pixels, channel: 1))
            XCTAssertTrue(stride(from: 3, to: pixels.count, by: 4).allSatisfy { pixels[$0] == 255 })
        }
        // Scanlines 0.5 darken by a quarter on average.
        XCTAssertEqual(means[0], 96, accuracy: 1)
        XCTAssertEqual(means[0], means[1], accuracy: 0.3)

        // 240 lines show at 1080 but average out to an even gray at 216.
        func rowMeans(_ height: Int) throws -> [Double] {
            let input = try texture(width: 192, height: height, pixel: [128, 128, 128, 255])
            let pixels = try readAllPixels(run(input, [FXInstance(.vhs)]))
            return (0..<height).map { y in mean(Array(pixels[(y * 192 * 4)..<((y + 1) * 192 * 4)]), channel: 1) }
        }
        let full = try rowMeans(1080), small = try rowMeans(216)
        XCTAssertGreaterThan(full.max()! - full.min()!, 40)
        XCTAssertLessThan(small.map { abs($0 - 96) }.max()!, 8)
    }

    func testVHSStaysOpaqueAndFiniteAtEverySetting() throws {
        let all: [String: FXValue] = ["noise": .slider(1), "wobble": .slider(1), "bleed": .slider(1)]
        for (width, height) in [(1, 1), (7, 1), (3, 2), (192, 108)] {
            let input = try customTexture(width: width, height: height) { x, y in
                [UInt8(80 + x % 2 * 90), UInt8(110 + y % 2 * 30), 140, 255]
            }
            for time in [12.0, 15.3, 17.9] {
                // Without scanlines no pixel can reach black, so a NaN, which
                // stores as 0, would show.
                let pixels = try readAllPixels(run(input, [FXInstance(.vhs, parameters: all.merging(
                    ["scanlines": .slider(0)]) { $1 })], time: time))
                for p in stride(from: 0, to: pixels.count, by: 4) {
                    XCTAssertEqual(pixels[p + 3], 255)
                    XCTAssertGreaterThan(Int(pixels[p]) + Int(pixels[p + 1]) + Int(pixels[p + 2]), 0)
                }
            }
        }
        let gray = try texture(width: 64, height: 64, pixel: [128, 128, 128, 255])
        let bleed = try readAllPixels(run(gray, [FXInstance(.vhs, parameters: [
            "scanlines": .slider(0), "noise": .slider(0), "wobble": .slider(0), "bleed": .slider(1)
        ])]))
        XCTAssertTrue(bleed.allSatisfy { $0 == 128 || $0 == 255 })
        let off: [String: FXValue] = ["scanlines": .slider(0), "noise": .slider(0), "wobble": .slider(0), "bleed": .slider(0)]
        XCTAssertTrue(try run(gray, [FXInstance(.vhs, parameters: off)]) === gray)
    }

    /// One frame per timestamp, the first from `first` and the rest from `rest`.
    private func feedbackFrames(_ effect: FXInstance, first: MTLTexture, rest: MTLTexture,
                                start: TimeInterval = 12, interval: TimeInterval = 1.0 / 60,
                                count: Int) throws -> [UInt8] {
        var output = try run(first, [effect], time: start)
        for n in 1..<count {
            output = try run(rest, [effect], time: start + Double(n) * interval)
        }
        return try readAllPixels(output)
    }

    func testFeedbackTrailsFadeToExactlyBlack() throws {
        let black = try texture(width: 32, height: 32, pixel: [0, 0, 0, 255])
        let dot = try customTexture(width: 32, height: 32) { x, y in
            x == 20 && y == 12 ? [255, 255, 255, 255] : [0, 0, 0, 255]
        }
        for zoom in [0, 0.01] as [Float] {
            let effect = FXInstance(.feedback, parameters: ["zoom": .slider(zoom)])
            let trail = try feedbackFrames(effect, first: dot, rest: black, count: 20)
            XCTAssertGreaterThan(trail.max()!, 0, "zoom \(zoom)")
            processor = FXProcessor(device: device)
            let faded = try feedbackFrames(effect, first: dot, rest: black, count: 150)
            XCTAssertTrue(faded.enumerated().allSatisfy { $0.offset % 4 == 3 || $0.element == 0 }, "zoom \(zoom)")
            processor = FXProcessor(device: device)
        }
    }

    func testFeedbackWithoutZoomOrRotationNeverDrifts() throws {
        let noise = try customTexture(width: 40, height: 30) { x, y in
            let v = UInt8((x * 7919 + y * 104729) % 251)
            return [v, v &* 3, v &* 7, 255]
        }
        let still = FXInstance(.feedback, parameters: ["amount": .slider(1), "zoom": .slider(0)])
        XCTAssertEqual(try feedbackFrames(still, first: noise, rest: noise, count: 30), try readAllPixels(noise))
        // A lone pixel keeps its place and stays sharp.
        processor = FXProcessor(device: device)
        let black = try texture(width: 40, height: 30, pixel: [0, 0, 0, 255])
        let dot = try customTexture(width: 40, height: 30) { x, y in
            x == 9 && y == 21 ? [255, 255, 255, 255] : [0, 0, 0, 255]
        }
        XCTAssertEqual(try feedbackFrames(still, first: dot, rest: black, count: 30), try readAllPixels(dot))
    }

    func testFeedbackLooksTheSameAt60And120Hz() throws {
        let black = try texture(width: 96, height: 96, pixel: [0, 0, 0, 255])
        let square = try customTexture(width: 96, height: 96) { x, y in
            (56..<72).contains(x) && (30..<46).contains(y) ? [255, 255, 255, 255] : [0, 0, 0, 255]
        }
        func green(_ pixels: [UInt8]) -> [Double] { stride(from: 1, to: pixels.count, by: 4).map { Double(pixels[$0]) } }
        func centroid(_ values: [Double]) -> SIMD2<Double> {
            let total = values.reduce(0, +)
            return values.enumerated().reduce(.zero) { $0 + SIMD2(Double($1.offset % 96), Double($1.offset / 96)) * $1.element } / total
        }
        // One second after a single frame of the square, at 60 and 120 Hz.
        func trails(_ settings: [String: FXValue]) throws -> (at60: [Double], at120: [Double]) {
            let effect = FXInstance(.feedback, parameters: settings)
            processor = FXProcessor(device: device)
            let at60 = try feedbackFrames(effect, first: square, rest: black, count: 61)
            processor = FXProcessor(device: device)
            let at120 = try feedbackFrames(effect, first: square, rest: black, interval: 1.0 / 120, count: 121)
            return (green(at60), green(at120))
        }
        // 0.98⁶⁰ leaves 30%: 76 of 255. Only the stochastic rounding differs.
        let fade = try trails(["amount": .slider(0.98), "zoom": .slider(0)])
        XCTAssertEqual(fade.at60.max()!, 76, accuracy: 10)
        XCTAssertLessThanOrEqual(zip(fade.at60, fade.at120).map { abs($0 - $1) }.max()!, 10)
        XCTAssertEqual(fade.at60.reduce(0, +), fade.at120.reduce(0, +), accuracy: 0.002 * fade.at60.reduce(0, +))

        // A quarter turn and 1.01⁶⁰ = 1.82× bring the same fade to the same place.
        // Twice the resamplings soften the 120 Hz trail a little more.
        let moved = try trails(["amount": .slider(0.98), "zoom": .slider(0.01), "rotation": .slider(1.5)])
        let sum60 = moved.at60.reduce(0, +), sum120 = moved.at120.reduce(0, +)
        XCTAssertEqual(sum60, sum120, accuracy: 0.03 * sum60)
        let center60 = centroid(moved.at60), center120 = centroid(moved.at120)
        // Clockwise, the square right of and above the center goes below and right of it.
        XCTAssertEqual(center60.x, 48 + 10 * 1.82, accuracy: 2)
        XCTAssertEqual(center60.y, 48 + 16 * 1.82, accuracy: 2)
        XCTAssertLessThan(((center60 - center120) * (center60 - center120)).sum().squareRoot(), 1)
    }

    /// Under the modes that would cancel a trail read back blended, the trail builds up as under
    /// Normal and is blended once for show: a still picture does not flicker, and Difference shows
    /// the trail. (Subtract is black by its formula: the effect never darkens its input.)
    func testFeedbackBlendsItsTrailWithoutFeedingTheBlendBack() throws {
        let still = try customTexture(width: 32, height: 32) { x, _ in x < 16 ? [60, 60, 60, 255] : [180, 180, 180, 255] }
        let black = try texture(width: 32, height: 32, pixel: [0, 0, 0, 255])
        let dot = try customTexture(width: 32, height: 32) { x, y in
            (14..<18).contains(x) && (14..<18).contains(y) ? [200, 200, 200, 255] : [0, 0, 0, 255]
        }
        let settings: [String: FXValue] = ["amount": .slider(0.9), "zoom": .slider(0)]
        for mode in FXBlendMode.allCases where mode.blendsAfterHistory {
            let effect = FXInstance(.feedback, blendMode: mode, parameters: settings)
            processor = FXProcessor(device: device)
            let frame = try feedbackFrames(effect, first: still, rest: still, count: 20)
            processor = FXProcessor(device: device)
            let next = try feedbackFrames(effect, first: still, rest: still, count: 21)
            XCTAssertLessThanOrEqual(largestDifference(frame, next), 1, "\(mode.title) holds still")
        }
        // Over black, the difference is the trail itself, as Normal shows it. Mix scales only what shows.
        func trail(_ mode: FXBlendMode, mix: Float = 1) throws -> [UInt8] {
            processor = FXProcessor(device: device)
            return try feedbackFrames(FXInstance(.feedback, mix: mix, blendMode: mode, parameters: settings),
                                      first: dot, rest: black, count: 6)
        }
        let normal = try trail(.normal)
        XCTAssertGreaterThan(normal[(16 * 32 + 16) * 4], 100)
        XCTAssertEqual(try trail(.difference), normal)
        let half = try trail(.difference, mix: 0.5)
        XCTAssertEqual(Int(half[(16 * 32 + 16) * 4]), Int(normal[(16 * 32 + 16) * 4]) / 2, accuracy: 1)
        // The history, the pair and nothing more; a step after it reads the blended picture.
        XCTAssertEqual(processor.textureCount, 3)
        processor = FXProcessor(device: device)
        let inverted = try readAllPixels(run(still, [FXInstance(.feedback, blendMode: .difference, parameters: settings),
                                                     FXInstance(.invert)]))
        XCTAssertEqual(Array(inverted[0..<4]), [255, 255, 255, 255], "a first frame has no trail to differ")
    }

    func testFeedbackStartsWithoutATrailAfterBypassAndFreesItsTextureOnRemoval() throws {
        var effect = FXInstance(.feedback)
        let black = try texture(width: 32, height: 32, pixel: [0, 0, 0, 255])
        let dot = try customTexture(width: 32, height: 32) { x, y in
            x == 16 && y == 16 ? [255, 255, 255, 255] : [0, 0, 0, 255]
        }
        XCTAssertGreaterThan(try feedbackFrames(effect, first: dot, rest: black, count: 3).max()!, 0)
        effect.enabled = false
        processor.prepareHistory(for: FXChain([effect]))
        effect.enabled = true
        XCTAssertEqual(try readAllPixels(run(black, [effect], time: 13)), try readAllPixels(black))
        XCTAssertEqual(processor.textureCount, 3)
        _ = try run(black, [FXInstance(.invert)], time: 14)
        _ = try run(black, [effect], time: 15)
        XCTAssertEqual(processor.textureCount, 4)
    }

    func testStrobeFlashesOnItsFirstFrameAndAlternatesAt30HzOn60Hz() throws {
        let input = try texture(pixel: [40, 80, 120, 255])
        let white: [UInt8] = [255, 255, 255, 255]
        var strobe = FXInstance(.strobe)
        // The shared clock would be off at 12.07 s (8 Hz: 96.56 cycles).
        try check(input, [strobe], expected: white, at: 12.07)
        try check(input, [strobe], expected: [40, 80, 120, 255], at: 12.07 + 1.0 / 16)
        // Republishing the same state, as a held key does, keeps the phase.
        strobe.enabled = true
        try check(input, [strobe], expected: [40, 80, 120, 255], at: 12.07 + 1.1 / 16)
        try check(input, [strobe], expected: white, at: 12.07 + 2.0 / 16)

        // Off through prepareHistory alone, then on: the cycle restarts.
        strobe.enabled = false
        processor.prepareHistory(for: FXChain([strobe]))
        strobe.enabled = true
        try check(input, [strobe], expected: white, at: 13.07 + 1.0 / 16)

        let fast = FXInstance(.strobe, parameters: ["speed": .slider(30)])
        for n in 0..<120 {
            try check(input, [fast], expected: n.isMultiple(of: 2) ? white : [40, 80, 120, 255], at: 20 + Double(n) / 60)
        }
        let held = FXInstance(.strobe, parameters: ["speed": .slider(0), "color": .color(SIMD4(1, 0, 0, 1))])
        for n in 0..<30 {
            try check(input, [held], expected: [0, 0, 255, 255], at: 30 + Double(n) * 0.37)
        }
    }

    func testStrobeKeepsTheInputCoverage() throws {
        let keyed = try texture(width: 2, height: 1, pixel: [20, 30, 40, 128])
        let pixels = try readAllPixels(run(keyed, [FXInstance(.strobe, parameters: ["color": .color(SIMD4(1, 0.5, 0, 1))])]))
        XCTAssertEqual(Array(pixels[0..<4]).map(Int.init), [0, 64, 128, 128])
        let clear = try texture(pixel: [0, 0, 0, 0])
        try check(clear, [FXInstance(.strobe)], expected: [0, 0, 0, 0])
    }

    private func texture(width: Int = 1, height: Int = 1, pixel: [UInt8]? = nil) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let bytes = Array(repeating: pixel ?? bgra, count: width * height).flatMap { $0 }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: width * 4)
        return texture
    }

    @discardableResult
    private func check(_ input: MTLTexture, _ effects: [FXInstance], expected: [UInt8], at time: TimeInterval = 12,
                       file: StaticString = #filePath, line: UInt = #line) throws -> MTLTexture {
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let result = processor.process(input: input, chain: FXChain(effects), targetTimestamp: FXProcessor.timeEpoch + time,
                                       commandBuffer: buffer)
        let readback = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: result, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: readback,
                  destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed, file: file, line: line)
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        for channel in 0..<4 {
            XCTAssertEqual(Int(bytes[channel]), Int(expected[channel]), accuracy: 1, file: file, line: line)
        }
        return result
    }

    private func customTexture(width: Int, height: Int, pixel: (Int, Int) -> [UInt8]) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let p = pixel(x, y)
                let offset = (y * width + x) * 4
                for c in 0..<4 { bytes[offset + c] = p[c] }
            }
        }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: width * 4)
        return texture
    }

    private func quadTexture(width: Int, height: Int, tl: [UInt8], tr: [UInt8],
                             bl: [UInt8], br: [UInt8]) throws -> MTLTexture {
        try customTexture(width: width, height: height) { x, y in
            if y < height / 2 { return x < width / 2 ? tl : tr }
            return x < width / 2 ? bl : br
        }
    }

    private func run(_ input: MTLTexture, _ effects: [FXInstance], time: TimeInterval = 12) throws -> MTLTexture {
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let result = processor.process(input: input, chain: FXChain(effects),
                                       targetTimestamp: FXProcessor.timeEpoch + time, commandBuffer: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        return result
    }

    private func readAllPixels(_ texture: MTLTexture) throws -> [UInt8] {
        let rowBytes = max(256, ((texture.width * 4 + 255) / 256) * 256)
        let readback = try XCTUnwrap(device.makeBuffer(length: rowBytes * texture.height, options: .storageModeShared))
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: readback, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * texture.height)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        let base = readback.contents().assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        for y in 0..<texture.height {
            for x in 0..<(texture.width * 4) {
                out[y * texture.width * 4 + x] = base[y * rowBytes + x]
            }
        }
        return out
    }

    private func assertPixel(_ texture: MTLTexture, x: Int, y: Int, expected: [UInt8],
                             accuracy: Int = 1, file: StaticString = #filePath, line: UInt = #line) throws {
        let readback = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: x, y: y, z: 0),
                  sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: readback,
                  destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed, file: file, line: line)
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        for channel in 0..<4 {
            XCTAssertEqual(Int(bytes[channel]), Int(expected[channel]), accuracy: accuracy, file: file, line: line)
        }
    }
}
