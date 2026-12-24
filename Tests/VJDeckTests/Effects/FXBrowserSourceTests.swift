import CoreVideo
import Metal
import QuartzCore
import XCTest

/// Browser Source's picture: where the page goes, what of it is clear, and when a deck draws it anew.
final class FXBrowserSourceTests: XCTestCase {
    private static let width = 160, height = 90
    private let gray: [UInt8] = [90, 90, 90, 255], red: [UInt8] = [0, 0, 255, 255], white: [UInt8] = [255, 255, 255, 255]
    private var renderer: MetalRenderer!

    override func setUpWithError() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        renderer = try XCTUnwrap(MetalRenderer(commandQueue: MetalRenderer.deckCommandQueue))
        _ = try FXPipelines.shared(device: renderer.device)
    }

    private func texture(_ width: Int, _ height: Int, _ color: [UInt8]) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        let texture = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: [[UInt8]](repeating: color, count: width * height).flatMap { $0 }, bytesPerRow: width * 4)
        return texture
    }

    private struct Picture {
        let width: Int
        let bytes: [UInt8]
        subscript(x: Int, y: Int) -> [UInt8] { Array(bytes[(y * width + x) * 4..<(y * width + x) * 4 + 4]) }
    }

    private func read(_ texture: MTLTexture) throws -> Picture {
        let row = texture.width * 4
        let bytes = try XCTUnwrap(renderer.device.makeBuffer(length: row * texture.height, options: .storageModeShared))
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: bytes, destinationOffset: 0,
                  destinationBytesPerRow: row, destinationBytesPerImage: row * texture.height)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        return Picture(width: texture.width, bytes: Array(UnsafeRawBufferPointer(start: bytes.contents(), count: bytes.length)))
    }

    private func effect(_ parameters: [String: FXValue] = [:], mix: Float = 1, blend: FXBlendMode = .normal) -> FXInstance {
        FXInstance(.browserSource, mix: mix, blendMode: blend, parameters: [
            "page": .text("file:///page.html"), "pageSize": .point(SIMD2(300, 300)),
        ].merging(parameters) { $1 })
    }

    /// The effect over a gray picture. The page is square.
    private func draw(_ effect: FXInstance, page: [UInt8]?, pageSide: Int = 30) throws -> Picture {
        let processor = FXProcessor(device: renderer.device)
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        let pages = try page.map { [effect.id: FXPagePicture(texture: try texture(pageSide, pageSide, $0), revision: 1)] } ?? [:]
        let result = processor.process(input: try texture(Self.width, Self.height, gray), chain: FXChain([effect]),
                                       targetTimestamp: FXProcessor.timeEpoch + 1, commandBuffer: buffer, pages: pages)
        buffer.commit()
        buffer.waitUntilCompleted()
        return try read(result)
    }

    /// The columns of the middle row that the page covers.
    private func columns(_ picture: Picture, row: Int = 45) -> ClosedRange<Int>? {
        let covered = (0..<Self.width).filter { picture[$0, row] == red }
        guard let first = covered.first, let last = covered.last, covered.count == last - first + 1 else { return nil }
        return first...last
    }

    // MARK: The picture

    func testThePageGoesWhereItIsPlacedAtItsSize() throws {
        // As high as the picture: 90 of its 160 columns.
        XCTAssertEqual(columns(try draw(effect(), page: red)), 35...124)
        // Whatever the page is drawn with.
        XCTAssertEqual(columns(try draw(effect(), page: red, pageSide: 200)), 35...124)
        let small = try draw(effect(["size": .slider(0.5), "place": .point(SIMD2(0.25, 0.5))]), page: red)
        // 45 rows from 22.5 on: the first and the last are half covered.
        XCTAssertEqual(columns(small)?.count ?? 0, 44, accuracy: 1)
        XCTAssertEqual(columns(small)?.lowerBound ?? 0, 18, accuracy: 1)
        XCTAssertEqual(small[40, 20], gray)
        XCTAssertEqual(small[40, 24], red)
        XCTAssertEqual(columns(try draw(effect(["size": .slider(2)]), page: red)), 0...159)
        let wide = try draw(effect(["pageSize": .point(SIMD2(600, 100))]), page: red)
        XCTAssertEqual(columns(wide), 0...159)
        XCTAssertEqual(wide[80, 28], gray)
        XCTAssertEqual(wide[80, 34], red)
    }

    func testThePagesClearPartsShowThePictureOrWhite() throws {
        let half: [UInt8] = [0, 0, 128, 128]
        XCTAssertEqual(try draw(effect(), page: [0, 0, 0, 0])[80, 45], gray)
        let over = try draw(effect(), page: half)[80, 45]
        for (value, expected) in zip(over, [45, 45, 173, 255]) { XCTAssertEqual(Int(value), expected, accuracy: 2) }
        let opaque: [String: FXValue] = ["transparent": .toggle(false)]
        XCTAssertEqual(try draw(effect(opaque), page: [0, 0, 0, 0])[80, 45], white)
        for (value, expected) in zip(try draw(effect(opaque), page: half)[80, 45], [127, 127, 255, 255]) {
            XCTAssertEqual(Int(value), expected, accuracy: 2)
        }
        XCTAssertEqual(try draw(effect(opaque), page: half)[10, 45], gray, "only the page is white")
    }

    func testOnlyThePageBlendsAndMixes() throws {
        let multiplied = try draw(effect(blend: .multiply), page: red)
        XCTAssertEqual(multiplied[80, 45], [0, 0, 90, 255])
        XCTAssertEqual(multiplied[10, 45], gray)
        let mixed = try draw(effect(mix: 0.5), page: red)
        for (value, expected) in zip(mixed[80, 45], [45, 45, 172, 255]) { XCTAssertEqual(Int(value), expected, accuracy: 2) }
        XCTAssertEqual(mixed[10, 45], gray)
    }

    func testWithoutAPictureThePageIsSkipped() throws {
        XCTAssertEqual(try draw(effect(), page: nil)[80, 45], gray)
    }

    // MARK: Decks and Master

    private func pixels() throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, Self.width, Self.height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 255, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    /// A paused deck draws once for each picture of the page, and not at all while the page stands still.
    func testADeckDrawsOnceForEachPictureOfThePage() throws {
        let output = DeckFXOutput(renderer: renderer)
        let store = FXPageStore(), feed = FXPageFeed(), effect = effect()
        store.setFeeds([effect.id: feed])
        output.pageStore = store
        output.setChain(FXChain([effect]))
        let frame = MediaFrameSnapshot(pixelBuffer: try pixels(), renderState: .identity, sourceID: nil, fxOutput: output)
        func encode(at time: Double) throws -> DeckFXOutput.Result {
            let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
            let result = DeckFXOutput.encode(frame, at: time, into: buffer).0
            buffer.commit()
            buffer.waitUntilCompleted()
            return try XCTUnwrap(result)
        }
        let without = try encode(at: 1)
        XCTAssertEqual(try read(without.texture)[80, 45], white)
        XCTAssertEqual(try encode(at: 2).revision, without.revision)
        feed.add(try FXPagePicturesTests.surface(30, 30))
        let first = try encode(at: 3)
        XCTAssertEqual(try read(first.texture)[80, 45], red)
        XCTAssertEqual(try encode(at: 4).revision, first.revision, "it stands still")
        feed.add(try FXPagePicturesTests.surface(30, 30, [255, 0, 0, 255]))
        let second = try encode(at: 5)
        XCTAssertNotEqual(second.revision, first.revision)
        XCTAssertEqual(try read(second.texture)[80, 45], [255, 0, 0, 255])
        // 300 × 300 in 160 × 90.
        XCTAssertEqual(feed.takeDensity(), 0.3, accuracy: 0.001)
    }

    func testMasterShowsThePage() throws {
        let master = try XCTUnwrap(MasterMixerRenderer())
        let store = FXPageStore(), feed = FXPageFeed(), effect = effect()
        store.setFeeds([effect.id: feed])
        feed.add(try FXPagePicturesTests.surface(30, 30))
        master.pageStore = store
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let deck = MediaFrameSnapshot(pixelBuffer: try pixels(), renderState: .identity, sourceID: nil)
        let (buffer, final) = try XCTUnwrap(master.renderBlended(
            renderSessionID: session, frameA: deck, frameB: nil, targetTimestamp: 1, crossfade: 0, blendMode: 1,
            fxChain: FXChain([effect]), toDrawable: nil, viewSize: CGSize(width: Self.width, height: Self.height)
        ))
        buffer.commit()
        buffer.waitUntilCompleted()
        let picture = try read(final)
        XCTAssertEqual(picture[80, 45], red)
        XCTAssertEqual(picture[10, 45], white)
    }
}
