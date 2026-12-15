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
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10), .render(sharing: false))
        // Same rate: the output renders, and the preview draws its frames.
        XCTAssertEqual(renderer.role(for: output, period: period + 0.0001, isOutput: true, now: 10.001),
                       .render(sharing: true))
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10.005), .show)
        // A faster preview renders, so it keeps its rate.
        XCTAssertEqual(renderer.role(for: output, period: 1.0 / 30, isOutput: true, now: 10.02), .show)
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10.021),
                       .render(sharing: true))
        // An output whose display link stopped is passed over.
        XCTAssertEqual(renderer.role(for: output, period: period, isOutput: true, now: 10.03), .render(sharing: true))
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10.25),
                       .render(sharing: false))
        // A closed output no longer counts at all, even if a late tick arrives.
        renderer.deactivate(renderSessionID: output)
        _ = renderer.role(for: output, period: period, isOutput: true, now: 10.255)
        XCTAssertEqual(renderer.role(for: preview, period: period, isOutput: false, now: 10.26),
                       .render(sharing: false))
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

    func testNewerOutputWinsOverOneStillEnding() throws {
        let renderer = try renderer()
        let preview = renderer.activate()
        let old = renderer.activate()
        let new = renderer.activate()
        defer { [preview, old, new].forEach { renderer.deactivate(renderSessionID: $0) } }
        let period = 1.0 / 60
        _ = renderer.role(for: old, period: period, isOutput: true, now: 20)
        XCTAssertEqual(renderer.role(for: new, period: period, isOutput: true, now: 20.005), .render(sharing: true))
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
