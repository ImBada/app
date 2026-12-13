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
        try check(input, [], expected: bgra)
        try check(changed, [feedback], expected: other)
        XCTAssertEqual(processor.textureCount, 3)
        try check(texture(width: 3), [feedback], expected: bgra)
        XCTAssertEqual(processor.textureCount, 6)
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
        XCTAssertEqual(processor.textureCount, 3)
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
}
