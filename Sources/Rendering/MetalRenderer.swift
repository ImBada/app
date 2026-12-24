import Foundation
import Metal
import MetalKit
import CoreVideo
import simd

struct VideoVertexUniforms {
    var transform: SIMD4<Float>
    var viewport: SIMD4<Float>

    static let identity = VideoVertexUniforms(
        transform: SIMD4<Float>(1, 1, 0, 1),
        viewport: SIMD4<Float>(1, 0, 0, 0)
    )

    static func make(
        baseScale: SIMD2<Float>,
        viewSize: CGSize,
        flipped: Bool,
        transform mediaTransform: MediaRenderTransform
    ) -> VideoVertexUniforms {
        let viewportAspect = max(Float(viewSize.width / max(viewSize.height, 1)), 0.0001)

        // The base scale already resolves fit/fill presentation. Apply only
        // the user-controlled zoom here before rotating in viewport space.
        var scale = baseScale * mediaTransform.zoomScale
        if flipped { scale.y = -scale.y }

        return VideoVertexUniforms(
            transform: SIMD4<Float>(
                scale.x,
                scale.y,
                mediaTransform.rotationRadians,
                mediaTransform.isMirroredHorizontally ? -1 : 1
            ),
            viewport: SIMD4<Float>(viewportAspect, 0, 0, 0)
        )
    }
}

/// Engine-exported browser frames (VJDeck's CEF build) carry their frame lease as a pixel-buffer
/// attachment: Chromium may rewrite the buffer as soon as the last reference to the pixel buffer is
/// gone. Releasing it right after encoding would let that happen while the GPU still reads it. A
/// texture made from such a buffer is therefore a texture view that owns the pixel buffer: command
/// buffers keep the textures they use until they complete, so the lease returns only after every
/// command buffer that reads the frame (Decks, Master Output, Syphon, effects, previews) finished.
/// The view is a new object per call, unlike the texture cache's texture, which the cache may keep
/// and hand out again and must not own the buffer. Other pixel buffers are returned unchanged.
enum LeasedFrameTexture {
    /// Set by `VJDeckVideoExportSession::OnVideoFrame` (VJDeckCEFVideoExport.mm).
    static let leaseAttachmentKey = "VJDeckVideoFrameLease" as CFString
    private static let ownerKey = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

    /// `texture` itself, or for a leased frame a view of it that keeps the frame's lease. Nil when
    /// that view cannot be made: the frame is then skipped rather than read without its lease.
    static func holdingLease(_ texture: MTLTexture, of pixelBuffer: CVPixelBuffer) -> MTLTexture? {
        guard carriesLease(pixelBuffer) else { return texture }
        guard let view = texture.makeTextureView(pixelFormat: texture.pixelFormat) else { return nil }
        own(pixelBuffer, by: view)
        return view
    }

    /// For a texture created for this call only (a view): keeps a leased frame's lease with it.
    static func attachLease(of pixelBuffer: CVPixelBuffer, to texture: MTLTexture) {
        if carriesLease(pixelBuffer) { own(pixelBuffer, by: texture) }
    }

    /// The frame's lease, an object of its own for every exported frame. Nil for other pixel buffers.
    static func lease(of pixelBuffer: CVPixelBuffer) -> AnyObject? {
        CVBufferCopyAttachment(pixelBuffer, leaseAttachmentKey, nil)
    }

    private static func carriesLease(_ pixelBuffer: CVPixelBuffer) -> Bool {
        lease(of: pixelBuffer) != nil
    }

    private static func own(_ pixelBuffer: CVPixelBuffer, by texture: MTLTexture) {
        objc_setAssociatedObject(texture, ownerKey, pixelBuffer, .OBJC_ASSOCIATION_RETAIN)
    }
}

/// A texture YUV frames are converted into, and which browser frame it holds. Decks and Master draw a
/// paused tab's frame on every vsync: converting it once keeps the pause as cheap as an RGB frame.
struct ConvertedFrame {
    var texture: MTLTexture?
    /// Weak: the picture goes back to its decoder as soon as the tab moves on. Frames without a
    /// lease are converted every time.
    private weak var lease: AnyObject?

