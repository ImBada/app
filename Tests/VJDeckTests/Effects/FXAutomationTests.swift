import Metal
import XCTest

/// Beat automations (#130): the shapes, how they are saved, and how a chain runs them.
final class FXAutomationTests: XCTestCase {
    private let radius = FXControl.parameter("radius")

    // MARK: - Shapes

    func testShapesMoveUpFromOrAroundTheSetValue() {
        func curve(_ shape: FXAutomation.Shape, base: Float = 0.5, depth: Float = 0.4, every: Double = 1) -> FXAutomationCurve {
            FXAutomationCurve(FXAutomation(shape: shape, every: every, depth: depth), base: base, range: 0...1,
                              whole: false, seed: 7)
        }
        let pulse = curve(.pulse)
        XCTAssertEqual(pulse.value(atBeats: 0), 0.9, accuracy: 0.0001, "Pulse is highest on the beat")
        XCTAssertEqual(pulse.value(atBeats: 0.5), 0.55, accuracy: 0.0001)
        XCTAssertEqual(pulse.value(atBeats: 3.999_999), 0.5, accuracy: 0.0001)
        XCTAssertEqual(pulse.band, 0.5...0.9)

        let wave = curve(.wave)
        XCTAssertEqual(wave.value(atBeats: 0), 0.7, accuracy: 0.0001)
        XCTAssertEqual(wave.value(atBeats: 0.25), 0.5, accuracy: 0.0001)
        XCTAssertEqual(wave.value(atBeats: 0.5), 0.3, accuracy: 0.0001)
        XCTAssertEqual(wave.band.lowerBound, 0.3, accuracy: 0.0001)
        XCTAssertEqual(wave.band.upperBound, 0.7, accuracy: 0.0001)

        let ramp = curve(.ramp, every: 4)
        XCTAssertEqual(ramp.value(atBeats: 0), 0.5, accuracy: 0.0001)
        XCTAssertEqual(ramp.value(atBeats: 2), 0.7, accuracy: 0.0001)
        XCTAssertEqual(ramp.value(atBeats: 6), 0.7, accuracy: 0.0001, "the next bar starts over")

        let gate = curve(.gate, every: 0.5)
        XCTAssertEqual(gate.value(atBeats: 0.1), 0.7, accuracy: 0.0001)
        XCTAssertEqual(gate.value(atBeats: 0.3), 0.3, accuracy: 0.0001)

        // Random holds one value a period, inside the band, the same on every call.
        let random = curve(.random, every: 2)
        var seen = Set<Float>()
        for period in -3..<40 {
            let start = Double(period) * 2
            let value = random.value(atBeats: start + 0.1)
            XCTAssertEqual(random.value(atBeats: start + 1.9), value)
            XCTAssertTrue(random.band.contains(value), "\(value)")
            seen.insert(value)
        }
        XCTAssertGreaterThan(seen.count, 30)
        let other = FXAutomationCurve(FXAutomation(shape: .random, every: 2), base: 0.5, range: 0...1, whole: false, seed: 8)
        XCTAssertNotEqual((0..<8).map { other.value(atBeats: Double($0) * 2) }, (0..<8).map { random.value(atBeats: Double($0) * 2) })
    }

    func testValuesStayInRangeAndWholeSlidersMoveInWholeSteps() {
        let high = FXAutomationCurve(FXAutomation(shape: .pulse, depth: 1), base: 0.08, range: 0...0.1, whole: false, seed: 0)
        XCTAssertEqual(high.value(atBeats: 0), 0.1)
        XCTAssertEqual(high.band, 0.08...0.1)
        let levels = FXAutomationCurve(FXAutomation(shape: .ramp, depth: 0.5), base: 2, range: 2...16, whole: true, seed: 0)
        for step in 0..<20 {
            let value = levels.value(atBeats: Double(step) / 20)
            XCTAssertEqual(value, value.rounded())
            XCTAssertTrue((2...9).contains(value))
        }
        XCTAssertEqual(levels.value(atBeats: 0.999), 9)
        let still = FXAutomationCurve(FXAutomation(shape: .wave, depth: 0), base: 0.3, range: 0...1, whole: false, seed: 0)
        XCTAssertEqual(still.value(atBeats: 0.5), 0.3)
        XCTAssertEqual(still.value(atBeats: .infinity), 0.3)
        XCTAssertEqual(still.value(atBeats: .nan), 0.3)
    }

