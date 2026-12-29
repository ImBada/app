import CoreVideo
import Metal
import os

/// Decodes HAP video, which FFmpeg here has no decoder for: its pictures are compressed textures that
/// the GPU reads itself. They come out as BGRA pictures, premultiplied and marked if they have alpha
/// (`SoftwareFrameConverter.hasAlpha`). The files do not say what their alpha is; it counts as not
/// multiplied into the color yet, as in other VJ apps.
/// Used by one thread at a time.
final class HapDecoder {
    private struct GPU {
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
    }

    /// Nil without a GPU that takes these textures. Every Mac's does, but not a virtual one.
    private static let gpu: GPU? = {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsBCTextureCompression,
              let queue = device.makeCommandQueue(),
              // The second is for unit tests, outside the app.
              let library = device.makeDefaultLibrary() ?? (try? device.makeDefaultLibrary(bundle: Bundle(for: HapDecoder.self)))
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "hapVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "hapFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        return (try? device.makeRenderPipelineState(descriptor: descriptor)).map { GPU(queue: queue, pipeline: $0) }
    }()

    /// Hap, Hap Alpha, Hap Q, Hap Q Alpha, Hap Alpha-Only and Hap R. Not Hap HDR.
    private static let tags = Set(["Hap1", "Hap5", "HapY", "HapM", "HapA", "Hap7"].map { tag in
        tag.utf8.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    })

    static func canDecode(_ parameters: AVCodecParameters) -> Bool {
        parameters.codec_type == AVMEDIA_TYPE_VIDEO
            && (parameters.codec_id == AV_CODEC_ID_HAP || tags.contains(parameters.codec_tag))
    }

    /// The timestamps of all frames of a HAP video, in order, if the file lists them: any of them can be
    /// decoded by itself. The files are large, so what needs only some frames should not read the others.
    static func frameTimestamps(of stream: UnsafeMutablePointer<AVStream>) -> [Int64]? {
        guard canDecode(stream.pointee.codecpar.pointee) else { return nil }
        let count = avformat_index_get_entries_count(stream)
        // Matroska has no count to compare with, and an edit list can leave some out.
        guard count > 0, Int64(count) >= stream.pointee.nb_frames, stream.pointee.nb_frames > 0 else { return nil }
        return (0..<count).compactMap { index in
            avformat_index_get_entry(stream, index).flatMap {
                $0.pointee.flags & AVINDEX_DISCARD_FRAME == 0 ? $0.pointee.timestamp : nil
            }
        }
    }

    private let gpu: GPU
    private let width: Int
    private let height: Int
    private var pool: CVPixelBufferPool?
    private var cache: CVMetalTextureCache?
    /// The compressed textures of the frame, one after the other.
    private var data: MTLBuffer?
    private var textures: [(format: HapFrame.TextureFormat, texture: MTLTexture)] = []

    init?(width: Int, height: Int) {
        guard let gpu = Self.gpu, (1...16384).contains(width), (1...16384).contains(height) else { return nil }
        self.gpu = gpu
        self.width = width
        self.height = height
    }

    /// Frees the pictures no one uses, those given up later too. Otherwise they wait to be used again and
    /// only more decoding frees them: on a deck that decodes nothing, they can add up to a full frame cache.
    func releaseUnusedPictures() {
        pool = nil
        cache = nil
    }

    private func makePool() {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        CVMetalTextureCacheCreate(nil, nil, gpu.queue.device, nil, &cache)
    }

    #if VJDECK_TESTING
    /// Of all decoders.
    static let pictureCountForTesting = OSAllocatedUnfairLock(initialState: 0)
    #endif

    /// The packet's picture, finished; nil when the packet is damaged.
    func picture(from packet: UnsafeRawBufferPointer) -> CVPixelBuffer? {
        #if VJDECK_TESTING
        Self.pictureCountForTesting.withLock { $0 += 1 }
        #endif
        // The decoding threads have no pool of their own that is ever emptied.
        return autoreleasepool {
            guard let frame = HapFrame(packet), let data = decompress(frame, from: packet) else { return nil }
            return draw(frame, from: data)
        }
    }

    private var blocksPerRow: Int { (width + 3) / 4 }
    private var rows: Int { (height + 3) / 4 }

    private func size(of texture: HapFrame.Texture) -> Int { blocksPerRow * rows * texture.format.bytesPerBlock }