    func holds(_ pixelBuffer: CVPixelBuffer) -> Bool {
        guard let lease else { return false }
        return lease === LeasedFrameTexture.lease(of: pixelBuffer)
    }

    /// Call once the conversion is encoded.
    mutating func converted(_ pixelBuffer: CVPixelBuffer) {
        lease = LeasedFrameTexture.lease(of: pixelBuffer)
    }

    /// The buffer that converts it may never run.
    mutating func invalidate() { lease = nil }
}

final class MetalRenderer {
    private struct StillImageCacheKey: Equatable {
        let sourceID: MediaRenderSourceID
        let transform: MediaRenderTransform
        let contentMode: MediaContentMode
        let textureWidth: Int
        let textureHeight: Int
        let canvasWidth: Int
        let canvasHeight: Int
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let bgraPipelineState: MTLRenderPipelineState
    private let opaqueBGRAPipelineState: MTLRenderPipelineState
    private let yuvPipelineState: MTLRenderPipelineState
    /// Premultiplied pictures over what the pass drew before.
    private let overPipelineState: MTLRenderPipelineState
    private let yuvOverPipelineState: MTLRenderPipelineState
    private let checkerboardPipelineState: MTLRenderPipelineState
    private let atlasTilePipelineState: MTLRenderPipelineState
    private static let opaqueSwizzle = MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .one)
    private static let pixelFormatViewAttributes = [
        kCVMetalTextureUsage: MTLTextureUsage([.shaderRead, .pixelFormatView]).rawValue
    ] as CFDictionary
    private var textureCache: CVMetalTextureCache?
    /// Offscreen BGRA texture for YUV→RGB conversion (reused, resized as needed)
    private var offscreen = ConvertedFrame()
    /// Source-resolution transformed still, kept separate from YUV conversion.
    private var stillImageTexture: MTLTexture?
    private var stillImageCacheKey: StillImageCacheKey?
    /// `makeOpaqueCopy`'s, reused.
    private var opaqueCopyTexture: MTLTexture?
    private let stillImageLock = NSLock()

    // Web browser previews keep independent queues. Decks and Master share
    // one queue for ordered access to the same tracked FX textures.
    static let deckCommandQueue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()

    init?(commandQueue: MTLCommandQueue? = MTLCreateSystemDefaultDevice()?.makeCommandQueue()) {
        guard let commandQueue else { return nil }
        let device = commandQueue.device
        self.device = device
        self.commandQueue = commandQueue

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        self.textureCache = cache

        // The bundle fallback finds the shaders when unit tests build the
        // renderer outside the app.
        let library = device.makeDefaultLibrary()
            ?? (try? device.makeDefaultLibrary(bundle: Bundle(for: MetalRenderer.self)))
        guard let library,
              let vertexFunction = library.makeFunction(name: "videoQuadVertex"),
              let atlasTileVertex = library.makeFunction(name: "atlasTileVertex"),
              let bgraFragment = library.makeFunction(name: "videoQuadFragment"),
              let opaqueBGRAFragment = library.makeFunction(name: "videoQuadOpaqueFragment"),
              let yuvFragment = library.makeFunction(name: "yuvToRGBFragment"),
              let checkerboardFragment = library.makeFunction(name: "checkerboardFragment") else {
            return nil
        }

        // BGRA pipeline (AVPlayer, swscale output)
        let bgraDesc = MTLRenderPipelineDescriptor()
        bgraDesc.vertexFunction = vertexFunction
        bgraDesc.fragmentFunction = bgraFragment
        bgraDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let opaqueBGRADesc = MTLRenderPipelineDescriptor()
        opaqueBGRADesc.vertexFunction = vertexFunction
        opaqueBGRADesc.fragmentFunction = opaqueBGRAFragment
        opaqueBGRADesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        // YUV pipeline (VideoToolbox output)
        let yuvDesc = MTLRenderPipelineDescriptor()
        yuvDesc.vertexFunction = vertexFunction
        yuvDesc.fragmentFunction = yuvFragment
        yuvDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let checkerboardDesc = MTLRenderPipelineDescriptor()
        checkerboardDesc.vertexFunction = vertexFunction
        checkerboardDesc.fragmentFunction = checkerboardFragment
        checkerboardDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        // Atlas tile pipeline (browser multi-source preview atlas)
        let atlasDesc = MTLRenderPipelineDescriptor()
        atlasDesc.vertexFunction = atlasTileVertex
        atlasDesc.fragmentFunction = bgraFragment
        atlasDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        do {
            self.bgraPipelineState = try device.makeRenderPipelineState(descriptor: bgraDesc)
            self.opaqueBGRAPipelineState = try device.makeRenderPipelineState(descriptor: opaqueBGRADesc)
            self.yuvPipelineState = try device.makeRenderPipelineState(descriptor: yuvDesc)
            self.atlasTilePipelineState = try device.makeRenderPipelineState(descriptor: atlasDesc)
            self.checkerboardPipelineState = try device.makeRenderPipelineState(descriptor: checkerboardDesc)
            bgraDesc.colorAttachments[0].blendsPremultipliedOver()
            self.overPipelineState = try device.makeRenderPipelineState(descriptor: bgraDesc)
            yuvDesc.colorAttachments[0].blendsPremultipliedOver()
            self.yuvOverPipelineState = try device.makeRenderPipelineState(descriptor: yuvDesc)
        } catch {
            print("Failed to create pipeline state: \(error)")
            return nil
        }
    }

