import Metal
import XCTest

final class FXProcessorTests: XCTestCase {
    private var device: MTLDevice!
    private var queue: MTLCommandQueue!
    private var processor: FXProcessor!
    private let bgra: [UInt8] = [32, 96, 192, 255]

    override func setUpWithError() throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        device = gpu
        queue = try XCTUnwrap(gpu.makeCommandQueue())
        processor = try FXProcessor(device: gpu)
    }

    func testShaderTimePreservesFrameIntervalsAtLargeUptime() {
        let epoch = 1_200_000.0
        let first = FXProcessor.shaderTime(epoch + 12, since: epoch)
        let next = FXProcessor.shaderTime(epoch + 12 + 1.0 / 60, since: epoch)
        XCTAssertEqual(first, 12)
        XCTAssertEqual(next - first, 1.0 / 60, accuracy: 0.000001)
        XCTAssertEqual(MemoryLayout<FXUniforms>.stride, 160)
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
        let soft = FXInstance(.lumaKey, parameters: ["threshold": .slider(128 / 255), "softness": .slider(0.4)])
        try check(texture(pixel: [128, 128, 128, 255]), [soft], expected: [64, 64, 64, 128])
        try check(texture(pixel: [64, 64, 64, 128]), [soft], expected: [32, 32, 32, 64])
        XCTAssertEqual(processor.encoderCount, 7)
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
            "threshold": .slider(128 / 255), "softness": .slider(0.4), "invert": .toggle(true)
        ])
        let lower = FXInstance(.lumaKey, parameters: ["threshold": .slider(128 / 255), "softness": .slider(0.4)])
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
            let key = FXInstance(.lumaKey, blendMode: mode, parameters: ["threshold": .slider(128 / 255)])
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
        XCTAssertEqual(try age(at: 12), 0.1, accuracy: 0.0005)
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
           fragment: "fxTestPyramidFinal", pyramidTexelWhen: { u in u.parameters.0.x })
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
        for mode in [FXBlendMode.add, .multiply, .screen] {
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
    private func check(_ input: MTLTexture, _ effects: [FXInstance], expected: [UInt8],
                       file: StaticString = #filePath, line: UInt = #line) throws -> MTLTexture {
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let result = processor.process(input: input, chain: FXChain(effects), targetTimestamp: FXProcessor.timeEpoch + 12,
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
