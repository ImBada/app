import Foundation
import Metal
import simd

/// Recursive Metal layer compositor for Master Output's Layers Mode.
/// Owns all layered compositing pipelines, per-deck caches, and per-depth ping-pong canvases
/// so `MasterMixerRenderer` stays focused on viewer sharing, A-B transitions, and Master FX.
/// All methods are called while the owning `MasterMixerRenderer` holds its `renderLock`.
final class MasterLayerCompositor {
    struct DeckSurfaceCache {
        var offscreen: MTLTexture?
        var transformed: MTLTexture?
        var transformedKey: MasterMixerRenderer.StillImageCacheKey?
    }

    private struct PingPongCanvas {
        var a: MTLTexture?
        var b: MTLTexture?
    }

    private struct RenderContext {
        let host: MasterMixerRenderer
        let frameA: PlayerViewModel.MediaFrameSnapshot?
        let frameB: PlayerViewModel.MediaFrameSnapshot?
        let layerFrames: [Int: PlayerViewModel.MediaFrameSnapshot]
        let fxResults: [ObjectIdentifier: DeckFXOutput.Result]
        let crossfade: Float
        let transitionDirection: Float
        let transitionOrigin: Float
        let abBlendMode: Int32
        let outSize: CGSize
        let commandBuffer: MTLCommandBuffer
    }

    private let device: MTLDevice
    private let bgraPipelineState: MTLRenderPipelineState
    private let bgraOpaquePipelineState: MTLRenderPipelineState
    private let overPipelineState: MTLRenderPipelineState
    private let layerCompositePipelineState: MTLRenderPipelineState
    private let layerFinalizePipelineState: MTLRenderPipelineState
    private let transparentTexture: MTLTexture

    private var regularDeckCaches: [Int: DeckSurfaceCache] = [:]
    private var layerScratchTexture: MTLTexture?
    private var abLayerTexture: MTLTexture?
    private var layerCanvases: [PingPongCanvas] = []

    init?(
        device: MTLDevice,
        library: MTLLibrary,
        vertexFunction: MTLFunction,
        bgraPipelineState: MTLRenderPipelineState,
        overPipelineState: MTLRenderPipelineState
    ) {
        guard let bgraOpaqueFn = library.makeFunction(name: "videoQuadOpaqueFragment"),
              let layerCompositeFn = library.makeFunction(name: "masterLayerCompositeFragment"),
              let layerFinalizeFn = library.makeFunction(name: "masterLayerFinalizeFragment") else {
            return nil
        }

        let makePipeline: (MTLFunction) throws -> MTLRenderPipelineState = { fn in
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFunction
            desc.fragmentFunction = fn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        do {
            self.bgraOpaquePipelineState = try makePipeline(bgraOpaqueFn)
            self.layerCompositePipelineState = try makePipeline(layerCompositeFn)
            self.layerFinalizePipelineState = try makePipeline(layerFinalizeFn)
        } catch {
            print("[MasterLayerCompositor] Failed to create pipeline: \(error)")
            return nil
        }

        let clearDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false
        )
        clearDesc.usage = [.shaderRead]
        guard let transparent = device.makeTexture(descriptor: clearDesc) else { return nil }
        let clear: [UInt8] = [0, 0, 0, 0]
        transparent.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: clear, bytesPerRow: 4)