    /// Stable source-resolution canvas that can contain the image's full
    /// horizontal extent at every rotation angle. Vertical overflow is clipped.
    static func stillImageCanvasSize(textureWidth: Int, textureHeight: Int) -> (width: Int, height: Int) {
        let diagonal = hypot(Double(textureWidth), Double(textureHeight))
        return (
            width: max(textureWidth, Int(ceil(diagonal))),
            height: textureHeight
        )
    }

    /// Creates a source-resolution canvas with the output aspect ratio. The
    /// canvas never exceeds the source dimensions, avoiding a preview-sized
    /// Syphon texture or an unnecessary intermediate upscale.
    static func fillCanvasSize(
        textureWidth: Int,
        textureHeight: Int,
        viewSize: CGSize
    ) -> (width: Int, height: Int) {
        guard textureWidth > 0, textureHeight > 0,
              viewSize.width > 0, viewSize.height > 0 else {
            return (width: max(1, textureWidth), height: max(1, textureHeight))
        }

        let textureAspect = Double(textureWidth) / Double(textureHeight)
        let viewAspect = viewSize.width / viewSize.height
        if textureAspect > viewAspect {
            return (
                width: max(1, Int((Double(textureHeight) * viewAspect).rounded())),
                height: textureHeight
            )
        }
        return (
            width: textureWidth,
            height: max(1, Int((Double(textureWidth) / viewAspect).rounded()))
        )
    }

    /// Create BGRA texture from pixel buffer (AVPlayer / swscale output)
    func texture(from pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache? = nil) -> MTLTexture? {
        guard let cache = cache ?? textureCache else { return nil }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixelBuffer, nil,
            .bgra8Unorm, width, height, 0, &cvTexture
        )

