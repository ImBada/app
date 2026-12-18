import Metal
import XCTest

/// Effects that read earlier frames (`FXDefinition.frames`): Echo, Time Glitch
/// and the processor's frame rings behind them.
final class FXFrameHistoryTests: XCTestCase {
    private var device: MTLDevice!
    private var queue: MTLCommandQueue!
    private var processor: FXProcessor!
    /// Keeps four frames, one every 0.1 s.
    private let probe = FXDefinition(
        id: "test-frames", parameters: [FXParameter(id: "age", kind: .slider(range: 0...4, default: 0))],
        fragment: "fxTestFrames", frames: FXFrameHistory(capacity: 4, interval: { _ in 0.1 })
    )

    override func setUpWithError() throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        device = gpu
        queue = try XCTUnwrap(gpu.makeCommandQueue())
        processor = FXProcessor(pipelines: try FXPipelines(device: gpu, definitions: FXDefinition.all + [probe]))
    }

    private func probe(age: Float, id: UUID) -> FXInstance {
        FXInstance(probe, id: id, parameters: ["age": .slider(age)])
    }

    // MARK: - Storage

    func testFramesAreStoredAtMostAtAboutOneFrameOf1080p() {
        for (width, height, stored) in [(1920, 1080, (1920, 1080)), (1280, 720, (1280, 720)),
                                        (3840, 2160, (1920, 1080)), (7680, 4320, (1920, 1080)),
                                        (2560, 1440, (1280, 720)), (3841, 2161, (1921, 1081))] {
            let size = FXProcessor.frameSize(width: width, height: height)
            XCTAssertEqual(size.width, stored.0, "\(width) × \(height)")
            XCTAssertEqual(size.height, stored.1, "\(width) × \(height)")
        }
    }

    /// The ring is allocated off the render thread. Until it is ready, the
    /// step passes its input through, and the steps after it still alternate.
    func testTheRingIsAllocatedInTheBackgroundAndTheStepWaitsForIt() throws {
        let input = try texture(pixel: [10, 20, 30, 255])
        let effects = [FXInstance(.echo), FXInstance(.invert), FXInstance(.invert)]
        let first = try run(input, effects, at: 10)
        XCTAssertEqual(try pixels(first)[0..<4], [10, 20, 30, 255])
        XCTAssertEqual(processor.ringCount, 1)
        XCTAssertEqual(processor.captureCount, 0)
        processor.waitForFrameRings()
        XCTAssertEqual(try pixels(run(input, effects, at: 10 + 1.0 / 60))[0..<4], [10, 20, 30, 255])
        XCTAssertEqual(processor.ringCount, 1)
        XCTAssertEqual(processor.captureCount, 1)
        // Nine slices of one pixel.
        XCTAssertGreaterThanOrEqual(processor.ringBytes, 9 * 4)
    }

    /// Frames are stored by time: at 60 and 120 Hz the same moments are
    /// kept, and the shader finds the one closest to the age it asks for.
    func testStoredFramesArePickedByAgeAtAnyRate() throws {
        let id = UUID()
        func playback(rate: Double, age: Float) throws -> (blue: UInt8, count: UInt8) {
            processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [probe]))
            try warm([probe(age: age, id: id)])
            var last: [UInt8] = []
            for n in 0...Int(rate) {
                let time = Double(n) / rate
                // Blue counts hundredths of a second.
                let input = try texture(pixel: [UInt8((time * 100).rounded()), 0, 0, 255])
                last = try pixels(run(input, [probe(age: age, id: id)], at: 20 + time))
            }
            return (last[0], last[2])
        }
        // A second at 60 or 120 Hz stores 0, 0.1 … 1.0 s, of which four remain.
        for rate in [60.0, 120.0] {
            XCTAssertEqual(try playback(rate: rate, age: 0).blue, 100, "\(rate) Hz")
            XCTAssertEqual(try playback(rate: rate, age: 0).count, 4, "\(rate) Hz")
            XCTAssertEqual(try playback(rate: rate, age: 0.12).blue, 90, "\(rate) Hz")
            XCTAssertEqual(try playback(rate: rate, age: 0.26).blue, 70, "\(rate) Hz")
            XCTAssertEqual(try playback(rate: rate, age: 3).blue, 70, "\(rate) Hz: the oldest")
        }
    }

    /// A shorter interval applies from the next frame, not after the longer
    /// one would have ended.
    func testAShorterIntervalAppliesAtOnce() throws {
        let tunable = FXDefinition(
            id: "test-frames-interval",
            parameters: [FXParameter(id: "age", kind: .slider(range: 0...4, default: 0)),
                         FXParameter(id: "interval", kind: .slider(range: 0.01...1, default: 0.5))],
            fragment: "fxTestFrames",
            frames: FXFrameHistory(capacity: 4, interval: { Double($0.float("interval")) })
        )
        processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [tunable]))
        let id = UUID()
        func effect(_ interval: Float) -> FXInstance {
            FXInstance(tunable, id: id, parameters: ["interval": .slider(interval)])
        }
        try warm([effect(0.5)])
        let input = try texture(pixel: [50, 0, 0, 255])
        _ = try run(input, [effect(0.5)], at: 10)
        let stored = processor.captureCount
        // 17 ms is closer to 20 ms than the next frame, at 33 ms, will be.
        _ = try run(input, [effect(0.02)], at: 10 + 1.0 / 60)
        XCTAssertEqual(processor.captureCount, stored + 1)
        _ = try run(input, [effect(0.02)], at: 10 + 2.0 / 60)
        XCTAssertEqual(processor.captureCount, stored + 2)
    }

    /// Display links of different rates run one deck's effects with times
    /// that may go back a little. An earlier time stores nothing, so the
    /// stored times keep ascending for the searches over them.
    func testAnEarlierTimeFromAnotherDisplayLinkStoresNothing() throws {
        let id = UUID()
        let input = try texture(pixel: [50, 0, 0, 255])
        try warm([probe(age: 0, id: id)])
        _ = try run(input, [probe(age: 0, id: id)], at: 10)
        // Late, so the next frame is due half an interval on, at 10.24.
        _ = try run(input, [probe(age: 0, id: id)], at: 10.19)
        let stored = processor.captureCount
        _ = try run(input, [probe(age: 0, id: id)], at: 10.09)
        // Before 10.19, and within half a gap of 10.24 measured from 10.09.
        _ = try run(input, [probe(age: 0, id: id)], at: 10.1895)
        XCTAssertEqual(processor.captureCount, stored)
        _ = try run(input, [probe(age: 0, id: id)], at: 10.24)
        XCTAssertEqual(processor.captureCount, stored + 1)
    }

    /// After a pause of over a second, as when a window was closed, the
    /// frames start again from the current one, so no old picture returns.
    func testAPauseStartsTheFramesAgain() throws {
        let id = UUID()
        let old = try texture(pixel: [200, 0, 0, 255])
        let new = try texture(pixel: [50, 0, 0, 255])
        try warm([probe(age: 0.3, id: id)])
        for n in 0...30 { _ = try run(old, [probe(age: 0.3, id: id)], at: 30 + Double(n) / 60) }
        let resumed = try pixels(run(new, [probe(age: 0.3, id: id)], at: 32))
        XCTAssertEqual(resumed[0], 50)
        XCTAssertEqual(resumed[2], 1, "only the current frame")
        // A gap under a second keeps them.
        let kept = try pixels(run(old, [probe(age: 1, id: id)], at: 32.9))
        XCTAssertEqual(kept[0], 50)
        XCTAssertEqual(kept[2], 2)
    }

    /// Bypass, zero Mix and identity settings forget the frames but keep the
    /// ring. Removal frees it. A new size allocates a new ring, one at a time,
    /// while the old one keeps the effect drawing, and the frames move over.
    func testBypassKeepsTheRingRemovalFreesItAndResizingMovesTheFrames() throws {
        var effect = probe(age: 1, id: UUID())
        let old = try texture(pixel: [200, 0, 0, 255])
        let new = try texture(pixel: [50, 0, 0, 255])
        try warm([effect])
        _ = try run(old, [effect], at: 40.1)
        effect.enabled = false
        _ = try run(old, [effect, FXInstance(.invert)], at: 40.2)
        effect.enabled = true
        XCTAssertEqual(try pixels(run(new, [effect], at: 40.3))[0..<3], [50, 0, 1])
        effect.mix = 0
        processor.prepareHistory(for: FXChain([effect]))
        effect.mix = 1
        XCTAssertEqual(try pixels(run(new, [effect], at: 40.4))[2], 1)
        XCTAssertEqual(processor.ringCount, 1)
        XCTAssertGreaterThan(processor.ringBytes, 0)

        _ = try run(old, [FXInstance(.invert)], at: 40.5)
        XCTAssertEqual(processor.ringBytes, 0)
        _ = try run(old, [effect], at: 40.6)
        processor.waitForFrameRings()
        _ = try run(old, [effect], at: 40.65)
        XCTAssertEqual(processor.ringCount, 2)
        let bytes = processor.ringBytes
        XCTAssertGreaterThan(bytes, 0)
        let gate = DispatchSemaphore(value: 0)
        processor.ringGate = gate
        let large = try texture(width: 64, height: 64, pixel: [50, 0, 0, 255])
        XCTAssertEqual(try pixels(run(large, [effect], at: 40.7))[0..<3], [200, 0, 1],
                       "the old ring draws while the new size allocates")
        XCTAssertEqual(processor.ringCount, 3)
        XCTAssertEqual(processor.ringBytes, bytes)
        // A window being dragged: later sizes wait for this allocation. Big
        // enough that its ring outgrows the 1 × 1 one even where allocations
        // round up to 16 KB, as on the paravirtual GPU of CI runners.
        let larger = try texture(width: 128, height: 128, pixel: [50, 0, 0, 255])
        _ = try run(try texture(width: 48, height: 48, pixel: [50, 0, 0, 255]), [effect], at: 40.71)
        _ = try run(larger, [effect], at: 40.72)
        XCTAssertEqual(processor.ringCount, 3)
        processor.ringGate = nil
        gate.signal()
        processor.waitForFrameRings()
        _ = try run(larger, [effect], at: 40.73)
        XCTAssertEqual(processor.ringCount, 4, "the outdated size is dropped for the latest")
        XCTAssertEqual(processor.ringBytes, bytes)
        processor.waitForFrameRings()
        // The new ring has the frame stored at 40.65 and adds this one.
        XCTAssertEqual(try pixels(run(larger, [effect], at: 40.8))[0..<3], [200, 0, 2])
        XCTAssertGreaterThan(processor.ringBytes, bytes)
        XCTAssertEqual(processor.ringCount, 4)
    }

    /// A ring that could not be allocated is tried again a second later.
    func testAFailedAllocationIsTriedAgainASecondLater() throws {
        let effect = probe(age: 0, id: UUID())
        let input = try texture(pixel: [50, 0, 0, 255])
        processor.ringFailures = 1
        _ = try run(input, [effect], at: 1)
        processor.waitForFrameRings()
        XCTAssertEqual(try pixels(run(input, [effect], at: 1.5))[0..<3], [50, 0, 0])
        _ = try run(input, [effect], at: 2.4)
        XCTAssertEqual(processor.ringCount, 1)
        _ = try run(input, [effect], at: 2.5)
        XCTAssertEqual(processor.ringCount, 2)
        processor.waitForFrameRings()
        XCTAssertEqual(try pixels(run(input, [effect], at: 2.6))[0..<3], [50, 0, 1])
    }

    func testChainsListFrameEffectsWithBypassedOnesAndAnimateWithThem() {
        var echo = FXInstance(.echo)
        let glitch = FXInstance(.timeGlitch)
        let chain = FXChain([echo, glitch, FXInstance(.invert)])
        XCTAssertEqual(chain.frameIDs, [echo.id, glitch.id])
        XCTAssertTrue(FXChain([echo]).isAnimated)
        XCTAssertEqual(FXChain([echo]).steps.first?.frames?.interval ?? 0, 0.1, accuracy: 1e-6)
        XCTAssertEqual(FXChain([glitch]).steps.first?.frames?.interval ?? 0, 0.02, accuracy: 1e-6)
        let before = FXChain([echo]).historySignature
        echo.enabled = false
        let bypassed = FXChain([echo])
        XCTAssertEqual(bypassed.frameIDs, [echo.id])
        XCTAssertNotEqual(bypassed.historySignature, before)
        XCTAssertFalse(bypassed.isAnimated)
        echo.enabled = true
        echo.parameters["interval"] = .slider(0.3)
        XCTAssertEqual(FXChain([echo]).historySignature, before, "a value edit keeps the layout")
        echo.parameters["decay"] = .slider(1)
        XCTAssertTrue(FXChain([echo]).steps.isEmpty)
    }

    // MARK: - Echo

    /// A dot moving 120 px a second leaves echoes 12 px apart, 0.1 s, at
    /// 60 and at 120 Hz alike.
    func testEchoSpacingIsTheIntervalAt60And120Hz() throws {
        let effect = FXInstance(.echo, parameters: ["interval": .slider(0.1), "count": .slider(8),
                                                    "decay": .slider(0), "mode": .dropdown("Lighten")])
        func row(rate: Double) throws -> [Int] {
            processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [.echo]))
            try warm([effect], width: 256)
            var output: [UInt8] = []
            for n in 0...(Int(rate * 1.5) + Int(rate / 30)) {
                let time = Double(n) / rate
                let x = Int((time * 120).rounded())
                let input = try texture(width: 256, height: 1) { px, _ in px == x ? [255, 255, 255, 255] : [0, 0, 0, 255] }
                output = try pixels(run(input, [effect], at: 50 + time))
            }
            return stride(from: 0, to: output.count, by: 4).filter { output[$0 + 1] > 128 }.map { $0 / 4 }
        }
        // At 1.5333 s the dot is at 184. Frames were stored at 0, 0.1 … 1.5 s,
        // and the one closest to k × 0.1 s ago is the one stored at
        // 1.5 - k × 0.1 s, when the dot was at 180 - 12 k.
        let expected = [84, 96, 108, 120, 132, 144, 156, 168, 184]
        XCTAssertEqual(try row(rate: 60), expected)
        XCTAssertEqual(try row(rate: 120), expected)
    }

    /// An interval shorter than two frames still spaces the echoes by it on
    /// average: at 60 Hz, 20 ms stores frames 17 or 33 ms apart, close to a
    /// 20 ms grid, rather than every 33 ms, which would show some echoes twice.
    func testEchoesStayApartWhenTheIntervalIsNotAWholeNumberOfFrames() throws {
        let effect = FXInstance(.echo, parameters: ["interval": .slider(0.02), "count": .slider(8),
                                                    "decay": .slider(0), "mode": .dropdown("Lighten")])
        for rate in [60.0, 120.0] {
            processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [.echo]))
            try warm([effect], width: 256)
            var output: [UInt8] = []
            let last = Int(rate / 2)
            // The dot moves 300 px a second: 6 px every 20 ms.
            for n in 0...last {
                let x = Int((Double(n) / rate * 300).rounded())
                let input = try texture(width: 256, height: 1) { px, _ in px == x ? [255, 255, 255, 255] : [0, 0, 0, 255] }
                output = try pixels(run(input, [effect], at: 50 + Double(n) / rate))
            }
            let dots = stride(from: 0, to: output.count, by: 4).filter { output[$0 + 1] > 128 }.map { $0 / 4 }
            XCTAssertEqual(dots.count, 9, "\(rate) Hz: \(dots)")
            // Each echo is within a frame, 5 px, of k × 20 ms ago.
            for (k, dot) in dots.reversed().enumerated() {
                XCTAssertEqual(dot, 150 - 6 * k, accuracy: 5, "\(rate) Hz: \(dots)")
            }
        }
    }

    /// Average divides by the total weight, so a still picture is unchanged.
    /// Weights fall by (1 - decay) from echo to echo.
    func testEchoAverageKeepsAStillPictureAndDecayWeighsTheEchoes() throws {
        let gray = try texture(width: 2, height: 2, pixel: [60, 120, 180, 255])
        let still = FXInstance(.echo, parameters: ["count": .slider(8), "decay": .slider(0.5)])
        try warm([still], width: 2, height: 2)
        for n in 0...60 {
            XCTAssertEqual(try pixels(run(gray, [still], at: 60 + Double(n) / 60))[0..<4], [60, 120, 180, 255])
        }
        // One echo of black behind white, at half weight: 2/3 white.
        let effect = FXInstance(.echo, parameters: ["count": .slider(1), "decay": .slider(0.5)])
        let black = try texture(pixel: [0, 0, 0, 255])
        let white = try texture(pixel: [255, 255, 255, 255])
        processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [.echo]))
        try warm([effect])
        _ = try run(black, [effect], at: 70)
        XCTAssertEqual(try pixels(run(white, [effect], at: 70.1))[0..<4], [170, 170, 170, 255])
    }

    // MARK: - Time Glitch

    /// RGB mode at speed 0 shows red now, green half the delay ago and blue
    /// the full delay ago.
    func testTimeGlitchRGBSplitsChannelsInTime() throws {
        let effect = FXInstance(.timeGlitch, parameters: ["delay": .slider(0.3), "speed": .slider(0)])
        try warm([effect])
        var output: [UInt8] = []
        for n in 0...90 {
            let time = Double(n) / 60
            // Each channel counts hundredths of a second.
            let value = UInt8((time * 100).rounded())
            output = try pixels(run(texture(pixel: [value, value, value, 255]), [effect], at: 80 + time))
        }
        // Frames are stored on a 0.02 s grid, each within half a frame of it,
        // so at 1.5 s the delays land within 1/60 s of 0.15 and 0.3 s.
        XCTAssertEqual(Int(output[2]), 150)
        XCTAssertEqual(Int(output[1]), 135, accuracy: 2)
        XCTAssertEqual(Int(output[0]), 120, accuracy: 2)
        XCTAssertEqual(output[3], 255)
    }

    /// Block mode gives blocks their own delays within the maximum, and a
    /// still picture stays as it is.
    func testTimeGlitchBlocksTakeDelaysWithinTheMaximum() throws {
        let effect = FXInstance(.timeGlitch, parameters: ["mode": .dropdown("Block"), "delay": .slider(0.5),
                                                          "block": .slider(0.1), "speed": .slider(0)])
        try warm([effect], width: 64, height: 36)
        var output: [UInt8] = []
        for n in 0...90 {
            let time = Double(n) / 60
            let value = UInt8((time * 100).rounded())
            output = try pixels(run(texture(width: 64, height: 36, pixel: [value, value, value, 255]),
                                    [effect], at: 90 + time))
        }
        let values = Set(stride(from: 0, to: output.count, by: 4).map { Int(output[$0]) })
        XCTAssertGreaterThan(values.count, 4)
        XCTAssertTrue(values.allSatisfy { (98...150).contains($0) }, "\(values.sorted())")

        processor = FXProcessor(pipelines: try FXPipelines(device: device, definitions: [.timeGlitch]))
        let still = try texture(width: 64, height: 36, pixel: [30, 60, 90, 255])
        try warm([effect], width: 64, height: 36)
        for n in 0...30 {
            output = try pixels(run(still, [effect], at: 100 + Double(n) / 60))
        }
        XCTAssertTrue(stride(from: 0, to: output.count, by: 4).allSatisfy { Array(output[$0..<$0 + 4]) == [30, 60, 90, 255] })
    }

    // MARK: - Helpers

    /// Starts the effects' rings allocating long before the frames under test
    /// and waits for them, so those frames store from the first one on.
    private func warm(_ effects: [FXInstance], width: Int = 1, height: Int = 1) throws {
        _ = try run(texture(width: width, height: height, pixel: [0, 0, 0, 255]), effects, at: 1)
        processor.waitForFrameRings()
    }

    private func texture(width: Int = 1, height: Int = 1, pixel: [UInt8]) throws -> MTLTexture {
        try texture(width: width, height: height) { _, _ in pixel }
    }

    private func texture(width: Int, height: Int, pixel: (Int, Int) -> [UInt8]) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        var bytes: [UInt8] = []
        for y in 0..<height { for x in 0..<width { bytes += pixel(x, y) } }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: width * 4)
        return texture
    }

    private func run(_ input: MTLTexture, _ effects: [FXInstance], at time: TimeInterval) throws -> MTLTexture {
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let result = processor.process(input: input, chain: FXChain(effects),
                                       targetTimestamp: FXProcessor.timeEpoch + time, commandBuffer: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        return result
    }

    /// BGRA rows from the top.
    private func pixels(_ texture: MTLTexture) throws -> [UInt8] {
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
        let base = readback.contents().assumingMemoryBound(to: UInt8.self)
        return (0..<texture.height).flatMap { y in (0..<texture.width * 4).map { base[y * rowBytes + $0] } }
    }
}