    func testSettingsAreClampedAndTitled() {
        var automation = FXAutomation(shape: .wave, every: 0, depth: 3)
        XCTAssertEqual(automation.every, 1.0 / 64)
        XCTAssertEqual(automation.depth, 1)
        automation.every = .nan
        automation.depth = -1
        XCTAssertEqual(automation.every, 1)
        XCTAssertEqual(automation.depth, 0)
        XCTAssertEqual(FXAutomation.everyChoices.map(FXAutomation.everyTitle), ["½", "1", "2", "Bar", "4 Bars"])
        XCTAssertEqual(FXAutomation(shape: .pulse, every: 4).shortTitle, "Pulse · Bar")
        XCTAssertEqual(FXAutomation(shape: .gate, every: 3).everyIndex, 3, "an odd period shows the nearest choice")
        XCTAssertEqual(FXAutomation(shape: .gate, every: 0.25).everyIndex, 0)
    }

    func testOnlySlidersPointAxesAndMixCanMove() {
        XCTAssertTrue(FXDefinition.blur.canAutomate(.mix))
        XCTAssertTrue(FXDefinition.blur.canAutomate(radius))
        XCTAssertFalse(FXDefinition.blur.canAutomate(.on))
        XCTAssertFalse(FXDefinition.blur.canAutomate(.parameter("size")))
        XCTAssertTrue(FXDefinition.transform.canAutomate(.axis("position", .y)))
        XCTAssertFalse(FXDefinition.transform.canAutomate(.parameter("position")))
        XCTAssertFalse(FXDefinition.transform.canAutomate(.axis("scale", .x)))
        // Values that set up stored frames stay put.
        XCTAssertFalse(FXDefinition.echo.canAutomate(.parameter("interval")))
        XCTAssertTrue(FXDefinition.echo.canAutomate(.parameter("count")))
        // Rates multiply the whole clock: changing one jumps the phase.
        for definition in [FXDefinition.glitch, .strobe, .timeGlitch, .waveWarp] {
            XCTAssertFalse(definition.canAutomate(.parameter("speed")), definition.id)
        }
        for definition in FXDefinition.all {
            for parameter in definition.parameters {
                switch parameter.kind {
                case .toggle, .dropdown, .color, .text, .time, .font, .page, .pageSize, .css:
                    XCTAssertFalse(definition.canAutomate(.parameter(parameter.id)), "\(definition.id).\(parameter.id)")
                case .slider, .point:
                    break
                }
                if parameter.format == .hertz {
                    XCTAssertFalse(parameter.isAutomatable, "\(definition.id).\(parameter.id)")
                }
                // A value read when the chain is set up, not per frame, must not move.
                if definition.frames != nil, parameter.isAutomatable {
                    XCTAssertNotEqual(parameter.id, "interval", definition.id)
                    XCTAssertNotEqual(parameter.id, "delay", definition.id)
                }
            }
        }
        let instance = FXInstance(.blur, automations: [.on: FXAutomation(shape: .gate), radius: FXAutomation(shape: .wave)])
        XCTAssertEqual(Array(instance.automations.keys), [radius], "controls that cannot move are dropped")
    }

    // MARK: - Saving

    func testAutomationsRoundTripAndAChainWithoutThemIsWrittenAsBefore() throws {
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(FXInstance(.blur))) as? [String: Any]
        XCTAssertNil(plain?["automation"])

