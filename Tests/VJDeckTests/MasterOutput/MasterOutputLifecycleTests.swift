import Metal
import QuartzCore
import XCTest

final class MasterOutputLifecycleTests: XCTestCase {
    private func renderer() throws -> MasterMixerRenderer {
        guard let renderer = MasterMixerRenderer() else {
            throw XCTSkip("Metal device or test shader library is unavailable")
        }
        return renderer
    }

    private func texture(_ bgra: [UInt8], on device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 2, height: 2, mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let pixels = Array(repeating: bgra, count: 4).flatMap { $0 }
        texture.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: pixels, bytesPerRow: 8)
        return texture
    }

    /// The first BGRA pixel.
    private func render(
        _ renderer: MasterMixerRenderer,
        session: UInt64,
        a: MTLTexture?, b: MTLTexture?,
        crossfade: Float, opacity: Float = 1
    ) throws -> [UInt8] {
        Array(try pixels(renderer, session: session, a: a, b: b, crossfade: crossfade, opacity: opacity)[0..<4])
    }

    /// Every BGRA pixel of a `size` × `size` output.
    private func pixels(
        _ renderer: MasterMixerRenderer,
        session: UInt64,
        a: MTLTexture?, b: MTLTexture?,
        crossfade: Float, opacity: Float = 1, blendMode: Int32 = 1, size: Int = 2
    ) throws -> [UInt8] {
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: size, height: size)
        guard let drawable = layer.nextDrawable() else {
            throw XCTSkip("Offscreen CAMetalLayer drawable is unavailable")
        }
        let rendered = try XCTUnwrap(renderer.renderBlended(
            renderSessionID: session,
            frameA: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: a),
            frameB: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: b),
            targetTimestamp: 0,
            crossfade: crossfade, blendMode: blendMode, opacity: opacity,
            toDrawable: drawable, viewSize: CGSize(width: size, height: size)
        ))
        rendered.0.commit()
        rendered.0.waitUntilCompleted()
        XCTAssertEqual(rendered.0.status, .completed)
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        rendered.1.getBytes(&bytes, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        return bytes
    }

    func testSessionReplacementInvalidatesOldAndKeepsNewSession() throws {
        let renderer = try renderer()
        let first = renderer.activate()
        let second = renderer.activate()
        XCTAssertNotEqual(first, second)
        renderer.deactivate(renderSessionID: first)
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        let blue = try texture([255, 0, 0, 255], on: renderer.device)
        let pixel = try render(renderer, session: second, a: red, b: blue, crossfade: 0)
        XCTAssertGreaterThan(pixel[2], 245)
        XCTAssertLessThan(pixel[0], 10)
        renderer.deactivate(renderSessionID: second)
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: 2, height: 2)
        if let drawable = layer.nextDrawable() {
            XCTAssertNil(renderer.renderBlended(
                renderSessionID: second,
                frameA: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: red),
                frameB: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: blue),
                targetTimestamp: 0,
                crossfade: 0, toDrawable: drawable, viewSize: CGSize(width: 2, height: 2)
            ))
        }
    }

    func testBlendEndpointsMissingDeckAndOpacity() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        let blue = try texture([255, 0, 0, 255], on: renderer.device)
        let a = try render(renderer, session: session, a: red, b: blue, crossfade: 0)
        XCTAssertGreaterThan(a[2], 245)
        XCTAssertLessThan(a[0], 10)
        let b = try render(renderer, session: session, a: red, b: blue, crossfade: 1)
        XCTAssertGreaterThan(b[0], 245)
        XCTAssertLessThan(b[2], 10)
        let middle = try render(renderer, session: session, a: red, b: blue, crossfade: 0.5)
        XCTAssertGreaterThan(middle[0], 100)
        XCTAssertGreaterThan(middle[2], 100)
        XCTAssertLessThan(middle[0], 155)
        XCTAssertLessThan(middle[2], 155)
        let absent = try render(renderer, session: session, a: nil, b: blue, crossfade: 0)
        XCTAssertEqual(Array(absent[0...2]), [0, 0, 0])
        let transparent = try render(renderer, session: session, a: red, b: blue, crossfade: 0.5, opacity: 0)
        XCTAssertEqual(Array(transparent[0...2]), [0, 0, 0])
    }

    /// At a fader endpoint, a lower opacity only dims what opacity 1 shows. No
    /// transition draws part of the other deck or its highlight there.
    func testEndpointsShowOneDeckDimmedInEveryMode() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        let blue = try texture([255, 0, 0, 255], on: renderer.device)
        for mode in MasterBlendMode.allCases {
            for (crossfade, expected) in [(Float(0), [0, 0, 128]), (1, [128, 0, 0])] {
                let output = try pixels(renderer, session: session, a: red, b: blue, crossfade: crossfade,
                                        opacity: 0.5, blendMode: mode.rawValue, size: 32)
                let worst = stride(from: 0, to: output.count, by: 4).map { pixel in
                    (0..<3).map { abs(Int(output[pixel + $0]) - expected[$0]) }.max()!
                }.max()!
                XCTAssertLessThanOrEqual(worst, 2, "\(mode) at \(crossfade)")
            }
        }
    }

    // MARK: - One render per refresh

    func testOneViewRendersAndTheOtherShows() throws {
        let renderer = try renderer()
        let preview = renderer.activate()
        let output = renderer.activate()
        defer {
            renderer.deactivate(renderSessionID: preview)
            renderer.deactivate(renderSessionID: output)
        }
        let period = 1.0 / 60
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10),
                       .render(sharing: false, publishing: true))
        // Same rate: the output renders, and the preview draws its frames.
        XCTAssertEqual(renderer.role(for: output, period: period + 0.0001, isOutput: true, now: 10.001),
                       .render(sharing: true, publishing: true))
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10.005), .show)
        // A faster preview leads, so it keeps its rate, and a slower output
        // renders for its own vsync instead of showing the preview's frames.
        XCTAssertEqual(renderer.role(for: output, period: 1.0 / 30, isOutput: true, now: 10.02),
                       .render(sharing: true, publishing: false))
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10.021),
                       .render(sharing: true, publishing: true))
        // An output whose display link stopped is passed over.
        XCTAssertEqual(renderer.role(for: output, period: period, isOutput: true, now: 10.03),
                       .render(sharing: true, publishing: true))
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10.25),
                       .render(sharing: false, publishing: true))
        // A closed output no longer counts at all, even if a late tick arrives.
        renderer.deactivate(renderSessionID: output)
        _ = renderer.role(for: output, period: period, isOutput: true, now: 10.255)
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10.26),
                       .render(sharing: false, publishing: true))
    }

    func testOnlyASlowerOutputRendersBesideTheLeader() throws {
        let renderer = try renderer()
        let preview = renderer.activate()
        let output = renderer.activate()
        defer {
            renderer.deactivate(renderSessionID: preview)
            renderer.deactivate(renderSessionID: output)
        }
        // A 50 Hz output beside a 60 Hz preview renders for its own vsync.
        _ = renderer.role(for: preview, period: 1.0 / 60, isOutput: false, now: 30)
        XCTAssertEqual(renderer.role(for: output, period: 1.0 / 50, isOutput: true, now: 30.001),
                       .render(sharing: true, publishing: false))
        // A preview slower than the output, at 30 Hz, still shows the output's frames.
        XCTAssertEqual(renderer.role(for: preview, period: 1.0 / 30, isOutput: false, now: 30.002), .show)
        XCTAssertEqual(renderer.role(for: output, period: 1.0 / 50, isOutput: true, now: 30.003),
                       .render(sharing: true, publishing: true))
    }

    func testSharedFrameShowsWhatTheRenderingViewRendered() throws {
        let renderer = try renderer()
        let output = renderer.activate()
        let preview = renderer.activate()
        defer {
            renderer.deactivate(renderSessionID: output)
            renderer.deactivate(renderSessionID: preview)
        }
        _ = renderer.role(for: output, period: 1.0 / 60, isOutput: true)
        XCTAssertEqual(renderer.role(for: preview, period: 1.0 / 60, isOutput: false), .show)
        XCTAssertNil(renderer.latestSharedFrame())

        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.drawableSize = CGSize(width: 2, height: 2)
        guard let drawable = layer.nextDrawable(), let shown = layer.nextDrawable() else {
            throw XCTSkip("Offscreen CAMetalLayer drawable is unavailable")
        }
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        let blue = try texture([255, 0, 0, 255], on: renderer.device)
        let rendered = try XCTUnwrap(renderer.renderBlended(
            renderSessionID: output,
            frameA: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: red),
            frameB: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: blue),
            targetTimestamp: 0, crossfade: 0,
            toDrawable: drawable, viewSize: CGSize(width: 2, height: 2), sharing: true
        ))
        rendered.0.commit()
        rendered.0.waitUntilCompleted()
        let deadline = Date().addingTimeInterval(2)
        while renderer.latestSharedFrame() == nil && Date() < deadline { usleep(1000) }
        let frame = try XCTUnwrap(renderer.latestSharedFrame())
        XCTAssertEqual(frame.serial, 1)

        let buffer = try XCTUnwrap(renderer.show(frame, renderSessionID: preview, toDrawable: shown))
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        var pixel = [UInt8](repeating: 0, count: 4)
        shown.texture.getBytes(&pixel, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        XCTAssertGreaterThan(pixel[2], 245)
        XCTAssertLessThan(pixel[0], 10)

        // With one view left, the slots are released.
        renderer.deactivate(renderSessionID: preview)
        XCTAssertNil(renderer.latestSharedFrame())
        XCTAssertNil(renderer.show(frame, renderSessionID: preview, toDrawable: shown))
    }

    func testHistoryChainRendersInVsyncOrder() throws {
        let renderer = try renderer()
        let output = renderer.activate()
        let preview = renderer.activate()
        defer {
            renderer.deactivate(renderSessionID: output)
            renderer.deactivate(renderSessionID: preview)
        }
        let feedback = FXChain([FXInstance(.feedback)])
        XCTAssertTrue(feedback.keepsHistory)
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        func render(_ session: UInt64, at target: CFTimeInterval,
                    chain: FXChain?) throws -> (MTLCommandBuffer, MTLTexture)? {
            let layer = CAMetalLayer()
            layer.device = renderer.device
            layer.pixelFormat = .bgra8Unorm
            layer.drawableSize = CGSize(width: 2, height: 2)
            guard let drawable = layer.nextDrawable() else {
                throw XCTSkip("Offscreen CAMetalLayer drawable is unavailable")
            }
            let rendered = renderer.renderBlended(
                renderSessionID: session,
                frameA: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: red),
                frameB: nil, targetTimestamp: target, crossfade: 0, fxChain: chain,
                toDrawable: drawable, viewSize: CGSize(width: 2, height: 2), sharing: true
            )
            rendered?.0.commit()
            rendered?.0.waitUntilCompleted()
            return rendered
        }

        // A 30 Hz output renders the vsync after next before the 60 Hz preview
        // draws the one between. Its frame is shared as soon as it is encoded.
        XCTAssertNotNil(try render(output, at: 10 + 2.0 / 60, chain: feedback))
        XCTAssertEqual(renderer.latestSharedFrame()?.target, 10 + 2.0 / 60)
        // The preview cannot feed the chain an earlier frame after a later
        // one; it shows the output's frame instead.
        XCTAssertNil(try render(preview, at: 10 + 1.0 / 60, chain: feedback))
        XCTAssertEqual(renderer.latestSharedFrame()?.serial, 1)
        // Without history, each view draws its own vsync.
        XCTAssertNotNil(try render(preview, at: 10 + 1.0 / 60, chain: nil))
        XCTAssertNotNil(try render(preview, at: 10 + 1.0 / 60, chain: FXChain([FXInstance(.invert)])))
        // Later vsyncs render again, and the same vsync twice is not out of order.
        XCTAssertNotNil(try render(preview, at: 10 + 3.0 / 60, chain: feedback))
        XCTAssertNotNil(try render(output, at: 10 + 3.0 / 60, chain: feedback))
        XCTAssertEqual(renderer.latestSharedFrame()?.target, 10 + 3.0 / 60)
    }

    /// The Master window controller keeps its renderer after the window
    /// closes. With no view rendering, a timer releases the effects'
    /// textures, and a reopened view makes them again off the render thread
    /// (#140). Times are real, so the timers race nothing here.
    func testClosedMasterReleasesItsEffectTextures() throws {
        let renderer = try renderer()
        _ = try FXPipelines.loader(device: renderer.device).wait()
        let invert = FXChain([FXInstance(.invert)])
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        func render(_ session: UInt64, at target: CFTimeInterval) throws -> [UInt8] {
            let layer = CAMetalLayer()
            layer.device = renderer.device
            layer.pixelFormat = .bgra8Unorm
            layer.drawableSize = CGSize(width: 2, height: 2)
            guard let drawable = layer.nextDrawable() else {
                throw XCTSkip("Offscreen CAMetalLayer drawable is unavailable")
            }
            let rendered = try XCTUnwrap(renderer.renderBlended(
                renderSessionID: session,
                frameA: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: red),
                frameB: nil, targetTimestamp: target, crossfade: 0, fxChain: invert,
                toDrawable: drawable, viewSize: CGSize(width: 2, height: 2)
            ))
            // The effect output is private: copy it out to read it. Reading
            // it directly crashes on the paravirtual GPU of CI runners.
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: rendered.1.pixelFormat, width: 1, height: 1, mipmapped: false
            )
            descriptor.storageMode = .shared
            let copy = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
            let blit = try XCTUnwrap(rendered.0.makeBlitCommandEncoder())
            blit.copy(from: rendered.1, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                      to: copy, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
            blit.endEncoding()
            rendered.0.commit()
            rendered.0.waitUntilCompleted()
            var pixel = [UInt8](repeating: 0, count: 4)
            copy.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            return pixel
        }
        func isInverted(_ pixel: [UInt8]) -> Bool { pixel[0] > 245 && pixel[2] < 10 }

        let first = renderer.activate()
        let start = CACurrentMediaTime()
        XCTAssertTrue(isInverted(try render(first, at: start)))
        let held = renderer.fxHeldBytes
        XCTAssertGreaterThan(held, 0)
        XCTAssertFalse(renderer.isFXReleaseScheduled)
        renderer.releaseIdleFX(at: start + 100)
        XCTAssertEqual(renderer.fxHeldBytes, held, "a view still renders")

        renderer.deactivate(renderSessionID: first)
        XCTAssertTrue(renderer.isFXReleaseScheduled)
        renderer.releaseIdleFX(at: start + FXProcessor.idleRelease - 1)
        XCTAssertEqual(renderer.fxHeldBytes, held)
        XCTAssertTrue(renderer.isFXReleaseScheduled, "checks again once the wait is over")
        renderer.releaseIdleFX(at: start + FXProcessor.idleRelease)
        XCTAssertEqual(renderer.fxHeldBytes, 0)
        XCTAssertFalse(renderer.isFXReleaseScheduled)

        let second = renderer.activate()
        defer { renderer.deactivate(renderSessionID: second) }
        let plain = try render(second, at: CACurrentMediaTime())
        XCTAssertTrue(plain[2] > 245 && plain[0] < 10, "plain until the textures are ready: \(plain)")
        renderer.waitForPreparedFX()
        XCTAssertTrue(isInverted(try render(second, at: CACurrentMediaTime())))
        XCTAssertEqual(renderer.fxHeldBytes, held)
    }

    func testSharedFrameIsPublishedOnceEnqueued() throws {
        let renderer = try renderer()
        let output = renderer.activate()
        let preview = renderer.activate()
        defer {
            renderer.deactivate(renderSessionID: output)
            renderer.deactivate(renderSessionID: preview)
        }
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.drawableSize = CGSize(width: 2, height: 2)
        guard let drawable = layer.nextDrawable(), let shown = layer.nextDrawable() else {
            throw XCTSkip("Offscreen CAMetalLayer drawable is unavailable")
        }
        let rendered = try XCTUnwrap(renderer.renderBlended(
            renderSessionID: output,
            frameA: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: red),
            frameB: nil, targetTimestamp: 5, crossfade: 0,
            toDrawable: drawable, viewSize: CGSize(width: 2, height: 2), sharing: true
        ))
        // Before the rendering view commits: a view drawing it now runs later on the queue.
        XCTAssertEqual(rendered.0.status, .enqueued)
        let frame = try XCTUnwrap(renderer.latestSharedFrame())
        XCTAssertEqual(frame.target, 5)
        let buffer = try XCTUnwrap(renderer.show(frame, renderSessionID: preview, toDrawable: shown))
        buffer.commit()
        rendered.0.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(rendered.0.status, .completed)
        var pixel = [UInt8](repeating: 0, count: 4)
        shown.texture.getBytes(&pixel, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        XCTAssertGreaterThan(pixel[2], 245)
        XCTAssertLessThan(pixel[0], 10)
    }

    func testNewerOutputWinsOverOneStillEnding() throws {
        let renderer = try renderer()
        let preview = renderer.activate()
        let old = renderer.activate()
        let new = renderer.activate()
        defer { [preview, old, new].forEach { renderer.deactivate(renderSessionID: $0) } }
        let period = 1.0 / 60
        _ = renderer.role(for: old, period: period, isOutput: true, now: 20)
        XCTAssertEqual(renderer.role(for: new, period: period, isOutput: true, now: 20.005),
                       .render(sharing: true, publishing: true))
        XCTAssertEqual(renderer.role(for: old, period: period, isOutput: true, now: 20.01), .show)
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 20.012), .show)
    }

    func testSharedSlotsCycleAndFollowTheOutputSize() throws {
        let renderer = try renderer()
        let output = renderer.activate()
        let preview = renderer.activate()
        defer {
            renderer.deactivate(renderSessionID: output)
            renderer.deactivate(renderSessionID: preview)
        }
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        var slots: [ObjectIdentifier] = []
        for (index, size) in [2, 2, 2, 2, 4].enumerated() {
            let layer = CAMetalLayer()
            layer.device = renderer.device
            layer.pixelFormat = .bgra8Unorm
            layer.drawableSize = CGSize(width: size, height: size)
            guard let drawable = layer.nextDrawable() else {
                throw XCTSkip("Offscreen CAMetalLayer drawable is unavailable")
            }
            let rendered = try XCTUnwrap(renderer.renderBlended(
                renderSessionID: output,
                frameA: .init(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: red),
                frameB: nil, targetTimestamp: Double(index), crossfade: 0,
                toDrawable: drawable, viewSize: CGSize(width: size, height: size), sharing: true
            ))
            // The buffer keeps the place it was encoded in, even if committed later.
            XCTAssertEqual(rendered.0.status, .enqueued)
            rendered.0.commit()
            rendered.0.waitUntilCompleted()
            let deadline = Date().addingTimeInterval(2)
            while (renderer.latestSharedFrame()?.serial ?? 0) < UInt64(index + 1) && Date() < deadline { usleep(1000) }
            let frame = try XCTUnwrap(renderer.latestSharedFrame())
            XCTAssertEqual(frame.serial, UInt64(index + 1))
            XCTAssertEqual(frame.texture.width, size)
            slots.append(ObjectIdentifier(frame.texture))
        }
        XCTAssertEqual(Set(slots[0..<3]).count, MasterMixerRenderer.sharedSlotCount)
        XCTAssertEqual(slots[3], slots[0])
        XCTAssertFalse(slots[0..<4].contains(slots[4]))
    }
}