        self.device = device
        self.bgraPipelineState = bgraPipelineState
        self.overPipelineState = overPipelineState
        self.transparentTexture = transparent
    }

    // MARK: - Lifecycle

    func clearStillImageResources() {
        for key in regularDeckCaches.keys {
            regularDeckCaches[key]?.transformed = nil
            regularDeckCaches[key]?.transformedKey = nil
        }
    }

    func clearAllResources() {
        guard !regularDeckCaches.isEmpty || layerScratchTexture != nil || abLayerTexture != nil || !layerCanvases.isEmpty else {
            return
        }
        regularDeckCaches.removeAll()
        layerScratchTexture = nil
        abLayerTexture = nil
        layerCanvases.removeAll()
    }

    // MARK: - Entry Point

    func render(
        stack: MasterLayerStack,
        host: MasterMixerRenderer,
        frameA: PlayerViewModel.MediaFrameSnapshot?,
        frameB: PlayerViewModel.MediaFrameSnapshot?,
        layerFrames: [Int: PlayerViewModel.MediaFrameSnapshot],
        reading reads: UInt64,
        targetTimestamp: CFTimeInterval,
        crossfade: Float,
        transitionDirection: Float,
        transitionOrigin: Float,
        abBlendMode: Int32,
        masterOpacity: Float,
        composite: MTLTexture,
        outSize: CGSize,
        commandBuffer: MTLCommandBuffer
    ) -> [Int: MTLTexture]? {
        if masterOpacity <= 0 {
            let (_, pictures) = DeckFXOutput.encode(frames: [], reading: reads, at: targetTimestamp, into: commandBuffer)
            clearStillImageResources()
            host.clearTextureLocked(composite, commandBuffer: commandBuffer)
            return pictures
        }

        let abVisible = stack.isABMixerEffectivelyVisible
        let showA = abVisible && (crossfade < 1 || frameB?.fxOutput?.producesAlpha == true)
        let showB = abVisible && (crossfade > 0 || frameA?.fxOutput?.producesAlpha == true)
        let activeA = showA ? frameA : nil
        let activeB = showB ? frameB : nil

        let activeDecks = stack.activeRegularDeckNumbers()
        var framesToEncode: [PlayerViewModel.MediaFrameSnapshot] = []
        if let activeA { framesToEncode.append(activeA) }
        if let activeB { framesToEncode.append(activeB) }
        for deck in activeDecks.sorted() {
            if let frame = layerFrames[deck] {
                framesToEncode.append(frame)
            }
        }

        regularDeckCaches = regularDeckCaches.filter { activeDecks.contains($0.key) }

        let (fxResults, pictures) = DeckFXOutput.encode(
            frames: framesToEncode,
            reading: reads,
            at: targetTimestamp,
            into: commandBuffer
        )

        let ctx = RenderContext(
            host: host,
            frameA: activeA,
            frameB: activeB,
            layerFrames: layerFrames,
            fxResults: fxResults,
            crossfade: crossfade,
            transitionDirection: transitionDirection,
            transitionOrigin: transitionOrigin,
            abBlendMode: abBlendMode,
            outSize: outSize,
            commandBuffer: commandBuffer
        )

        guard let result = compositeGroupNodes(stack.nodes, depth: 0, context: ctx) else {
            host.clearTextureLocked(composite, commandBuffer: commandBuffer)
            return pictures
        }
        finalizeComposite(result, masterOpacity: masterOpacity, to: composite, commandBuffer: commandBuffer)
        return pictures
    }

    // MARK: - Transparent Presentation Helper

    /// Renders a layer onto a transparent canvas so pillarboxes stay transparent and source alpha is preserved.
    func renderForLayer(
        _ layer: MasterMixerRenderer.Layer,
        over background: MasterMixerRenderer.Layer?,
        to target: MTLTexture,
        size: CGSize,
        host: MasterMixerRenderer,
        commandBuffer: MTLCommandBuffer
    ) {
        let rpd = MasterMixerRenderer.makeRenderPassDescriptor(
            for: target,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        )
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
            if let background {
                host.encodeLayerLocked(encoder, layer: background, size: size,
                                       pipeline: background.hasSourceAlpha ? bgraPipelineState : bgraOpaquePipelineState)
                host.encodeLayerLocked(encoder, layer: layer, size: size, pipeline: overPipelineState)
            } else {
                host.encodeLayerLocked(encoder, layer: layer, size: size,
                                       pipeline: layer.hasSourceAlpha ? bgraPipelineState : bgraOpaquePipelineState)
            }
            encoder.endEncoding()
        }
    }

    // MARK: - Recursive Tree Compositing

    private func compositeGroupNodes(_ nodes: [MasterLayerNode], depth: Int, context: RenderContext) -> MTLTexture? {
        var current: MTLTexture? = nil
        var usingSlotA = true
        compositeNodesIntoCurrent(nodes, depth: depth, current: &current, usingSlotA: &usingSlotA, context: context)
        return current
    }

    private func compositeNodesIntoCurrent(
        _ nodes: [MasterLayerNode],
        depth: Int,
        current: inout MTLTexture?,
        usingSlotA: inout Bool,
        context: RenderContext
    ) {
        let outW = Int(context.outSize.width)
        let outH = Int(context.outSize.height)

        // Painter's algorithm: list is Top (front) -> Bottom (back), so composite Bottom -> Top.
        for node in nodes.reversed() {
            guard node.enabled && node.opacity > 0 else { continue }
            switch node {
            case .abMixer(let ab):
                guard let src = renderABLayer(context: context) else { continue }
                applyLayerTexture(src, style: ab.style, depth: depth, outW: outW, outH: outH,
                                  current: &current, usingSlotA: &usingSlotA, commandBuffer: context.commandBuffer)

            case .regular(let regular):
                guard let deck = regular.source.deckNumber,
                      let src = renderRegularLayer(deckNumber: deck, context: context) else { continue }
                applyLayerTexture(src, style: regular.style, depth: depth, outW: outW, outH: outH,
                                  current: &current, usingSlotA: &usingSlotA, commandBuffer: context.commandBuffer)

            case .group(let group):
                if group.blendMode == .normal && group.opacity >= 1 && group.alphaMode == .transparent {
                    // Pass-through optimization: composite children directly onto the parent canvas.
                    compositeNodesIntoCurrent(group.children, depth: depth, current: &current,
                                              usingSlotA: &usingSlotA, context: context)
                } else if let groupTex = compositeGroupNodes(group.children, depth: depth + 1, context: context) {
                    applyLayerTexture(groupTex, style: group.style, depth: depth, outW: outW, outH: outH,
                                      current: &current, usingSlotA: &usingSlotA, commandBuffer: context.commandBuffer)
                }
            }
        }
    }

    private func applyLayerTexture(
        _ src: MTLTexture,
        style: MasterLayerStyle,
        depth: Int,
        outW: Int,
        outH: Int,
        current: inout MTLTexture?,
        usingSlotA: inout Bool,
        commandBuffer: MTLCommandBuffer
    ) {
        guard let (slotA, slotB) = ensureCanvasPair(depth: depth, width: outW, height: outH) else { return }
        let dstInput: MTLTexture
        let target: MTLTexture
        if let existing = current {
            dstInput = existing
            target = usingSlotA ? slotB : slotA
            usingSlotA.toggle()
        } else {
            dstInput = transparentTexture
            target = slotA
            usingSlotA = true
        }
        compositeLayer(
            dst: dstInput,
            src: src,
            to: target,
            opacity: style.opacity,
            blendMode: style.blendMode.rawValue,
            alphaMode: style.alphaMode.rawValue,
            commandBuffer: commandBuffer
        )
        current = target
    }

    private func ensureCanvasPair(depth: Int, width: Int, height: Int) -> (MTLTexture, MTLTexture)? {
        while layerCanvases.count <= depth {
            layerCanvases.append(PingPongCanvas())
        }
        guard let a = ensureTexture(&layerCanvases[depth].a, width: width, height: height),
              let b = ensureTexture(&layerCanvases[depth].b, width: width, height: height) else { return nil }
        return (a, b)
    }

    private func ensureTexture(_ texture: inout MTLTexture?, width: Int, height: Int) -> MTLTexture? {
        if texture == nil || texture!.width != width || texture!.height != height {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
            )
            desc.usage = [.renderTarget, .shaderRead]
            texture = device.makeTexture(descriptor: desc)
        }
        return texture
    }

    private func hasVisualContent(_ frame: PlayerViewModel.MediaFrameSnapshot?, fx: DeckFXOutput.Result?) -> Bool {
        fx != nil || frame?.syphonTexture != nil || frame?.pixelBuffer != nil
    }

    private func renderRegularLayer(deckNumber: Int, context: RenderContext) -> MTLTexture? {
        guard let frame = context.layerFrames[deckNumber] else { return nil }
        let fx = frame.fxOutput.flatMap { context.fxResults[ObjectIdentifier($0)] }
        guard hasVisualContent(frame, fx: fx) else { return nil }

        var cache = regularDeckCaches[deckNumber] ?? DeckSurfaceCache()
        defer { regularDeckCaches[deckNumber] = cache }

        guard let prepared = context.host.prepareLayerLocked(
            frame,
            fx: fx,
            offscreen: &cache.offscreen,
            target: &cache.transformed,
            cacheKey: &cache.transformedKey,
            commandBuffer: context.commandBuffer,
            preserveStillAlpha: true
        ) else { return nil }

        guard let target = ensureTexture(
            &layerScratchTexture,
            width: Int(context.outSize.width),
            height: Int(context.outSize.height)
        ) else { return nil }

        renderForLayer(prepared, over: nil, to: target, size: context.outSize,
                       host: context.host, commandBuffer: context.commandBuffer)
        return target
    }

    private func renderABLayer(context: RenderContext) -> MTLTexture? {
        let fxA = context.frameA?.fxOutput.flatMap { context.fxResults[ObjectIdentifier($0)] }
        let fxB = context.frameB?.fxOutput.flatMap { context.fxResults[ObjectIdentifier($0)] }
        let hasA = hasVisualContent(context.frameA, fx: fxA)
        let hasB = hasVisualContent(context.frameB, fx: fxB)
        guard hasA || hasB else { return nil }

        let a = hasA ? context.host.prepareABSideLocked(isA: true, frame: context.frameA, fx: fxA,
                                                        commandBuffer: context.commandBuffer, preserveStillAlpha: true) : nil
        let b = hasB ? context.host.prepareABSideLocked(isA: false, frame: context.frameB, fx: fxB,
                                                        commandBuffer: context.commandBuffer, preserveStillAlpha: true) : nil

        guard let target = ensureTexture(
            &abLayerTexture,
            width: Int(context.outSize.width),
            height: Int(context.outSize.height)
        ) else { return nil }

        if context.crossfade <= 0 {
            guard let a else { return nil }
            renderForLayer(a, over: a.keyed ? b : nil, to: target, size: context.outSize,
                           host: context.host, commandBuffer: context.commandBuffer)
            return target
        }

        if context.crossfade >= 1 {
            guard let b else { return nil }
            renderForLayer(b, over: b.keyed ? a : nil, to: target, size: context.outSize,
                           host: context.host, commandBuffer: context.commandBuffer)
            return target
        }

        let aKeyed = a?.keyed == true
        let bKeyed = b?.keyed == true
        let addition = context.abBlendMode == MasterBlendMode.addition.rawValue && (aKeyed || bKeyed)

        let presentedA: MTLTexture
        if let a {
            guard let outA = context.host.ensureABOutputLocked(isA: true, size: context.outSize) else { return nil }
            renderForLayer(a, over: aKeyed && !addition ? b : nil, to: outA, size: context.outSize,
                           host: context.host, commandBuffer: context.commandBuffer)
            presentedA = outA
        } else {
            presentedA = transparentTexture
        }

        let presentedB: MTLTexture
        if let b {
            guard let outB = context.host.ensureABOutputLocked(isA: false, size: context.outSize) else { return nil }
            renderForLayer(b, over: bKeyed && !addition ? a : nil, to: outB, size: context.outSize,
                           host: context.host, commandBuffer: context.commandBuffer)
            presentedB = outB
        } else {
            presentedB = transparentTexture
        }

        context.host.blendLocked(
            textureA: presentedA,
            textureB: presentedB,
            to: target,
            commandBuffer: context.commandBuffer,
            crossfade: context.crossfade,
            transitionDirection: context.transitionDirection,
            transitionOrigin: context.transitionOrigin,
            blendMode: context.abBlendMode,
            opacity: 1.0,
            additionKeys: addition ? (aKeyed ? 1 : 0) | (bKeyed ? 2 : 0) : 0
        )
        return target
    }

    // MARK: - GPU Passes

    private func compositeLayer(
        dst: MTLTexture,
        src: MTLTexture,
        to target: MTLTexture,
        opacity: Float,
        blendMode: Int32,
        alphaMode: Int32,
        commandBuffer: MTLCommandBuffer
    ) {
        let rpd = MasterMixerRenderer.makeRenderPassDescriptor(
            for: target,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        )
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
            var uniforms = VideoVertexUniforms.identity
            var op = opacity
            var mode = blendMode
            var alpha = alphaMode
            encoder.setRenderPipelineState(layerCompositePipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
            encoder.setFragmentTexture(dst, index: 0)
            encoder.setFragmentTexture(src, index: 1)
            encoder.setFragmentBytes(&op, length: MemoryLayout<Float>.size, index: 1)
            encoder.setFragmentBytes(&mode, length: MemoryLayout<Int32>.size, index: 2)
            encoder.setFragmentBytes(&alpha, length: MemoryLayout<Int32>.size, index: 3)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()
        }
    }

    private func finalizeComposite(
        _ texture: MTLTexture,
        masterOpacity: Float,
        to target: MTLTexture,
        commandBuffer: MTLCommandBuffer
    ) {
        let rpd = MasterMixerRenderer.makeRenderPassDescriptor(for: target)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
            var uniforms = VideoVertexUniforms.identity
            var op = masterOpacity
            encoder.setRenderPipelineState(layerFinalizePipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentBytes(&op, length: MemoryLayout<Float>.size, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()
        }
    }
}
