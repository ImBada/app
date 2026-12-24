import Foundation
import Metal
import os
import simd

/// Recursive Metal layer compositor for Master Output's Layers Mode.
/// Owns all layered compositing pipelines, per-deck caches, and per-depth ping-pong canvases
/// so `MasterMixerRenderer` stays focused on viewer sharing, A-B transitions, and Master FX.
/// With Layers off and a transparent background it draws the A-B mix alone, which keeps its gaps
/// as the A-B layer does.
/// All methods are called while the owning `MasterMixerRenderer` holds its `renderLock`.
final class MasterLayerCompositor {
    struct DeckSurfaceCache {
        var offscreen = ConvertedFrame()
        var transformed: MTLTexture?
        var transformedKey: MasterMixerRenderer.StillImageCacheKey?
    }

    private struct PingPongCanvas {
        var a: MTLTexture?
        var b: MTLTexture?
        /// The last `frameCounter` that composited at this depth.
        var lastUsedFrame: UInt64 = 0
    }

    /// A texture the frame needs could not be allocated, or a pass drawing
    /// into one could not be encoded. The frame is dropped as a whole, like
    /// Layers OFF does, instead of silently showing a stack with layers
    /// missing or left from an earlier frame.
    enum CompositeError: Error {
        case allocationFailed(String)
    }

    private struct RenderContext {
        let host: MasterMixerRenderer
        let frameA: MediaFrameSnapshot?
        let frameB: MediaFrameSnapshot?
        let layerFrames: [Int: MediaFrameSnapshot]
        let fxResults: [ObjectIdentifier: DeckFXOutput.Result]
        let crossfade: Float
        let transitionDirection: Float
        let transitionOrigin: Float
        let abBlendMode: Int32
        let background: OutputBackground
        /// Layers drop a frame with a deck that cannot be converted. The A-B mix alone goes on without it.
        let dropsUnconvertedInput: Bool
        let outSize: CGSize
        let commandBuffer: MTLCommandBuffer
    }

    private let device: MTLDevice
    private let bgraPipelineState: MTLRenderPipelineState
    private let bgraOpaquePipelineState: MTLRenderPipelineState
    private let overPipelineState: MTLRenderPipelineState
    private let layerCompositePipelineState: MTLRenderPipelineState
    private let layerFinalizePipelineState: MTLRenderPipelineState
    let transparentTexture: MTLTexture

    private var regularDeckCaches: [Int: DeckSurfaceCache] = [:]
    private var layerScratchTexture: MTLTexture?
    private var abLayerTexture: MTLTexture?
    private var layerCanvases: [PingPongCanvas] = []
    /// Frames rendered, for `lastUsedFrame`.
    private var frameCounter: UInt64 = 0
    /// Canvas depths unused for this many frames, deepest first, are freed,
    /// so a deep group's VRAM does not outlive the group.
    var canvasIdleFrameLimit: UInt64 = 120
    /// Logs an allocation failure once per run of failing frames.
    private var loggedAllocationFailure = false
    private static let logger = Logger(subsystem: "VJDeck", category: "MasterLayerCompositor")

    #if VJDECK_TESTING
    /// Makes every texture allocation fail, as on a GPU out of memory.
    var failsAllocationForTesting = false
    private(set) var allocationFailureCount = 0
    var canvasDepthCount: Int { layerCanvases.count }
    var allocatedCanvasDepthCount: Int { layerCanvases.filter { $0.a != nil || $0.b != nil }.count }
    /// The A-B layer as the last frame drew it, before its layer style.
    var abLayerTextureForTesting: MTLTexture? { abLayerTexture }
    #endif

