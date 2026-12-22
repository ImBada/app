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

    private static func carriesLease(_ pixelBuffer: CVPixelBuffer) -> Bool {
        CVBufferCopyAttachment(pixelBuffer, leaseAttachmentKey, nil) != nil
    }

    private static func own(_ pixelBuffer: CVPixelBuffer, by texture: MTLTexture) {
        objc_setAssociatedObject(texture, ownerKey, pixelBuffer, .OBJC_ASSOCIATION_RETAIN)
    }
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
    private let atlasTilePipelineState: MTLRenderPipelineState
    private static let opaqueSwizzle = MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .one)
    private static let pixelFormatViewAttributes = [
        kCVMetalTextureUsage: MTLTextureUsage([.shaderRead, .pixelFormatView]).rawValue
    ] as CFDictionary
    private var textureCache: CVMetalTextureCache?
    /// Offscreen BGRA texture for YUV→RGB conversion (reused, resized as needed)
    private var offscreenTexture: MTLTexture?
    /// Source-resolution transformed still, kept separate from YUV conversion.
    private var stillImageTexture: MTLTexture?
    private var stillImageCacheKey: StillImageCacheKey?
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
              let yuvFragment = library.makeFunction(name: "yuvToRGBFragment") else {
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

        // YUV pipeline (VideoToolbox NV12 output)
        let yuvDesc = MTLRenderPipelineDescriptor()
        yuvDesc.vertexFunction = vertexFunction
        yuvDesc.fragmentFunction = yuvFragment
        yuvDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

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
              let view = texture.makeTextureView(
                  pixelFormat: .bgra8Unorm, textureType: .type2D, levels: 0..<1, slices: 0..<1,
                  swizzle: Self.opaqueSwizzle
              ) else { return nil }
        // Already a new object per call: it can own the frame's lease itself.
        LeasedFrameTexture.attachLease(of: pixelBuffer, to: view)
        return view
    }

    /// Create Y + UV textures from an 8-bit NV12 or 10-bit p010 pixel buffer
    /// (VideoToolbox HW output). 10-bit samples are stored in the high bits of
    /// 16-bit components; sampling via `.r16Unorm`/`.rg16Unorm` yields
    /// normalized floats nearly identical to the 8-bit case, so the same
    /// yuvToRGBFragment shader renders both correctly.
    func texturesNV12(from pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache? = nil) -> (y: MTLTexture, uv: MTLTexture)? {
        guard let cache = cache ?? textureCache else { return nil }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isTenBit = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let yPixelFmt: MTLPixelFormat = isTenBit ? .r16Unorm : .r8Unorm
        let uvPixelFmt: MTLPixelFormat = isTenBit ? .rg16Unorm : .rg8Unorm

        // Plane 0: Y (full resolution)
        var yTexRef: CVMetalTexture?
        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixelBuffer, nil,
            yPixelFmt, width, height, 0, &yTexRef
        )
        guard yStatus == kCVReturnSuccess, let yRef = yTexRef,
              let yTex = CVMetalTextureGetTexture(yRef) else { return nil }

        // Plane 1: UV (half resolution)
        var uvTexRef: CVMetalTexture?
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixelBuffer, nil,
            uvPixelFmt, width / 2, height / 2, 1, &uvTexRef
        )
        guard uvStatus == kCVReturnSuccess, let uvRef = uvTexRef,
              let uvTex = CVMetalTextureGetTexture(uvRef) else { return nil }

        return (y: yTex, uv: uvTex)
    }

    static func isNV12(_ pixelBuffer: CVPixelBuffer) -> Bool {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        return fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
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

    func encodeRender(
        encoder: MTLRenderCommandEncoder,
        texture: MTLTexture,
        viewSize: CGSize,
        flipped: Bool = false,
        transform: MediaRenderTransform = .identity,
        contentMode: MediaContentMode = .fit,
        opaque: Bool = false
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
        encoder.setRenderPipelineState(opaque ? opaqueBGRAPipelineState : bgraPipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    func encodeYUVRender(encoder: MTLRenderCommandEncoder, yTexture: MTLTexture, uvTexture: MTLTexture, viewSize: CGSize,
                         contentMode: MediaContentMode = .fit) {
        let scale = Self.presentationScale(
            textureSize: SIMD2<Float>(Float(yTexture.width), Float(yTexture.height)),
            viewSize: SIMD2<Float>(Float(viewSize.width), Float(viewSize.height)),
            contentMode: contentMode
        )
        var uniforms = VideoVertexUniforms(
            transform: SIMD4<Float>(scale.x, scale.y, 0, 1),
            viewport: SIMD4<Float>(Float(viewSize.width / max(viewSize.height, 1)), 0, 0, 0)
        )
        encoder.setRenderPipelineState(yuvPipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(yTexture, index: 0)
        encoder.setFragmentTexture(uvTexture, index: 1)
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

    /// Render YUV to offscreen BGRA texture (for Syphon) + to view. Returns (commandBuffer, bgraTexture).
    func renderYUVAndGetTexture(yTexture: MTLTexture, uvTexture: MTLTexture, to view: MTKView) -> (MTLCommandBuffer, MTLTexture)? {
        guard let drawable = view.currentDrawable,
              let viewRPD = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let w = yTexture.width
        let h = yTexture.height

        // Create/reuse offscreen texture at video resolution
        if offscreenTexture == nil || offscreenTexture!.width != w || offscreenTexture!.height != h {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            offscreenTexture = device.makeTexture(descriptor: desc)
        }

        guard let offscreen = offscreenTexture else { return nil }

        // Pass 1: YUV → BGRA offscreen (full resolution, no aspect fitting)
        let offscreenRPD = MTLRenderPassDescriptor()
        offscreenRPD.colorAttachments[0].texture = offscreen
        offscreenRPD.colorAttachments[0].loadAction = .clear
        offscreenRPD.colorAttachments[0].storeAction = .store
        offscreenRPD.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: offscreenRPD) {
            // Full-frame render (no aspect scaling — 1:1)
            var uniforms = VideoVertexUniforms.identity
            encoder.setRenderPipelineState(yuvPipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
            encoder.setFragmentTexture(yTexture, index: 0)
            encoder.setFragmentTexture(uvTexture, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()
        }

        // Pass 2: Render offscreen BGRA to view (with aspect fitting)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: viewRPD) {
            encodeRender(encoder: encoder, texture: offscreen, viewSize: view.drawableSize)
            encoder.endEncoding()
        }

        commandBuffer.present(drawable)
        return (commandBuffer, offscreen)
    }

    func renderAndGetCommandBufferYUV(yTexture: MTLTexture, uvTexture: MTLTexture, to view: MTKView) -> MTLCommandBuffer? {
        guard let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return nil
        }

        encodeYUVRender(encoder: encoder, yTexture: yTexture, uvTexture: uvTexture, viewSize: view.drawableSize)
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

    func clearDrawable(_ drawable: CAMetalDrawable, presentAt presentTime: CFTimeInterval? = nil) {
        let rpd = Self.renderPassDescriptor(for: drawable)
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.endEncoding()
        commandBuffer.present(drawable, at: presentTime)
        commandBuffer.commit()
    }

    func render(texture: MTLTexture, toDrawable drawable: CAMetalDrawable, viewSize: CGSize,
                presentAt presentTime: CFTimeInterval? = nil) {
        let rpd = Self.renderPassDescriptor(for: drawable)
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encodeRender(encoder: encoder, texture: texture, viewSize: viewSize)
        encoder.endEncoding()
        commandBuffer.present(drawable, at: presentTime)
        commandBuffer.commit()
    }

    func renderAndGetCommandBuffer(
        texture: MTLTexture,
        toDrawable drawable: CAMetalDrawable,
        viewSize: CGSize,
        flipped: Bool = false,
        transform: MediaRenderTransform = .identity,
        into buffer: MTLCommandBuffer? = nil,
        presentAt presentTime: CFTimeInterval? = nil
    ) -> MTLCommandBuffer? {
        let rpd = Self.renderPassDescriptor(for: drawable)
        guard let commandBuffer = buffer ?? commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        encodeRender(
            encoder: encoder,
            texture: texture,
            viewSize: viewSize,
            flipped: flipped,
            transform: transform
        )
        encoder.endEncoding()
        commandBuffer.present(drawable, at: presentTime)
        return commandBuffer
    }

    /// Applies a still-image transform into a stable source-resolution canvas,
    /// then presents that exact transformed frame in the deck preview. The
    /// returned texture is suitable for Syphon publishing.
    func renderStillImageAndGetTexture(
        texture: MTLTexture,
        toDrawable drawable: CAMetalDrawable,
        viewSize: CGSize,
        transform: MediaRenderTransform,
        sourceID: MediaRenderSourceID,
        contentMode: MediaContentMode = .fit,
        into buffer: MTLCommandBuffer? = nil,
        presentAt presentTime: CFTimeInterval? = nil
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

        let drawablePass = Self.renderPassDescriptor(for: drawable)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: drawablePass) else {
            return nil
        }
        encodeRender(
            encoder: encoder,
            texture: stillImageTexture,
            viewSize: viewSize,
            contentMode: contentMode
        )
        encoder.endEncoding()

        commandBuffer.present(drawable, at: presentTime)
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
    func renderYUV(yTexture: MTLTexture, uvTexture: MTLTexture, toDrawable drawable: CAMetalDrawable, viewSize: CGSize,
                   presentAt presentTime: CFTimeInterval? = nil) -> MTLCommandBuffer? {
        let rpd = Self.renderPassDescriptor(for: drawable)
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        encodeYUVRender(encoder: encoder, yTexture: yTexture, uvTexture: uvTexture, viewSize: viewSize)
        encoder.endEncoding()
        commandBuffer.present(drawable, at: presentTime)
        return commandBuffer
    }

    func renderYUVAndGetTexture(yTexture: MTLTexture, uvTexture: MTLTexture, toDrawable drawable: CAMetalDrawable, viewSize: CGSize,
                                presentAt presentTime: CFTimeInterval? = nil) -> (MTLCommandBuffer, MTLTexture)? {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }

        let w = yTexture.width
        let h = yTexture.height
        if offscreenTexture == nil || offscreenTexture!.width != w || offscreenTexture!.height != h {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            offscreenTexture = device.makeTexture(descriptor: desc)
        }
        guard let offscreen = offscreenTexture else { return nil }

        // Pass 1: YUV → BGRA offscreen
        let offscreenRPD = MTLRenderPassDescriptor()
        offscreenRPD.colorAttachments[0].texture = offscreen
        offscreenRPD.colorAttachments[0].loadAction = .clear
        offscreenRPD.colorAttachments[0].storeAction = .store
        offscreenRPD.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: offscreenRPD) {
            var uniforms = VideoVertexUniforms.identity
            encoder.setRenderPipelineState(yuvPipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
            encoder.setFragmentTexture(yTexture, index: 0)
            encoder.setFragmentTexture(uvTexture, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()
        }

        // Pass 2: BGRA to drawable
        let rpd = Self.renderPassDescriptor(for: drawable)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
            encodeRender(encoder: encoder, texture: offscreen, viewSize: viewSize)
            encoder.endEncoding()
        }

        commandBuffer.present(drawable, at: presentTime)
        return (commandBuffer, offscreen)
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