        guard status == kCVReturnSuccess, let cvTex = cvTexture,
              let texture = CVMetalTextureGetTexture(cvTex) else { return nil }
        return LeasedFrameTexture.holdingLease(texture, of: pixelBuffer)
    }

    /// The texture as shaders see it over black: a premultiplied picture with alpha 1 everywhere.
    /// No pass, but a blit still copies the alpha it has.
    static func opaqueView(of texture: MTLTexture) -> MTLTexture? {
        texture.makeTextureView(
            pixelFormat: texture.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1,
            swizzle: opaqueSwizzle
        )
    }

    /// Swizzled BGRA texture view with alpha forced to 1, so deck sources enter
    /// the premultiplied FX chain opaque with no extra GPU pass.
    func opaqueTexture(from pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache? = nil) -> MTLTexture? {
        guard let cache = cache ?? textureCache else { return nil }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixelBuffer, Self.pixelFormatViewAttributes,
            .bgra8Unorm, width, height, 0, &cvTexture
        )

        guard status == kCVReturnSuccess, let cvTex = cvTexture,
              let texture = CVMetalTextureGetTexture(cvTex),
              let view = Self.opaqueView(of: texture) else { return nil }
        // Already a new object per call: it can own the frame's lease itself.
        LeasedFrameTexture.attachLease(of: pixelBuffer, to: view)
        return view
    }

    /// The planes of a frame `YUVPlanes` can hold, as VideoToolbox decodes them.
    func yuvPlanes(from pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache? = nil) -> YUVPlanes? {
        (cache ?? textureCache).flatMap { YUVPlanes(pixelBuffer, cache: $0) }
    }

    /// Calculates a proportional presentation scale. Fill expands the shorter
    /// axis past the viewport without changing size as the source rotates.
    static func presentationScale(
        textureSize: SIMD2<Float>,
        viewSize: SIMD2<Float>,
        contentMode: MediaContentMode
    ) -> SIMD2<Float> {
        guard textureSize.x > 0, textureSize.y > 0, viewSize.x > 0, viewSize.y > 0 else {
            return SIMD2<Float>(1, 1)
        }
        let textureAspect = textureSize.x / textureSize.y
        let viewAspect = viewSize.x / viewSize.y

        if contentMode == .fill {
            if textureAspect > viewAspect {
                return SIMD2<Float>(textureAspect / viewAspect, 1.0)
            }
            return SIMD2<Float>(1.0, viewAspect / textureAspect)
        }

        if textureAspect > viewAspect {
            return SIMD2<Float>(1.0, viewAspect / textureAspect)
        }
        return SIMD2<Float>(textureAspect / viewAspect, 1.0)
    }

    /// What a premultiplied picture leaves of what its pass drew before it.
    enum PictureBlending {
        /// Nothing: its transparent parts are transparent in the target.
        case replace
        /// Nothing, and black shows through its transparent parts.
        case opaque
        /// What its transparent parts show.
        case over
    }

    func encodeRender(
        encoder: MTLRenderCommandEncoder,
        texture: MTLTexture,
        viewSize: CGSize,
        flipped: Bool = false,
        transform: MediaRenderTransform = .identity,
        contentMode: MediaContentMode = .fit,
        blending: PictureBlending = .replace
    ) {
        let scale = Self.presentationScale(
            textureSize: SIMD2<Float>(Float(texture.width), Float(texture.height)),
            viewSize: SIMD2<Float>(Float(viewSize.width), Float(viewSize.height)),
            contentMode: contentMode
        )
        var uniforms = VideoVertexUniforms.make(
            baseScale: scale,
            viewSize: viewSize,
            flipped: flipped,
            transform: transform
        )
        let pipeline = switch blending {
        case .replace: bgraPipelineState
        case .opaque: opaqueBGRAPipelineState
        case .over: overPipelineState
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    func encodeYUVRender(encoder: MTLRenderCommandEncoder, planes: YUVPlanes, viewSize: CGSize,
                         contentMode: MediaContentMode = .fit, blending: PictureBlending = .opaque) {
        let scale = Self.presentationScale(
            textureSize: SIMD2<Float>(Float(planes.y.width), Float(planes.y.height)),
            viewSize: SIMD2<Float>(Float(viewSize.width), Float(viewSize.height)),
            contentMode: contentMode
        )
        var uniforms = VideoVertexUniforms(
            transform: SIMD4<Float>(scale.x, scale.y, 0, 1),
            viewport: SIMD4<Float>(Float(viewSize.width / max(viewSize.height, 1)), 0, 0, 0)
        )
        encoder.setRenderPipelineState(blending == .over ? yuvOverPipelineState : yuvPipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
        planes.bind(to: encoder, keepsAlpha: blending != .opaque)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    func clearView(_ view: MTKView) {
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    func render(texture: MTLTexture, to view: MTKView) {
        guard let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return
        }

        encodeRender(encoder: encoder, texture: texture, viewSize: view.drawableSize)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    func renderAndGetCommandBufferYUV(planes: YUVPlanes, to view: MTKView) -> MTLCommandBuffer? {
        guard let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return nil
        }

        encodeYUVRender(encoder: encoder, planes: planes, viewSize: view.drawableSize)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        return commandBuffer
    }

    func renderAndGetCommandBuffer(texture: MTLTexture, to view: MTKView) -> MTLCommandBuffer? {
        guard let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return nil
        }

        encodeRender(encoder: encoder, texture: texture, viewSize: view.drawableSize)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        return commandBuffer
    }

    // MARK: - CAMetalLayer rendering (off-main-thread)

    private static func renderPassDescriptor(for drawable: CAMetalDrawable) -> MTLRenderPassDescriptor {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1)
        return rpd
    }

    /// Starts drawing a view. A transparent background shows as a checkerboard, which the picture
    /// drawn next goes `over`.
    private func makeViewEncoder(for drawable: CAMetalDrawable, background: OutputBackground,
                                 in commandBuffer: MTLCommandBuffer) -> MTLRenderCommandEncoder? {
        let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: Self.renderPassDescriptor(for: drawable))
        guard background == .transparent, let encoder else { return encoder }
        var uniforms = VideoVertexUniforms.identity
        var size = Self.checkerboardSquare
        encoder.setRenderPipelineState(checkerboardPipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
        encoder.setFragmentBytes(&size, length: MemoryLayout<Float>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        return encoder
    }

    /// The side of a deck view's checkerboard square, in pixels.
    private static let checkerboardSquare: Float = 16

    /// A copy of a Syphon frame, upright and over black, to publish: Syphon copies a frame that is
    /// already the way up it wants with its alpha. The copy is reused: the display link's only.
    func makeOpaqueCopy(ofSyphonFrame source: MTLTexture, into buffer: MTLCommandBuffer) -> MTLTexture? {
        if opaqueCopyTexture?.width != source.width || opaqueCopyTexture?.height != source.height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: source.width, height: source.height, mipmapped: false
            )
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            opaqueCopyTexture = device.makeTexture(descriptor: descriptor)
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = opaqueCopyTexture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let copy = opaqueCopyTexture, let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encodeRender(encoder: encoder, texture: source, viewSize: CGSize(width: source.width, height: source.height),
                     flipped: true, blending: .opaque)
        encoder.endEncoding()
        return copy
    }

    func releaseOpaqueCopy() { opaqueCopyTexture = nil }

    /// A transparent texture, for the one frame that clears a Syphon output.
    func makeClearTexture(width: Int, height: Int, into buffer: MTLCommandBuffer) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = device.makeTexture(descriptor: descriptor)
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let texture = pass.colorAttachments[0].texture,
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.endEncoding()
        return texture
    }

    func clearDrawable(_ drawable: CAMetalDrawable, background: OutputBackground = .black) {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = makeViewEncoder(for: drawable, background: background, in: commandBuffer) else { return }
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    func render(texture: MTLTexture, toDrawable drawable: CAMetalDrawable, viewSize: CGSize,
                background: OutputBackground = .black) {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = makeViewEncoder(for: drawable, background: background, in: commandBuffer) else { return }
        encodeRender(encoder: encoder, texture: texture, viewSize: viewSize, blending: background.viewBlending)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// Draws a browser frame, RGB or as decoded. False when it has no textures; nothing is presented then.
    func render(pixelBuffer: CVPixelBuffer, toDrawable drawable: CAMetalDrawable, viewSize: CGSize) -> Bool {
        if YUVPlanes.canHold(pixelBuffer) {
            guard let planes = yuvPlanes(from: pixelBuffer),
                  let commandBuffer = renderYUV(planes: planes, toDrawable: drawable, viewSize: viewSize) else { return false }
            commandBuffer.commit()
            return true
        }
        guard let texture = texture(from: pixelBuffer) else { return false }
        render(texture: texture, toDrawable: drawable, viewSize: viewSize)
        return true
    }

    /// Without a drawable, only the buffer: for a frame that goes to Syphon alone.
    func renderAndGetCommandBuffer(
        texture: MTLTexture,
        toDrawable drawable: CAMetalDrawable?,
        viewSize: CGSize,
        flipped: Bool = false,
        transform: MediaRenderTransform = .identity,
        background: OutputBackground = .black,
        into buffer: MTLCommandBuffer? = nil
    ) -> MTLCommandBuffer? {
        guard let commandBuffer = buffer ?? commandQueue.makeCommandBuffer() else { return nil }
        guard let drawable else { return commandBuffer }
        guard let encoder = makeViewEncoder(for: drawable, background: background, in: commandBuffer) else { return nil }
        encodeRender(
            encoder: encoder,
            texture: texture,
            viewSize: viewSize,
            flipped: flipped,
            transform: transform,
            blending: background.viewBlending
        )
        encoder.endEncoding()
        commandBuffer.present(drawable)
        return commandBuffer
    }

    /// Applies a still-image transform into a stable source-resolution canvas,
    /// then presents that exact transformed frame in the deck preview, when
    /// there is a drawable. The returned texture is suitable for Syphon
    /// publishing.
    func renderStillImageAndGetTexture(
        texture: MTLTexture,
        toDrawable drawable: CAMetalDrawable?,
        viewSize: CGSize,
        transform: MediaRenderTransform,
        sourceID: MediaRenderSourceID,
        contentMode: MediaContentMode = .fit,
        background: OutputBackground = .black,
        into buffer: MTLCommandBuffer? = nil
    ) -> (MTLCommandBuffer, MTLTexture)? {
        stillImageLock.lock()
        defer { stillImageLock.unlock() }

        guard let commandBuffer = buffer ?? commandQueue.makeCommandBuffer() else { return nil }

        let canvasSize = contentMode == .fill
            ? Self.fillCanvasSize(
                textureWidth: texture.width,
                textureHeight: texture.height,
                viewSize: viewSize
            )
            : Self.stillImageCanvasSize(
                textureWidth: texture.width,
                textureHeight: texture.height
            )
        let width = canvasSize.width
        let height = canvasSize.height
        if stillImageTexture == nil
            || stillImageTexture!.width != width
            || stillImageTexture!.height != height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            descriptor.usage = [.renderTarget, .shaderRead]
            stillImageTexture = device.makeTexture(descriptor: descriptor)
            stillImageCacheKey = nil
        }
        guard let stillImageTexture else { return nil }

        let cacheKey = StillImageCacheKey(
            sourceID: sourceID,
            transform: transform,
            contentMode: contentMode,
            textureWidth: texture.width,
            textureHeight: texture.height,
            canvasWidth: width,
            canvasHeight: height
        )
        if stillImageCacheKey != cacheKey {
            let offscreenPass = MTLRenderPassDescriptor()
            offscreenPass.colorAttachments[0].texture = stillImageTexture
            offscreenPass.colorAttachments[0].loadAction = .clear
            offscreenPass.colorAttachments[0].storeAction = .store
            offscreenPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: offscreenPass) else {
                return nil
            }
            encodeRender(
                encoder: encoder,
                texture: texture,
                viewSize: CGSize(width: width, height: height),
                transform: transform,
                contentMode: contentMode
            )
            encoder.endEncoding()
            stillImageCacheKey = cacheKey
        }

        guard let drawable else { return (commandBuffer, stillImageTexture) }
        guard let encoder = makeViewEncoder(for: drawable, background: background, in: commandBuffer) else {
            return nil
        }
        encodeRender(
            encoder: encoder,
            texture: stillImageTexture,
            viewSize: viewSize,
            contentMode: contentMode,
            blending: background.viewBlending
        )
        encoder.endEncoding()

        commandBuffer.present(drawable)
        return (commandBuffer, stillImageTexture)
    }

    func releaseStillImageResources() {
        stillImageLock.lock()
        defer { stillImageLock.unlock() }
        guard stillImageTexture != nil || stillImageCacheKey != nil else { return }
        stillImageTexture = nil
        stillImageCacheKey = nil
    }

    /// Draws YUV straight into the drawable, for when nothing needs the
    /// full-size BGRA frame that `renderYUVAndGetTexture` makes for Syphon.
    func renderYUV(planes: YUVPlanes, toDrawable drawable: CAMetalDrawable, viewSize: CGSize,
                   background: OutputBackground = .black) -> MTLCommandBuffer? {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = makeViewEncoder(for: drawable, background: background, in: commandBuffer) else { return nil }
        encodeYUVRender(encoder: encoder, planes: planes, viewSize: viewSize, blending: background.viewBlending)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        return commandBuffer
    }

    /// Without a drawable, only the BGRA frame, which has the alpha the video has. The caller must commit
    /// the buffer. Nil when the frame cannot be converted.
    func renderYUVAndGetTexture(from pixelBuffer: CVPixelBuffer, toDrawable drawable: CAMetalDrawable?,
                                viewSize: CGSize,
                                background: OutputBackground = .black) -> (MTLCommandBuffer, MTLTexture)? {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }

        // Pass 1: YUV → BGRA offscreen
        if !offscreen.holds(pixelBuffer) {
            guard let planes = yuvPlanes(from: pixelBuffer) else { return nil }
            let w = planes.y.width
            let h = planes.y.height
            if offscreen.texture?.width != w || offscreen.texture?.height != h {
                let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
                desc.usage = [.renderTarget, .shaderRead]
                offscreen.texture = device.makeTexture(descriptor: desc)
            }
            guard let texture = offscreen.texture else { return nil }
            let offscreenRPD = MTLRenderPassDescriptor()
            offscreenRPD.colorAttachments[0].texture = texture
            offscreenRPD.colorAttachments[0].loadAction = .clear
            offscreenRPD.colorAttachments[0].storeAction = .store
            offscreenRPD.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            offscreen.invalidate()
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: offscreenRPD) {
                var uniforms = VideoVertexUniforms.identity
                encoder.setRenderPipelineState(yuvPipelineState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
                planes.bind(to: encoder, keepsAlpha: true)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                encoder.endEncoding()
                offscreen.converted(pixelBuffer)
            }
        }
        guard let texture = offscreen.texture else { return nil }

        // Pass 2: BGRA to drawable
        guard let drawable else { return (commandBuffer, texture) }
        if let encoder = makeViewEncoder(for: drawable, background: background, in: commandBuffer) {
            encodeRender(encoder: encoder, texture: texture, viewSize: viewSize, blending: background.viewBlending)
            encoder.endEncoding()
        }

        commandBuffer.present(drawable)
        return (commandBuffer, texture)
    }

    func renderTile(
        texture: MTLTexture,
        uvRect: CGRect,
        toDrawable drawable: CAMetalDrawable
    ) {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        let rpd = Self.renderPassDescriptor(for: drawable)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }

        var uniforms = SIMD4<Float>(
            Float(uvRect.origin.x),
            Float(uvRect.origin.y),
            Float(uvRect.size.width),
            Float(uvRect.size.height)
        )
        encoder.setRenderPipelineState(atlasTilePipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// A separate cache for a thread that reads the same pixel buffers
    /// without this renderer's display link (CVMetalTextureCache is not
    /// documented as thread-safe).
    func makeTextureCache() -> CVMetalTextureCache? {
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        return cache
    }

    func flushTextureCache() {
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }
}

extension MTLRenderPipelineColorAttachmentDescriptor {
    /// Draws premultiplied color over what the target has.
    func blendsPremultipliedOver() {
        isBlendingEnabled = true
        sourceRGBBlendFactor = .one
        sourceAlphaBlendFactor = .one
        destinationRGBBlendFactor = .oneMinusSourceAlpha
        destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }
}

private extension OutputBackground {
    /// How a picture goes on this background in a view. A view ignores the alpha it is drawn with:
    /// `.replace` shows black through transparent parts.
    var viewBlending: MetalRenderer.PictureBlending { self == .transparent ? .over : .replace }
}