        let instance = FXInstance(.transform, mix: 0.5, automations: [
            .axis("position", .x): FXAutomation(shape: .wave, every: 4, depth: 0.25),
            .parameter("scale"): FXAutomation(shape: .random, every: 0.5, depth: 1, isOn: false),
            .mix: FXAutomation(shape: .pulse),
        ])
        let data = try JSONEncoder().encode(instance)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try XCTUnwrap(object["automation"] as? [String: [String: Any]])
        XCTAssertEqual(Set(records.keys), ["position/x", "scale", "mix"])
        XCTAssertEqual(records["scale"]?["on"] as? Bool, false)
        XCTAssertEqual(records["position/x"]?["shape"] as? String, "wave")
        let decoded = try JSONDecoder().decode(FXInstance.self, from: data)
        XCTAssertEqual(decoded.automations, instance.automations)
        XCTAssertTrue(decoded.hasSameContent(as: instance))
        XCTAssertEqual(instance.withNewID().automations, instance.automations)
        var changed = instance
        changed.automations[.mix]?.depth = 0.75
        XCTAssertFalse(changed.hasSameContent(as: instance))
    }

    func testEntriesFromALaterBuildAreKeptUntilThatControlIsSet() throws {
        let record: [String: Any] = [
            "kindID": "blur",
            "automation": [
                "radius": ["shape": "spiral", "every": 1],
                "glow": ["shape": "wave"],
                "mix": ["shape": "gate", "every": 2, "depth": 0.5, "on": true],
                "on": ["shape": "pulse"],
            ],
        ]
        var instance = try JSONDecoder().decode(FXInstance.self, from: JSONSerialization.data(withJSONObject: record))
        XCTAssertEqual(instance.automations, [.mix: FXAutomation(shape: .gate, every: 2, depth: 0.5)])
        func saved(_ instance: FXInstance) throws -> [String: Any] {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(instance)) as? [String: Any]
            return try XCTUnwrap(object?["automation"] as? [String: Any])
        }
        XCTAssertEqual(Set(try saved(instance).keys), ["radius", "glow", "mix", "on"])
        XCTAssertEqual((try saved(instance)["radius"] as? [String: Any])?["shape"] as? String, "spiral")
        // Mix changing keeps the rest; radius set here replaces the later build's.
        instance.automations[.mix] = nil
        instance.automations[radius] = FXAutomation(shape: .ramp)
        let after = try saved(instance)
        XCTAssertEqual(Set(after.keys), ["radius", "glow", "on"])
        XCTAssertEqual((after["radius"] as? [String: Any])?["shape"] as? String, "ramp")

        // A record that is not an object is kept as read until automations change.
        var odd = try JSONDecoder().decode(FXInstance.self, from: JSONSerialization.data(withJSONObject: [
            "kindID": "blur", "automation": "future",
        ]))
        let kept = try JSONSerialization.jsonObject(with: JSONEncoder().encode(odd)) as? [String: Any]
        XCTAssertEqual(kept?["automation"] as? String, "future")
        odd.automations[radius] = FXAutomation(shape: .wave)
        let rewritten = try JSONSerialization.jsonObject(with: JSONEncoder().encode(odd)) as? [String: Any]
        XCTAssertEqual(((rewritten?["automation"] as? [String: Any])?["radius"] as? [String: Any])?["shape"] as? String, "wave")
    }

    // MARK: - Chains

    func testAMovingParameterKeepsItsStepAndMarksTheChainAnimated() throws {
        let still = FXChain([FXInstance(.blur, parameters: ["radius": .slider(0)])])
        XCTAssertTrue(still.steps.isEmpty)
        XCTAssertFalse(still.isAnimated)

        let moving = FXChain([FXInstance(.blur, parameters: ["radius": .slider(0)],
                                         automations: [radius: FXAutomation(shape: .pulse, depth: 0.5)])])
        let step = try XCTUnwrap(moving.steps.first)
        XCTAssertTrue(moving.isAnimated)
        XCTAssertEqual(step.automations.count, 1)
        XCTAssertEqual(step.uniforms(atBeats: 0).parameters.0.x, 0.05, accuracy: 0.00001)
        XCTAssertEqual(step.uniforms(atBeats: 0.99).parameters.0.x, 0, accuracy: 0.0001)
        XCTAssertEqual(step.uniforms.parameters.0.x, 0, "the set value stays in the step")
        XCTAssertEqual(step.pyramidTexel, 0, "the finest texel any value needs")
        // Each frame works its level out from where the radius is.
        XCTAssertEqual(try XCTUnwrap(step.pyramidTexel(with: step.uniforms(atBeats: 0))), FXDefinition.blurTexel(0.05),
                       accuracy: 0.00001)
        XCTAssertEqual(step.pyramidTexel(with: step.uniforms(atBeats: 0.999)) ?? -1, 0, accuracy: 0.0001)
        let plain = try XCTUnwrap(FXChain([FXInstance(.blur)]).steps.first)
        XCTAssertEqual(plain.pyramidTexel(with: plain.uniforms), plain.pyramidTexel)

        // Off keeps the settings and the identity skip.
        var off = moving
        off.effects[0].automations[radius]?.isOn = false
        XCTAssertTrue(off.steps.isEmpty)
        XCTAssertFalse(off.isAnimated)
    }

    func testAnAutomatedMixRunsAStepSetToZeroAndWritesTheMix() throws {
        let silent = FXChain([FXInstance(.invert, mix: 0, automations: [.mix: FXAutomation(shape: .ramp, depth: 1)])])
        let step = try XCTUnwrap(silent.steps.first)
        XCTAssertEqual(step.uniforms(atBeats: 0.25).mix, 0.25, accuracy: 0.0001)
        XCTAssertEqual(step.uniforms(atBeats: 0.75).mix, 0.75, accuracy: 0.0001)
        let still = FXChain([FXInstance(.invert, mix: 0, automations: [.mix: FXAutomation(shape: .ramp, depth: 0)])])
        XCTAssertTrue(still.steps.isEmpty)
        let disabled = FXChain([FXInstance(.invert, enabled: false, automations: [.mix: FXAutomation(shape: .ramp)])])
        XCTAssertTrue(disabled.steps.isEmpty)
    }

    func testConditionsHoldAcrossTheRangeAParameterMovesThrough() throws {
        // Scale 1 does not shrink, but a wave around it does.
        let fixed = FXChain([FXInstance(.transform, parameters: ["scale": .slider(1.2)])])
        XCTAssertEqual(fixed.steps.first?.mipmappedInput, false)
        let moving = FXChain([FXInstance(.transform, parameters: ["scale": .slider(1.2)],
                                         automations: [.parameter("scale"): FXAutomation(shape: .wave, depth: 0.5)])])
        XCTAssertEqual(moving.steps.first?.mipmappedInput, true)
        // Controls moving together: Scale low while X is high leaves the left edge uncovered,
        // which neither shows alone or with the other at its set value.
        let together = FXChain([FXInstance(.transform, parameters: ["scale": .slider(1.8)], automations: [
            .parameter("scale"): FXAutomation(shape: .wave, depth: 0.3),
            .axis("position", .x): FXAutomation(shape: .pulse, every: 0.5, depth: 0.3),
        ])])
        XCTAssertTrue(together.producesAlpha)
        XCTAssertFalse(FXChain([FXInstance(.transform, parameters: ["scale": .slider(1.8)], automations: [
            .parameter("scale"): FXAutomation(shape: .wave, depth: 0.1),
        ])]).producesAlpha)
        // A point axis lands in its own component.
        let point = FXChain([FXInstance(.transform, automations: [.axis("position", .y): FXAutomation(shape: .gate, depth: 0.5)])])
        let step = try XCTUnwrap(point.steps.first)
        let index = try XCTUnwrap(FXDefinition.transform.parameters.firstIndex { $0.id == "position" })
        let slots = withUnsafeBytes(of: step.uniforms(atBeats: 0.1).parameters) { Array($0.bindMemory(to: SIMD4<Float>.self)) }
        XCTAssertEqual(slots[index].x, 0.5, accuracy: 0.0001)
        XCTAssertEqual(slots[index].y, 0.75, accuracy: 0.0001)
    }

    // MARK: - Rendering

    func testTheProcessorReadsTheBeatWhenTheFrameShows() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        _ = try FXPipelines.shared(device: device)
        let processor = FXProcessor(device: device)
        let clock = BeatClock()
        processor.beatClock = clock
        let input = try texture(device: device, pixel: [32, 96, 192, 255])
        let target = FXProcessor.timeEpoch + 12
        let chain = FXChain([FXInstance(.invert, mix: 0, automations: [.mix: FXAutomation(shape: .ramp, depth: 1)])])
        // 60 BPM: one beat a second, half a beat in at the target. A tenth of a second early, the
        // effect is a tenth of a beat further on.
        for (phase, offset, expected) in [(0.5, 0, [128, 128, 128, 255]), (0.0, 0, [32, 96, 192, 255]),
                                          (0.999, 0, [223, 159, 63, 255]), (0.4, -0.1, [128, 128, 128, 255]),
                                          (0.6, 0.1, [128, 128, 128, 255])] {
            clock.automationOffset = offset
            clock.setSource(.free(BeatTimeline(bpm: 60, anchorTime: target - phase - 8, beatAtAnchor: 0)))
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let result = processor.process(input: input, chain: chain, targetTimestamp: target, commandBuffer: buffer)
            let pixel = try read(result, buffer: buffer, device: device)
            for channel in 0..<4 {
                XCTAssertEqual(Int(pixel[channel]), expected[channel], accuracy: 1, "beat \(phase) channel \(channel)")
            }
        }
    }

    private func texture(device: MTLDevice, pixel: [UInt8]) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: pixel, bytesPerRow: 4)
        return texture
    }

    private func read(_ texture: MTLTexture, buffer: MTLCommandBuffer, device: MTLDevice) throws -> [UInt8] {
        let readback = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: readback,
                  destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        return Array(UnsafeBufferPointer(start: readback.contents().assumingMemoryBound(to: UInt8.self), count: 4))
    }
}