    init?(
        device: MTLDevice,
        library: MTLLibrary,
        vertexFunction: MTLFunction,
        bgraPipelineState: MTLRenderPipelineState,
        bgraOpaquePipelineState: MTLRenderPipelineState,
        overPipelineState: MTLRenderPipelineState
    ) {
        guard let layerCompositeFn = library.makeFunction(name: "masterLayerCompositeFragment"),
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
        self.bgraOpaquePipelineState = bgraOpaquePipelineState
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

    /// Makes every still canvas and conversion draw again on its next frame, keeping the
    /// textures: a frame dropped before its buffer ran left them stale.
    func invalidateCacheKeys() {
        for key in regularDeckCaches.keys {
            regularDeckCaches[key]?.transformedKey = nil
            regularDeckCaches[key]?.offscreen.invalidate()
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

    /// Without a `stack`, the A-B mix alone, straight onto `composite`.
    func render(
        stack: MasterLayerStack?,
        host: MasterMixerRenderer,
        frameA: MediaFrameSnapshot?,
        frameB: MediaFrameSnapshot?,
        layerFrames: [Int: MediaFrameSnapshot],
        reading reads: UInt64,
        targetTimestamp: CFTimeInterval,
        crossfade: Float,
        transitionDirection: Float,
        transitionOrigin: Float,
        abBlendMode: Int32,
        masterOpacity: Float,
        background: OutputBackground,
        composite: MTLTexture,
        outSize: CGSize,
        commandBuffer: MTLCommandBuffer
    ) -> [Int: MTLTexture]? {
        frameCounter &+= 1
        defer { trimIdleCanvases() }
        if masterOpacity <= 0 {
            let (_, pictures) = DeckFXOutput.encode(frames: [], reading: reads, at: targetTimestamp, into: commandBuffer,
                                                    byMasterAt: CACurrentMediaTime())
            host.clearStillImageResourcesLocked()
            return host.clearTextureLocked(composite, background: background, commandBuffer: commandBuffer) ? pictures : nil
        }

        let abVisible = stack?.isABMixerEffectivelyVisible ?? true
        let showA = abVisible && (crossfade < 1 || frameB?.mayShowWhatIsBehind == true)
        let showB = abVisible && (crossfade > 0 || frameA?.mayShowWhatIsBehind == true)
        let activeA = showA ? frameA : nil
        let activeB = showB ? frameB : nil

        let activeDecks = stack?.activeRegularDeckNumbers() ?? []
        var framesToEncode: [MediaFrameSnapshot] = []
        if let activeA { framesToEncode.append(activeA) }
        if let activeB { framesToEncode.append(activeB) }
        for deck in activeDecks.sorted() {
            if let frame = layerFrames[deck] {
                framesToEncode.append(frame)
            }
        }

        regularDeckCaches = regularDeckCaches.filter { activeDecks.contains($0.key) }

        // A picture's own alpha is composited, so its chain runs on it.
        let (fxResults, pictures) = DeckFXOutput.encode(
            frames: framesToEncode,
            reading: reads,
            at: targetTimestamp,
            into: commandBuffer,
            preservingAlpha: true,
            byMasterAt: CACurrentMediaTime()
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
            background: background,
            dropsUnconvertedInput: stack != nil,
            outSize: outSize,
            commandBuffer: commandBuffer
        )

        do {
            let result: MTLTexture?
            if let stack {
                result = try compositeGroupNodes(stack.nodes, depth: 0, context: ctx)
                if let result { try finalizeComposite(result, masterOpacity: masterOpacity, to: composite, context: ctx) }
            } else {
                result = try renderABMix(onto: composite, opacity: masterOpacity, context: ctx)
            }
            if result == nil,
               !host.clearTextureLocked(composite, background: background, commandBuffer: commandBuffer) {
                throw CompositeError.allocationFailed("composite clear pass")
            }
        } catch CompositeError.allocationFailed(let what) {
            #if VJDECK_TESTING
            allocationFailureCount += 1
            #endif
            if !loggedAllocationFailure {
                loggedAllocationFailure = true
                Self.logger.error("Could not allocate or encode \(what, privacy: .public) at \(Int(outSize.width)) × \(Int(outSize.height)); dropping Master frames until it succeeds")
            }
            return nil
        } catch {
            return nil
        }
        loggedAllocationFailure = false
        return pictures
    }

    /// Frees the deepest canvas depths once no frame used them for
    /// `canvasIdleFrameLimit` frames. Depths in use are never freed, and a
    /// used depth keeps every shallower one, which its parents need.
    private func trimIdleCanvases() {
        while let last = layerCanvases.last, frameCounter &- last.lastUsedFrame >= canvasIdleFrameLimit {
            layerCanvases.removeLast()
        }
    }

    // MARK: - Transparent Presentation Helper

    /// Renders a layer onto a transparent canvas so pillarboxes stay transparent and source alpha is preserved.
    /// False when the pass could not be encoded, leaving `target` as it was.
    func renderForLayer(
        _ layer: MasterMixerRenderer.Layer,
        over background: MasterMixerRenderer.Layer?,
        to target: MTLTexture,
        size: CGSize,
        host: MasterMixerRenderer,
        commandBuffer: MTLCommandBuffer,
        pass: MasterMixerRenderer.EncoderPass = .composite
    ) -> Bool {
        let rpd = MasterMixerRenderer.makeRenderPassDescriptor(
            for: target,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        )
        guard let encoder = host.makeRenderEncoderLocked(pass, commandBuffer: commandBuffer, descriptor: rpd) else {
            return false
        }
        if let background {
            host.encodeLayerLocked(encoder, layer: background, size: size,
                                   pipeline: background.hasSourceAlpha ? bgraPipelineState : bgraOpaquePipelineState)
            host.encodeLayerLocked(encoder, layer: layer, size: size, pipeline: overPipelineState)
        } else {
            host.encodeLayerLocked(encoder, layer: layer, size: size,
                                   pipeline: layer.hasSourceAlpha ? bgraPipelineState : bgraOpaquePipelineState)
        }
        encoder.endEncoding()
        return true
    }

    /// `renderForLayer` for a pass the frame cannot do without.
    private func drawLayer(
        _ layer: MasterMixerRenderer.Layer,
        over background: MasterMixerRenderer.Layer?,
        to target: MTLTexture,
        context: RenderContext,
        what: String
    ) throws {
        guard renderForLayer(layer, over: background, to: target, size: context.outSize,
                             host: context.host, commandBuffer: context.commandBuffer) else {
            throw CompositeError.allocationFailed("\(what) pass")
        }
    }

    // MARK: - Recursive Tree Compositing

    private func compositeGroupNodes(_ nodes: [MasterLayerNode], depth: Int, context: RenderContext) throws -> MTLTexture? {
        var current: MTLTexture? = nil
        var usingSlotA = true
        try compositeNodesIntoCurrent(nodes, depth: depth, current: &current, usingSlotA: &usingSlotA, context: context)
        return current
    }

    /// A group composites its children on its own canvas, then that canvas
    /// onto its parent's with the group's style: an isolated group, at every
    /// opacity, so its look never jumps between 99 % and 100 %. Drawing the
    /// children straight onto the parent's canvas gives the same picture
    /// only when the group itself is Normal, opaque and Transparent, and
    /// every child it shows is Normal: source-over is associative, and a
    /// child's opacity or Black alpha mode changes only that child. Any
    /// other mode would see the parent's layers instead of the group's, so
    /// such a child keeps the group isolated.
    static func passesThrough(_ group: MasterGroupLayer) -> Bool {
        guard group.blendMode == .normal, group.opacity >= 1, group.alphaMode == .transparent else { return false }
        return group.children.allSatisfy { child in
            !(child.enabled && child.opacity > 0) || child.blendMode == .normal
        }
    }

    private func compositeNodesIntoCurrent(
        _ nodes: [MasterLayerNode],
        depth: Int,
        current: inout MTLTexture?,
        usingSlotA: inout Bool,
        context: RenderContext
    ) throws {
        let outW = Int(context.outSize.width)
        let outH = Int(context.outSize.height)

        // Painter's algorithm: list is Top (front) -> Bottom (back), so composite Bottom -> Top.
        for node in nodes.reversed() {
            guard node.enabled && node.opacity > 0 else { continue }
            switch node {
            case .abMixer(let ab):
                guard let src = try renderABMix(context: context) else { continue }
                try applyLayerTexture(src, style: ab.style, depth: depth, outW: outW, outH: outH,
                                      current: &current, usingSlotA: &usingSlotA, context: context)

            case .regular(let regular):
                guard let deck = regular.source.deckNumber,
                      let src = try renderRegularLayer(deckNumber: deck, context: context) else { continue }
                try applyLayerTexture(src, style: regular.style, depth: depth, outW: outW, outH: outH,
                                      current: &current, usingSlotA: &usingSlotA, context: context)

            case .group(let group):
                if Self.passesThrough(group) {
                    try compositeNodesIntoCurrent(group.children, depth: depth, current: &current,
                                                  usingSlotA: &usingSlotA, context: context)
                } else if let groupTex = try compositeGroupNodes(group.children, depth: depth + 1, context: context) {
                    try applyLayerTexture(groupTex, style: group.style, depth: depth, outW: outW, outH: outH,
                                          current: &current, usingSlotA: &usingSlotA, context: context)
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
        context: RenderContext
    ) throws {
        let (slotA, slotB) = try ensureCanvasPair(depth: depth, width: outW, height: outH)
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
        try compositeLayer(
            dst: dstInput,
            src: src,
            to: target,
            opacity: style.opacity,
            blendMode: style.blendMode.rawValue,
            alphaMode: style.alphaMode.rawValue,
            host: context.host,
            commandBuffer: context.commandBuffer
        )
        current = target
    }

    private func ensureCanvasPair(depth: Int, width: Int, height: Int) throws -> (MTLTexture, MTLTexture) {
        while layerCanvases.count <= depth {
            layerCanvases.append(PingPongCanvas())
        }
        // Mark every depth up to this one: a parent's canvas is in use too.
        for used in 0...depth { layerCanvases[used].lastUsedFrame = frameCounter }
        let a = try ensureTexture(&layerCanvases[depth].a, width: width, height: height, what: "layer canvas")
        let b = try ensureTexture(&layerCanvases[depth].b, width: width, height: height, what: "layer canvas")
        return (a, b)
    }

    private func ensureTexture(_ texture: inout MTLTexture?, width: Int, height: Int, what: String) throws -> MTLTexture {
        #if VJDECK_TESTING
        if failsAllocationForTesting {
            texture = nil
            throw CompositeError.allocationFailed(what)
        }
        #endif
        if texture == nil || texture!.width != width || texture!.height != height {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
            )
            desc.usage = [.renderTarget, .shaderRead]
            texture = device.makeTexture(descriptor: desc)
        }
        guard let texture else { throw CompositeError.allocationFailed(what) }
        return texture
    }

    private func hasVisualContent(_ frame: MediaFrameSnapshot?, fx: DeckFXOutput.Result?) -> Bool {
        fx != nil || frame?.syphonTexture != nil || frame?.pixelBuffer != nil
    }

    private func renderRegularLayer(deckNumber: Int, context: RenderContext) throws -> MTLTexture? {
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
        ) else { throw CompositeError.allocationFailed("deck picture or still canvas") }

        let target = try ensureTexture(
            &layerScratchTexture,
            width: Int(context.outSize.width),
            height: Int(context.outSize.height),
            what: "layer scratch"
        )

        try drawLayer(prepared, over: nil, to: target, context: context, what: "layer")
        return target
    }

    /// The A-B mix, transparent where neither deck shows anything, on `composite` or else on the A-B
    /// layer's own texture. Nil when nothing at all shows: `composite` is then as it was.
    private func renderABMix(onto composite: MTLTexture? = nil, opacity: Float = 1,
                             context: RenderContext) throws -> MTLTexture? {
        let fxA = context.frameA?.fxOutput.flatMap { context.fxResults[ObjectIdentifier($0)] }
        let fxB = context.frameB?.fxOutput.flatMap { context.fxResults[ObjectIdentifier($0)] }
        let hasA = hasVisualContent(context.frameA, fx: fxA)
        let hasB = hasVisualContent(context.frameB, fx: fxB)
        // A large still's canvas takes up to 95 MB: a side that shows nothing keeps none.
        if !hasA { context.host.releaseABStillCanvasLocked(isA: true) }
        if !hasB { context.host.releaseABStillCanvasLocked(isA: false) }
        // A deck past a fader end only shows through the other one.
        let (atA, atB) = (context.crossfade <= 0, context.crossfade >= 1)
        guard atA ? hasA : atB ? hasB : hasA || hasB else { return nil }

        // `prepareABSideLocked` fails to convert a deck's frame, or to
        // allocate a still's canvas.
        var a: MasterMixerRenderer.Layer?
        if hasA {
            guard let prepared = context.host.prepareABSideLocked(
                isA: true, frame: context.frameA, fx: fxA,
                commandBuffer: context.commandBuffer, dropsUnconvertedInput: context.dropsUnconvertedInput
            ) else { throw CompositeError.allocationFailed("A-B picture or still canvas") }
            a = prepared
        }
        var b: MasterMixerRenderer.Layer?
        if hasB {
            guard let prepared = context.host.prepareABSideLocked(
                isA: false, frame: context.frameB, fx: fxB,
                commandBuffer: context.commandBuffer, dropsUnconvertedInput: context.dropsUnconvertedInput
            ) else { throw CompositeError.allocationFailed("A-B picture or still canvas") }
            b = prepared
        }

        let target = try composite ?? ensureTexture(
            &abLayerTexture,
            width: Int(context.outSize.width),
            height: Int(context.outSize.height),
            what: "A-B layer"
        )

        let aKeyed = a?.keyed == true
        let bKeyed = b?.keyed == true

        if opacity >= 1, let shown = atA ? a : atB ? b : nil {
            try drawLayer(shown, over: shown.keyed ? (atA ? b : a) : nil, to: target, context: context,
                          what: "A-B layer")
            return target
        }

        // At a fader end, some transitions still draw part of the other deck or a highlight. Show
        // what opacity 1 shows, dimmed.
        let mode = atA || atB ? MasterBlendMode.cut.rawValue : context.abBlendMode
        let addition = mode == MasterBlendMode.addition.rawValue && (aKeyed || bKeyed)

        let presentedA: MTLTexture
        if let a, !atB {
            guard let outA = context.host.ensureABOutputLocked(isA: true, size: context.outSize) else {
                throw CompositeError.allocationFailed("A-B output")
            }
            try drawLayer(a, over: aKeyed && !addition ? b : nil, to: outA, context: context, what: "A-B output")
            presentedA = outA
        } else {
            presentedA = transparentTexture
        }

        let presentedB: MTLTexture
        if let b, !atA {
            guard let outB = context.host.ensureABOutputLocked(isA: false, size: context.outSize) else {
                throw CompositeError.allocationFailed("A-B output")
            }
            try drawLayer(b, over: bKeyed && !addition ? a : nil, to: outB, context: context, what: "A-B output")
            presentedB = outB
        } else {
            presentedB = transparentTexture
        }

        // Whether a side is keyed decides which side goes over which.
        // Whether its alpha holds is another question: every presented input
        // here is already normalized (video opaque inside its frame, margins
        // and an empty side transparent, stills, Syphon and keyers with their
        // own alpha), so keyed Addition reads both sides' alpha
        // (`blendLayerLocked`). Forcing an unkeyed side opaque, as a black
        // background with Layers OFF does, would turn an empty side or a
        // margin black.
        guard context.host.blendLayerLocked(
            textureA: presentedA,
            textureB: presentedB,
            to: target,
            commandBuffer: context.commandBuffer,
            crossfade: context.crossfade,
            transitionDirection: context.transitionDirection,
            transitionOrigin: context.transitionOrigin,
            blendMode: mode,
            opacity: opacity,
            additionKeys: addition ? (aKeyed ? 1 : 0) | (bKeyed ? 2 : 0) : 0
        ) else { throw CompositeError.allocationFailed("A-B transition pass") }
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
        host: MasterMixerRenderer,
        commandBuffer: MTLCommandBuffer
    ) throws {
        let rpd = MasterMixerRenderer.makeRenderPassDescriptor(
            for: target,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        )
        guard let encoder = host.makeRenderEncoderLocked(.composite, commandBuffer: commandBuffer,
                                                         descriptor: rpd) else {
            throw CompositeError.allocationFailed("layer composite pass")
        }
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

    private func finalizeComposite(
        _ texture: MTLTexture,
        masterOpacity: Float,
        to target: MTLTexture,
        context: RenderContext
    ) throws {
        let rpd = MasterMixerRenderer.makeRenderPassDescriptor(for: target)
        guard let encoder = context.host.makeRenderEncoderLocked(.composite, commandBuffer: context.commandBuffer,
                                                                 descriptor: rpd) else {
            throw CompositeError.allocationFailed("finalize pass")
        }
        var uniforms = VideoVertexUniforms.identity
        var op = masterOpacity
        var onBlack: Int32 = context.background == .black ? 1 : 0
        encoder.setRenderPipelineState(layerFinalizePipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&op, length: MemoryLayout<Float>.size, index: 1)
        encoder.setFragmentBytes(&onBlack, length: MemoryLayout<Int32>.size, index: 2)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()
    }
}