    private func decompress(_ frame: HapFrame, from packet: UnsafeRawBufferPointer) -> MTLBuffer? {
        let total = frame.textures.reduce(0) { $0 + size(of: $1) }
        if data.map({ $0.length < total }) ?? true {
            data = gpu.queue.device.makeBuffer(length: total, options: .storageModeShared)
        }
        guard let data else { return nil }

        var parts: [(chunk: HapFrame.Chunk, target: Range<Int>)] = []
        var start = 0
        for texture in frame.textures {
            let end = start + size(of: texture)
            for chunk in texture.chunks {
                let source = UnsafeRawBufferPointer(rebasing: packet[chunk.source])
                let size = chunk.isSnappy
                    ? source.baseAddress.map { Int(VJDeckSnappyDecodedSize($0, source.count)) } ?? -1 : source.count
                guard size >= 0, size <= end - start else { return nil }
                parts.append((chunk, start..<start + size))
                start += size
            }
            guard start == end else { return nil }
        }

        let output = data.contents()
        func decompress(_ index: Int) -> Bool {
            let (chunk, target) = parts[index]
            guard let source = packet.baseAddress?.advanced(by: chunk.source.lowerBound) else { return false }
            if chunk.isSnappy {
                return VJDeckSnappyDecode(source, chunk.source.count, output + target.lowerBound, target.count)
            }
            memcpy(output + target.lowerBound, source, target.count)
            return true
        }
        guard parts.count > 1 else { return decompress(0) ? data : nil }
        let failed = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.concurrentPerform(iterations: parts.count) { index in
            if !decompress(index) { failed.withLock { $0 = true } }
        }
        return failed.withLock { $0 } ? nil : data
    }

    private func draw(_ frame: HapFrame, from data: MTLBuffer) -> CVPixelBuffer? {
        if pool == nil || cache == nil { makePool() }
        guard let pool, let cache, makeTextures(for: frame) else { return nil }
        var created: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
        guard let picture = created else { return nil }
        var target: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, picture, nil, .bgra8Unorm, width, height, 0, &target)
        guard let target, let targetTexture = CVMetalTextureGetTexture(target),
              let commands = gpu.queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return nil }

        var offset = 0
        for (format, texture) in textures {
            let bytesPerRow = blocksPerRow * format.bytesPerBlock
            blit.copy(from: data, sourceOffset: offset, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: bytesPerRow * rows,
                      sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                      to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
            offset += bytesPerRow * rows
        }
        blit.endEncoding()

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTexture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        // The alpha of Hap Q Alpha is a texture of its own, whichever comes first.
        let alpha = textures.count > 1 ? textures.first { $0.format == .alphaBC4 } : nil
        let color = textures.first { $0.format != .alphaBC4 } ?? textures[0]
        encoder.setRenderPipelineState(gpu.pipeline)
        encoder.setFragmentTexture(color.texture, index: 0)
        encoder.setFragmentTexture((alpha ?? color).texture, index: 1)
        var kind = UInt32(color.format.rawValue)
        encoder.setFragmentBytes(&kind, length: MemoryLayout<UInt32>.size, index: 0)
        var hasAlphaTexture: UInt32 = alpha == nil ? 0 : 1
        encoder.setFragmentBytes(&hasAlphaTexture, length: MemoryLayout<UInt32>.size, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commands.commit()
        // It is shown, kept and read by others, who all take pictures to be finished.
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return nil }

        SoftwareFrameConverter.mark(picture, hasAlpha: alpha != nil || color.format == .rgbaBC3 || color.format == .rgbaBC7)
        return picture
    }

    /// Reused until a frame is of another kind.
    private func makeTextures(for frame: HapFrame) -> Bool {
        guard textures.map(\.format) != frame.textures.map(\.format) else { return true }
        textures = []
        for format in frame.textures.map(\.format) {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format.metal, width: blocksPerRow * 4,
                                                                      height: rows * 4, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = .shaderRead
            guard let texture = gpu.queue.device.makeTexture(descriptor: descriptor) else {
                textures = []
                return false
            }
            textures.append((format, texture))
        }
        return true
    }
}

private extension HapFrame.TextureFormat {
    var metal: MTLPixelFormat {
        switch self {
        case .alphaBC4: .bc4_rUnorm
        case .rgbBC1: .bc1_rgba
        case .rgbaBC7: .bc7_rgbaUnorm
        case .rgbaBC3, .ycocgBC3: .bc3_rgba
        }
    }
}
