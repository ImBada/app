import CoreVideo
import Foundation
import Metal
import Synchronization

/// One producer per deck, shared by its display link and both Master views.
/// The lock protects the value snapshot, Metal resources and last encoded frame.
final class DeckFXOutput: @unchecked Sendable {
    typealias Frame = PlayerViewModel.MediaFrameSnapshot

    struct Result {
        let texture: MTLTexture
        let revision: UInt64
        let producesAlpha: Bool
    }

    // Master can cull the hidden input before taking any producer locks.
    // The encoded result carries the actual flag for the snapshot rendered.
    private let keyed = Atomic<Bool>(false)
    var producesAlpha: Bool { keyed.load(ordering: .relaxed) }

    private let renderer: MetalRenderer
    private let processor: FXProcessor
    private let lock = NSLock()
    private var chain = FXChain()
    /// The newest value edit, which the next encode applies, so that a mapped
    /// knob never waits for a frame being encoded.
    private let pendingChain = Mutex<FXChain?>(nil)
    /// Main thread only: the history layout last applied under the lock.
    private var appliedSignature: FXChain.HistorySignature?
    private var conversion: MTLTexture?
    private let conversionPass = MTLRenderPassDescriptor()

    // Keep the pixel buffer alive so a pool cannot recycle its identity.
    private var pixels: CVPixelBuffer?
    private var syphonFrameID: UInt64?
    private var stillID: MediaRenderSourceID?
    private var lastTime: TimeInterval = 0
    private var result: Result?
    private var revision: UInt64 = 0

    /// The pipelines compile in the background. Until they are ready, frames
    /// pass through without effects, and no result is kept.
    init(renderer: MetalRenderer, pipelines: FXPipelines.Loader? = nil) {
        self.renderer = renderer
        processor = FXProcessor(loader: pipelines ?? FXPipelines.loader(device: renderer.device))
        conversionPass.colorAttachments[0].loadAction = .dontCare
        conversionPass.colorAttachments[0].storeAction = .store
    }

    #if VJDECK_TESTING
    /// Edits that waited for the lock.
    private(set) var lockedChainCount = 0
    #endif

    /// Called on the main thread for each edit. Like Master's `prepareFX`, only
    /// an edit that changes the history layout waits for a frame being
    /// encoded. So does one that leaves no steps, since no encode would follow
    /// to free the last frame and the effects' textures.
    func setChain(_ snapshot: FXChain) {
        keyed.store(snapshot.producesAlpha, ordering: .relaxed)
        if !snapshot.steps.isEmpty, snapshot.historySignature == appliedSignature {
            pendingChain.withLock { $0 = snapshot }
            return
        }
        appliedSignature = snapshot.historySignature
        lock.lock()
        defer { lock.unlock() }
        #if VJDECK_TESTING
        lockedChainCount += 1
        #endif
        pendingChain.withLock { $0 = nil }
        applyLocked(snapshot)
    }

    private func applyLocked(_ snapshot: FXChain) {
        guard chain.version != snapshot.version else { return }
        // Give the conversion texture mip levels whenever the chain may need
        // them, so the processor generates them in place instead of copying.
        if let conversion, (conversion.mipmapLevelCount > 1) != snapshot.mipmappedTextures {
            setConversion(width: conversion.width, height: conversion.height, mipmapped: snapshot.mipmappedTextures)
        }
        chain = snapshot
        result = nil
        pixels = nil
        processor.prepareHistory(for: snapshot)
    }

    /// Reserve the shared queue position *before* publishing any cache hit or
    /// miss. Even a reader committed first will run after its producer, and
    /// before later reuse of the processor's ping-pong or history textures.
    /// Callers must commit the buffer even if subsequent presentation fails.
    static func encode(_ a: Frame?, _ b: Frame? = nil, at time: TimeInterval,
                       into buffer: MTLCommandBuffer) -> (Result?, Result?) {
        var first = a?.fxOutput
        var second = b?.fxOutput
        guard first != nil || second != nil else { return (nil, nil) }
        // Master reserves both decks together. Lock in the same order for A/B
        // and B/A, and only once if the same deck is routed to both sides.
        if first === second { second = nil }
        if let left = first, let right = second, ObjectIdentifier(left) > ObjectIdentifier(right) {
            swap(&first, &second)
        }
        first?.lock.lock()
        second?.lock.lock()
        defer {
            second?.lock.unlock()
            first?.lock.unlock()
        }
        let left = a.flatMap { $0.fxOutput?.encodeLocked($0, at: time, into: buffer) }
        let right = a?.fxOutput === b?.fxOutput ? left
            : b.flatMap { $0.fxOutput?.encodeLocked($0, at: time, into: buffer) }
        if left != nil || right != nil { buffer.enqueue() }
        return (left, right)
    }

    private func encodeLocked(_ frame: Frame, at time: TimeInterval, into buffer: MTLCommandBuffer) -> Result? {
        if let edit = pendingChain.withLock({ pending in defer { pending = nil }; return pending }) {
            applyLocked(edit)
        }
        guard !chain.steps.isEmpty, processor.isReady,
              frame.pixelBuffer != nil || frame.syphonTexture != nil else { return nil }
        let state = frame.renderState
        let still = state.isStillImage ? frame.sourceID : nil
        let syphon = frame.syphonTexture == nil ? nil : frame.syphonFrameID
        let sameTick = abs(time - lastTime) < 1.0 / 120
        let sameInput = syphon == syphonFrameID && still == stillID
            && (syphon != nil || still != nil || pixels === frame.pixelBuffer)
        // Effects see the upright source. The deck and Master canvases apply
        // the still transform afterwards and key their caches on it, so a
        // rotating still reuses a static chain's result.
        if let result, sameInput, !chain.isAnimated || sameTick {
            return result
        }

        let input: MTLTexture
        if let texture = frame.syphonTexture {
            guard let upright = convert(texture, uv: nil, into: buffer) else { return nil }
            input = upright
        } else if let pixels = frame.pixelBuffer {
            if MetalRenderer.isNV12(pixels) {
                guard let planes = renderer.texturesNV12(from: pixels),
                      let bgra = convert(planes.y, uv: planes.uv, into: buffer) else { return nil }
                input = bgra
            } else {
                guard let bgra = renderer.opaqueTexture(from: pixels) else { return nil }
                input = bgra
            }
        } else {
            return nil
        }

        let texture = processor.process(input: input, chain: chain, targetTimestamp: time, commandBuffer: buffer)
        revision &+= 1
        result = Result(texture: texture, revision: revision, producesAlpha: chain.producesAlpha)
        pixels = frame.pixelBuffer
        syphonFrameID = syphon
        stillID = still
        lastTime = time
        return result
    }

    /// Only YUV and upside-down Syphon frames need a normalization pass.
    private func convert(_ source: MTLTexture, uv: MTLTexture?, into buffer: MTLCommandBuffer) -> MTLTexture? {
        let width = source.width
        let height = source.height
        if conversion?.width != width || conversion?.height != height {
            setConversion(width: width, height: height, mipmapped: chain.mipmappedTextures)
        }
        guard let conversion, let encoder = buffer.makeRenderCommandEncoder(descriptor: conversionPass) else {
            return nil
        }
        let size = CGSize(width: width, height: height)
        if let uv {
            renderer.encodeYUVRender(encoder: encoder, yTexture: source, uvTexture: uv, viewSize: size)
        } else {
            renderer.encodeRender(encoder: encoder, texture: source, viewSize: size, flipped: true, opaque: true)
        }
        encoder.endEncoding()
        return conversion
    }

    private func setConversion(width: Int, height: Int, mipmapped: Bool) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: mipmapped
        )
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .renderTarget]
        conversion = renderer.device.makeTexture(descriptor: descriptor)
        conversionPass.colorAttachments[0].texture = conversion
    }

    #if VJDECK_TESTING
    var conversionLevels: Int { conversion?.mipmapLevelCount ?? 0 }
    var fxCopyCount: Int { processor.copyCount }
    var fxMipmapCount: Int { processor.mipmapCount }
    #endif
}
