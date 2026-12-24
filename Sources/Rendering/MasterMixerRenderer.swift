import Foundation
import Metal
import MetalKit
import CoreVideo
import simd

/// Metal renderer for the Master Output mixer — blends two deck textures via crossfade shader.
/// Uses the deck queue for ordered FX reads and its own cache for unprocessed inputs.
///
/// The Master preview and the fullscreen output share one renderer. Each
/// display tick asks `role(for:...)`: one view renders the mix and runs the
/// Master chain, and the others draw its newest result, so Master is rendered
/// once per refresh however many views show it. A fullscreen output slower
/// than that view renders its own frames too, for its own vsync.
final class MasterMixerRenderer {
    /// What a view does on a display tick.
    enum Role: Equatable {
        /// Render the mix. `sharing` copies the result for the other views,
        /// and `publishing` sends it to Syphon.
        case render(sharing: Bool, publishing: Bool)
        /// Draw the newest frame another view rendered.
        case show
    }

    /// A view showing this renderer, as of its last tick.
    private struct Viewer {
        var period: CFTimeInterval
        var isOutput: Bool
        var lastTick: CFTimeInterval
    }

    /// A rendered frame the other views can draw.
    struct SharedFrame {
        let texture: MTLTexture
        let serial: UInt64
        /// The time it was rendered for: when the rendering view shows it.
        let target: CFTimeInterval
    }

    /// Ticks this close in period count as the same rate.
    static let periodTolerance: CFTimeInterval = 0.0005
    /// How many checkerboard squares Master's height has in the preview.
    private static let checkerboardRows: Float = 30
    /// Slots that hold shared frames. The renderer writes the next slot while
    /// views may still be drawing the previous ones.
    static let sharedSlotCount = 3

    struct Layer {
        let texture: MTLTexture
        let keyed: Bool
        let contentMode: MediaContentMode
        var flipped = false
        var transform = MediaRenderTransform.identity
        /// True when the source carries meaningful premultiplied alpha: a keyer's, or the picture's own.
        var hasSourceAlpha = false
    }

    /// The kinds of render pass a frame encodes, which tests make fail.
    enum EncoderPass: Hashable {
        /// A deck's YUV frame drawn into BGRA.
        case conversion
        /// A still drawn onto its canvas.
        case stillCanvas
        /// Layers, the A-B transition, and the composite.
        case composite
        /// The final presentation into the view's drawable.
        case drawable
    }

    struct StillImageCacheKey: Equatable {
        let sourceID: MediaRenderSourceID
        let transform: MediaRenderTransform
        let textureWidth: Int
        let textureHeight: Int
        let flipped: Bool
        let contentMode: MediaContentMode
        /// Layers and a transparent background keep the margins transparent,
        /// Layers OFF on black fills them, so a canvas drawn for one never
        /// serves the other.
        let preserveStillAlpha: Bool
    }

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let fxProcessor: FXProcessor
    /// The web pages that Master's effects show. Tests set their own.
    var pageStore = FXPageStore.shared
    #if VJDECK_TESTING
    var fxEncoderCount: Int { fxProcessor.encoderCount }
    private(set) var conversionCount = 0
    /// Chain edits that took the render lock.
    private(set) var fxPrepareCount = 0
    var fxCopyCount: Int { fxProcessor.copyCount }
    var fxMipmapCount: Int { fxProcessor.mipmapCount }
    var fxHeldBytes: Int {
        renderLock.lock()
        defer { renderLock.unlock() }
        return fxProcessor.heldBytes
    }
    var isFXReleaseScheduled: Bool {
        renderLock.lock()
        defer { renderLock.unlock() }
        return fxReleaseScheduled
    }
    /// The still canvases of the A and B sides.
    var heldStillCanvasCount: Int {
        renderLock.lock()
        defer { renderLock.unlock() }
        return (transformedA == nil ? 0 : 1) + (transformedB == nil ? 0 : 1)
    }
    func waitForPreparedFX() { fxProcessor.waitForPreparedTextures() }
    var isFXAwaitingText: Bool { fxProcessor.isAwaitingText }
    func waitForFXTexts() { fxProcessor.waitForTexts() }
    var compositeForTesting: MTLTexture? { compositeTexture }
    var layerCompositorForTesting: MasterLayerCompositor { layerCompositor }
    /// Makes every deck picture conversion fail, as when Core Video or the
    /// GPU cannot make its texture.
    var failsInputConversionForTesting = false
    /// Makes Metal give no render encoder for these passes, as when a
    /// command buffer cannot take more work.
    var failingEncoderPassesForTesting: Set<EncoderPass> = []
    #endif
    private let bgraPipelineState: MTLRenderPipelineState
    private let yuvPipelineState: MTLRenderPipelineState
    private let blendPipelineState: MTLRenderPipelineState
    private let overPipelineState: MTLRenderPipelineState
    private let opaquePipelineState: MTLRenderPipelineState
    private let overCheckerboardPipelineState: MTLRenderPipelineState
    private let keyedAdditionPipelineState: MTLRenderPipelineState
    private let layerCompositor: MasterLayerCompositor
    private var textureCache: CVMetalTextureCache?

    /// Offscreen BGRA textures for YUV→BGRA conversion (one per deck, resized as needed)
    private var offscreenA = ConvertedFrame()
    private var offscreenB = ConvertedFrame()

    /// 1x1 black texture — fallback when a deck has no video in direct A-B mode
    private let blackTexture: MTLTexture

    /// Intermediate presentation textures before blend (at master output resolution)
    private var outputA: MTLTexture?
    private var outputB: MTLTexture?

    /// Stable source-resolution canvases for transformed still images
    private var transformedA: MTLTexture?
    private var transformedB: MTLTexture?
    private var transformedKeyA: StillImageCacheKey?
    private var transformedKeyB: StillImageCacheKey?
    private let renderLock = NSLock()
    /// The last signature `prepareFX` handled. Main thread only.
    private var preparedSignature: FXChain.HistorySignature?
    private var nextRenderSessionID: UInt64 = 0
    private var activeRenderSessionIDs: Set<UInt64> = []
    /// A timer will call `releaseIdleFX`. Render lock.
    private var fxReleaseScheduled = false

    /// Guards the sessions below, the shared slots and `sharedFrame`, apart
    /// from the render lock so a view that only draws never waits for a mix
    /// being encoded.
    private let shareLock = NSLock()
    /// Active sessions, so a tick that races `deactivate` cannot register again.
    private var liveSessionIDs: Set<UInt64> = []
    private var viewers: [UInt64: Viewer] = [:]
    private var sharedSlots: [MTLTexture] = []
    private var nextSharedSerial: UInt64 = 0
    /// Published once its command buffer holds its place in the queue, so a
    /// view drawing it, on the same queue, always runs after it was written.
    private var sharedFrame: SharedFrame?
    /// The latest vsync a frame was rendered for. Render lock.
    private var renderedTarget = -CFTimeInterval.infinity

    /// Composite output texture for Syphon publishing
    private var compositeTexture: MTLTexture?

    /// `audio` is the sound Master's effects react to (#131).
    init?(audio: FXAudioListener? = nil) {
        guard let commandQueue = MetalRenderer.deckCommandQueue else { return nil }
        let device = commandQueue.device
        self.device = device
        self.commandQueue = commandQueue

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        self.textureCache = cache

        let library = device.makeDefaultLibrary()
            ?? (try? device.makeDefaultLibrary(bundle: Bundle(for: MasterMixerRenderer.self)))
        guard let library,
              let vertexFn = library.makeFunction(name: "videoQuadVertex"),
              let bgraFn = library.makeFunction(name: "videoQuadFragment"),
              let opaqueFn = library.makeFunction(name: "videoQuadOpaqueFragment"),
              let overCheckerboardFn = library.makeFunction(name: "videoOverCheckerboardFragment"),
              let yuvFn = library.makeFunction(name: "yuvToRGBFragment"),
              let blendFn = library.makeFunction(name: "masterBlendFragment"),
              let keyedAdditionFn = library.makeFunction(name: "masterKeyedAddition") else { return nil }

        let bgraDesc = MTLRenderPipelineDescriptor()
        bgraDesc.vertexFunction = vertexFn
        bgraDesc.fragmentFunction = bgraFn
        bgraDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let yuvDesc = MTLRenderPipelineDescriptor()
        yuvDesc.vertexFunction = vertexFn
        yuvDesc.fragmentFunction = yuvFn
        yuvDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let blendDesc = MTLRenderPipelineDescriptor()
        blendDesc.vertexFunction = vertexFn
        blendDesc.fragmentFunction = blendFn
        blendDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        do {
            self.fxProcessor = FXProcessor(device: device, audio: audio)
            self.bgraPipelineState = try device.makeRenderPipelineState(descriptor: bgraDesc)
            self.yuvPipelineState = try device.makeRenderPipelineState(descriptor: yuvDesc)
            self.blendPipelineState = try device.makeRenderPipelineState(descriptor: blendDesc)

            bgraDesc.fragmentFunction = opaqueFn
            self.opaquePipelineState = try device.makeRenderPipelineState(descriptor: bgraDesc)
            bgraDesc.fragmentFunction = overCheckerboardFn
            self.overCheckerboardPipelineState = try device.makeRenderPipelineState(descriptor: bgraDesc)
            bgraDesc.fragmentFunction = bgraFn
            bgraDesc.colorAttachments[0].blendsPremultipliedOver()
            self.overPipelineState = try device.makeRenderPipelineState(descriptor: bgraDesc)
            blendDesc.fragmentFunction = keyedAdditionFn
            self.keyedAdditionPipelineState = try device.makeRenderPipelineState(descriptor: blendDesc)
        } catch {
            print("[MasterMixer] Failed to create pipeline: \(error)")
            return nil
        }

        guard let compositor = MasterLayerCompositor(
            device: device,
            library: library,
            vertexFunction: vertexFn,
            bgraPipelineState: bgraPipelineState,
            bgraOpaquePipelineState: opaquePipelineState,
            overPipelineState: overPipelineState
        ) else { return nil }
        self.layerCompositor = compositor

        // Create 1x1 black texture
        let blackDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false
        )
        blackDesc.usage = [.shaderRead]
        guard let black = device.makeTexture(descriptor: blackDesc) else { return nil }
        let zero: [UInt8] = [0, 0, 0, 255]
        black.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: zero, bytesPerRow: 4)
        self.blackTexture = black
    }

    /// Display and Syphon consume the same final texture. The caller must
    /// commit the returned buffer, which already has a queue reservation.
    /// `targetTimestamp`: when the view shows the frame, its vsync plus its
    /// lead (`PresentationLatency`); decks' frames and effects are drawn for it.
    /// A chain that keeps history renders in that order: nil when another
    /// view already rendered a later time, whose frame `latestSharedFrame()`
    /// then holds if that view shares. `nextFXChain` waits to take over from
    /// `fxChain` at a beat. Without a drawable the frame is only
    /// for Syphon and the views it is shared with.
    /// `background`: what the frame has where nothing shows. The drawable,
    /// which cannot be transparent, shows black there, or with
    /// `showsCheckerboard` a checkerboard. With a black one, only a keyer in
    /// Master's chain leaves transparent parts in the texture returned.
    func renderBlended(
        renderSessionID: UInt64,
        frameA: MediaFrameSnapshot?,
        frameB: MediaFrameSnapshot?,
        targetTimestamp: CFTimeInterval,
        crossfade: Float,
        transitionDirection: Float = 1.0,
        transitionOrigin: Float = 0.5,
        blendMode: Int32 = 0,
        opacity: Float = 1.0,
        fxChain: FXChain? = nil,
        nextFXChain: FXChain? = nil,
        toDrawable drawable: CAMetalDrawable?,
        viewSize: CGSize,
        background: OutputBackground = .black,
        showsCheckerboard: Bool = false,
        sharing: Bool = false,
        layerStack: MasterLayerStack? = nil,
        layerFrames: [Int: MediaFrameSnapshot] = [:]
    ) -> (MTLCommandBuffer, MTLTexture)? {
        renderLock.lock()
        defer { renderLock.unlock() }

        guard activeRenderSessionIDs.contains(renderSessionID) else { return nil }
        // A slower output renders a vsync further ahead than a faster view,
        // which can draw an earlier one after it. Effects that keep earlier
        // frames must get them in order, so that view shows the later frame,
        // early by less than its period, like `DeckFXOutput` does for decks.
        // Other chains draw each view its own frame.
        if fxChain?.keepsHistory == true && targetTimestamp < renderedTarget { return nil }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }

        let outW = Int(viewSize.width)
        let outH = Int(viewSize.height)
        guard outW > 0, outH > 0 else { return nil }
        let outSize = CGSize(width: outW, height: outH)

        // Give the composite mip levels whenever the chain may need them, so a
        // first Tile or shrinking Transform builds them in place instead of
        // drawing a copy. It is reallocated only when that need changes.
        guard let composite = ensureTexture(&compositeTexture, width: outW, height: outH,
                                            mipmapped: fxChain?.mipmappedTextures == true) else { return nil }

        // A queue reservation cannot be abandoned on a later allocation failure.
        // A dropped frame may have encoded a still's canvas or a conversion
        // and moved its cache key on, in a buffer that never runs when nothing
        // reserved it, so the next frame draws them again.
        var handedOff = false
        var mustCommitBuffer = false
        defer {
            if !handedOff {
                invalidateCacheKeysLocked()
                if mustCommitBuffer || commandBuffer.status == .enqueued { commandBuffer.commit() }
            }
        }

        // Black at opacity 0 shows no deck that Master's chain reads.
        let reads = opacity > 0 ? fxChain?.sourceDecks ?? 0 : 0
        let pictures: [Int: MTLTexture]

        let stack = layerStack?.isEnabled == true ? layerStack : nil
        if stack == nil { layerCompositor.clearAllResources() }
        if stack != nil || background == .transparent {
            guard let encodedPictures = layerCompositor.render(
                stack: stack,
                host: self,
                frameA: frameA,
                frameB: frameB,
                layerFrames: layerFrames,
                reading: reads,
                targetTimestamp: targetTimestamp,
                crossfade: crossfade,
                transitionDirection: transitionDirection,
                transitionOrigin: transitionOrigin,
                abBlendMode: blendMode,
                masterOpacity: opacity,
                background: background,
                composite: composite,
                outSize: outSize,
                commandBuffer: commandBuffer
            ) else { return nil }
            pictures = encodedPictures
        } else {
            // On black, every pass draws an opaque picture.
            // Only a deck with gaps can reveal the one past a fader endpoint.
            let showA = opacity > 0 && (crossfade < 1 || frameB?.mayShowWhatIsBehind == true)
            let showB = opacity > 0 && (crossfade > 0 || frameA?.mayShowWhatIsBehind == true)
            let frameA = showA ? frameA : nil
            let frameB = showB ? frameB : nil
            let (fxA, fxB, abPictures) = DeckFXOutput.encode(frameA, frameB, reading: reads, at: targetTimestamp,
                                                             into: commandBuffer, byMasterAt: CACurrentMediaTime())
            pictures = abPictures

            if opacity <= 0 {
                clearStillImageResourcesLocked()
                guard clearTexture(composite, background: background, commandBuffer: commandBuffer) else { return nil }
            } else {
                guard let a = prepareLayer(frameA, fx: fxA, offscreen: &offscreenA, target: &transformedA,
                                           cacheKey: &transformedKeyA, commandBuffer: commandBuffer),
                      let b = prepareLayer(frameB, fx: fxB, offscreen: &offscreenB, target: &transformedB,
                                           cacheKey: &transformedKeyB, commandBuffer: commandBuffer) else { return nil }

                // A pass that cannot be encoded leaves the composite as an
                // earlier frame drew it: drop this one.
                if opacity >= 1 && crossfade <= 0 {
                    guard render(a, over: a.keyed ? b : nil, to: composite, size: outSize,
                                 commandBuffer: commandBuffer) else { return nil }
                } else if opacity >= 1 && crossfade >= 1 {
                    guard render(b, over: b.keyed ? a : nil, to: composite, size: outSize,
                                 commandBuffer: commandBuffer) else { return nil }
                } else {
                    // At a fader endpoint, some transitions still draw part of the
                    // other layer or a highlight. Show what opacity 1 shows, dimmed.
                    let mode = crossfade <= 0 || crossfade >= 1 ? MasterBlendMode.cut.rawValue : blendMode
                    // The transition shaders see A over B and/or B over A. Addition
                    // needs the raw layers instead, including their transparent bars.
                    let addition = mode == MasterBlendMode.addition.rawValue && (a.keyed || b.keyed)
                    guard let presentedA = renderForOutput(
                        a, over: a.keyed && !addition ? b : nil, target: &outputA,
                        size: outSize, commandBuffer: commandBuffer
                    ), let presentedB = renderForOutput(
                        b, over: b.keyed && !addition ? a : nil, target: &outputB,
                        size: outSize, commandBuffer: commandBuffer
                    ) else { return nil }
                    guard blend(textureA: presentedA, textureB: presentedB, to: composite,
                                commandBuffer: commandBuffer, crossfade: crossfade,
                                transitionDirection: transitionDirection, transitionOrigin: transitionOrigin,
                                blendMode: mode, opacity: opacity,
                                additionKeys: addition ? (a.keyed ? 1 : 0) | (b.keyed ? 2 : 0) : 0)
                    else { return nil }
                }
            }
        }

        // Run after opacity. The chain's history advances once per rendered
        // frame, at the rendering view's timestamp. Opacity 0 shows the background:
        // Invert or Strobe must not light a blacked-out screen. The chain still runs
        // on it, so trails fade out meanwhile instead of returning with
        // the picture, and clocks keep their phase.
        let processed: MTLTexture
        if let fxChain {
            // First, as this may be the chain that waited until now.
            fxProcessor.prepareHistory(for: fxChain)
            fxProcessor.prepareTexts(forNext: nextFXChain)
            if fxChain.steps.isEmpty, let nextFXChain {
                fxProcessor.prepareTextures(forNext: nextFXChain, width: composite.width, height: composite.height,
                                            at: targetTimestamp)
            }
            processed = fxProcessor.process(input: composite, chain: fxChain, targetTimestamp: targetTimestamp,
                                            commandBuffer: commandBuffer, sources: pictures,
                                            pages: pageStore.pictures(for: fxChain, width: composite.width, height: composite.height,
                                                                      device: device))
            // `fxProcessor.process` rotated Feedback / frame-history textures on the CPU side;
            // the GPU pass writing them must still commit even if the final drawable pass fails.
            if fxChain.keepsHistory {
                mustCommitBuffer = true
                renderedTarget = max(renderedTarget, targetTimestamp)
            }
        } else {
            processed = composite
        }
        let output = opacity > 0 ? processed : composite
        if let drawable {
            guard render(texture: output, toDrawable: drawable, showsCheckerboard: showsCheckerboard,
                         commandBuffer: commandBuffer) else { return nil }
        }
        let shared = sharing ? share(output, commandBuffer: commandBuffer) : nil
        if let drawable { commandBuffer.present(drawable) }
        // Reserve the queue position under the lock: both views render with
        // this renderer's history and caches, so their buffers must run in
        // the order they were encoded even if the later one commits first.
        if commandBuffer.status == .notEnqueued { commandBuffer.enqueue() }
        renderedTarget = max(renderedTarget, targetTimestamp)
        if let shared { publish(shared, target: targetTimestamp) }
        handedOff = true
        return (commandBuffer, output)
    }

    // MARK: - Sharing frames between views

    /// Called on each display tick that passed the view's frame-rate limit.
    /// Among the views that ticked recently, the one with the shortest period
    /// leads: it renders and publishes to Syphon, and the fullscreen output
    /// wins a tie, so no view shows fewer frames than it did when each
    /// rendered its own. Between two views of the same kind, the newer
    /// session wins. The other views draw the leader's frames, except a
    /// fullscreen output with a longer period: the leader picks frames for
    /// its own vsyncs, which come before the output's, so the output renders
    /// for its own. A view whose display link stops is passed over after
    /// three of its periods (at least 0.1 s); a leader whose `nextDrawable`
    /// blocks that long is passed over the same way, and both then render
    /// until it ticks again.
    func role(for renderSessionID: UInt64, period: CFTimeInterval, isOutput: Bool,
              now: CFTimeInterval = CACurrentMediaTime()) -> Role {
        shareLock.lock()
        defer { shareLock.unlock() }
        // An ended session renders, and `renderBlended` turns it away.
        guard liveSessionIDs.contains(renderSessionID) else { return .render(sharing: false, publishing: false) }
        viewers[renderSessionID] = Viewer(period: period, isOutput: isOutput, lastTick: now)
        var leader = renderSessionID
        var others = 0
        for (id, other) in viewers where id != renderSessionID {
            guard now - other.lastTick < max(0.1, 3 * other.period) else { continue }
            others += 1
            if Self.leads(other, id, over: viewers[leader]!, leader) { leader = id }
        }
        if leader == renderSessionID { return .render(sharing: others > 0, publishing: true) }
        if isOutput && period - viewers[leader]!.period > Self.periodTolerance {
            return .render(sharing: true, publishing: false)
        }
        return .show
    }

    private static func leads(_ a: Viewer, _ aID: UInt64, over b: Viewer, _ bID: UInt64) -> Bool {
        if abs(a.period - b.period) > periodTolerance { return a.period < b.period }
        if a.isOutput != b.isOutput { return a.isOutput }
        return aID > bID
    }

    /// The newest shared frame, for a view whose role is `.show`.
    func latestSharedFrame() -> SharedFrame? {
        shareLock.lock()
        defer { shareLock.unlock() }
        return sharedFrame
    }

    /// Draws a shared frame into a view's drawable, if there is one. The caller commits the buffer.
    /// `showsCheckerboard`: as for `renderBlended`.
    func show(_ frame: SharedFrame, renderSessionID: UInt64,
              toDrawable drawable: CAMetalDrawable?, showsCheckerboard: Bool = false) -> MTLCommandBuffer? {
        shareLock.lock()
        let active = liveSessionIDs.contains(renderSessionID)
        shareLock.unlock()
        guard active, let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }
        if let drawable {
            guard render(texture: frame.texture, toDrawable: drawable, showsCheckerboard: showsCheckerboard,
                         commandBuffer: commandBuffer) else { return nil }
            commandBuffer.present(drawable)
        }
        return commandBuffer
    }

    /// Copies the frame into the next slot, for `publish` once the buffer is
    /// enqueued. Called under the render lock.
    private func share(_ texture: MTLTexture, commandBuffer: MTLCommandBuffer) -> (MTLTexture, UInt64)? {
        shareLock.lock()
        nextSharedSerial &+= 1
        let serial = nextSharedSerial
        let index = Int(serial % UInt64(Self.sharedSlotCount))
        if sharedSlots.count != Self.sharedSlotCount
            || sharedSlots[0].width != texture.width || sharedSlots[0].height != texture.height {
            sharedSlots = (0..<Self.sharedSlotCount).compactMap { _ in
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: texture.width, height: texture.height, mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .private
                return device.makeTexture(descriptor: desc)
            }
            sharedFrame = nil
        }
        let slot = sharedSlots.count == Self.sharedSlotCount ? sharedSlots[index] : nil
        shareLock.unlock()
        guard let slot, texture.pixelFormat == slot.pixelFormat,
              let blit = commandBuffer.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: slot, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        return (slot, serial)
    }

    /// Makes a shared frame the newest. Called under the render lock once its
    /// buffer is enqueued: a view that draws it commits later on the same
    /// queue, so it runs after the copy, and a view that falls back to it
    /// finds it as soon as the vsync it was rendered for counts.
    private func publish(_ shared: (slot: MTLTexture, serial: UInt64), target: CFTimeInterval) {
        shareLock.lock()
        // Slots are replaced on a size change; a frame from the old set is dropped.
        if sharedSlots.contains(where: { $0 === shared.slot }), (sharedFrame?.serial ?? 0) < shared.serial {
            sharedFrame = SharedFrame(texture: shared.slot, serial: shared.serial, target: target)
        }
        shareLock.unlock()
    }

    /// Called on the main thread for each Master chain edit. Only an edit that
    /// changes the chain's `historySignature` waits for a frame being encoded,
    /// like the deck lock in `DeckFXOutput.setChain`. The render thread
    /// prepares every snapshot it draws, so a value edit needs nothing here.
    /// A newly attached renderer passes `always`.
    func prepareFX(for chain: FXChain, always: Bool = false) {
        guard always || preparedSignature != chain.historySignature else { return }
        preparedSignature = chain.historySignature
        renderLock.lock()
        defer { renderLock.unlock() }
        #if VJDECK_TESTING
        fxPrepareCount += 1
        #endif
        fxProcessor.prepareHistory(for: chain)
    }

    /// Starts a display-link session, one per view showing this renderer. The
    /// ID prevents callbacks left over from an older view lifecycle from
    /// rendering into this renderer.
    func activate() -> UInt64 {
        renderLock.lock()
        defer { renderLock.unlock() }

        nextRenderSessionID &+= 1
        activeRenderSessionIDs.insert(nextRenderSessionID)
        clearStillImageResourcesLocked()
        shareLock.lock()
        liveSessionIDs.insert(nextRenderSessionID)
        shareLock.unlock()
        return nextRenderSessionID
    }

    /// Invalidates the matching display-link session and releases its cached
    /// still-image canvases after any render already holding the lock finishes.
    func deactivate(renderSessionID: UInt64) {
        renderLock.lock()
        defer { renderLock.unlock() }

        guard activeRenderSessionIDs.remove(renderSessionID) != nil else { return }
        clearStillImageResourcesLocked()
        shareLock.lock()
        liveSessionIDs.remove(renderSessionID)
        viewers[renderSessionID] = nil
        if viewers.count < 2 {
            sharedSlots = []
            sharedFrame = nil
        }
        shareLock.unlock()
        if activeRenderSessionIDs.isEmpty {
            layerCompositor.clearAllResources()
            scheduleFXReleaseLocked(after: FXProcessor.idleRelease)
        }
    }

    /// The window controller keeps this renderer after the Master window
    /// closes. With no view rendering, nothing reaches `process`, which
    /// releases the effects' textures for an empty chain, so they are
    /// released here once no frame has run a step for `idleRelease`,
    /// whatever the chain. A reopened window makes them again off the render
    /// thread, as after any idle release. Render lock.
    private func scheduleFXReleaseLocked(after wait: TimeInterval) {
        guard !fxReleaseScheduled else { return }
        fxReleaseScheduled = true
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.releaseIdleFX()
        }
    }

    func releaseIdleFX(at now: TimeInterval = CACurrentMediaTime()) {
        renderLock.lock()
        defer { renderLock.unlock() }
        fxReleaseScheduled = false
        guard activeRenderSessionIDs.isEmpty, let wait = fxProcessor.releaseIdleTextures(at: now) else { return }
        scheduleFXReleaseLocked(after: wait)
    }

    /// Keeps the canvases, so a redraw needs no allocation.
    private func invalidateCacheKeysLocked() {
        transformedKeyA = nil
        transformedKeyB = nil
        offscreenA.invalidate()
        offscreenB.invalidate()
        layerCompositor.invalidateCacheKeys()
    }

    func clearStillImageResourcesLocked() {
        transformedA = nil
        transformedB = nil
        transformedKeyA = nil
        transformedKeyB = nil
        layerCompositor.clearStillImageResources()
    }

    func clearDrawable(_ drawable: CAMetalDrawable) {
        let rpd = Self.renderPassDescriptor(for: drawable)
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    // MARK: - Private

    /// Nil when Metal cannot make the encoder. The pass then draws nothing,
    /// so its target keeps whatever it held: callers drop the frame.
    func makeRenderEncoderLocked(_ pass: EncoderPass, commandBuffer: MTLCommandBuffer,
                                 descriptor: MTLRenderPassDescriptor) -> MTLRenderCommandEncoder? {
        #if VJDECK_TESTING
        if failingEncoderPassesForTesting.contains(pass) { return nil }
        #endif
        return commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
    }

    private func ensureTexture(_ texture: inout MTLTexture?, width: Int, height: Int,
                               mipmapped: Bool = false) -> MTLTexture? {
        // A 1 × 1 texture has one level either way.
        let levels = mipmapped && max(width, height) > 1
        if texture == nil || texture!.width != width || texture!.height != height
            || (texture!.mipmapLevelCount > 1) != levels {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: levels
            )
            desc.usage = [.renderTarget, .shaderRead]
            texture = device.makeTexture(descriptor: desc)
        }
        return texture
    }

    /// False when the pass could not be encoded.
    @discardableResult
    private func clearTexture(_ texture: MTLTexture, background: OutputBackground, commandBuffer: MTLCommandBuffer) -> Bool {
        let alpha: Double = background == .transparent ? 0 : 1
        let rpd = Self.renderPassDescriptor(for: texture,
                                            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: alpha))
        guard let encoder = makeRenderEncoderLocked(.composite, commandBuffer: commandBuffer, descriptor: rpd) else {
            return false
        }
        encoder.endEncoding()
        return true
    }

    /// Nil when a still's canvas could not be allocated or drawn, or, with
    /// `dropsUnconvertedInput` (Layers), when the deck has a frame that could
    /// not be converted. Layers OFF shows nothing of that deck instead: black, or with
    /// `preserveStillAlpha` a transparent picture.
    private func prepareLayer(
        _ frame: MediaFrameSnapshot?,
        fx: DeckFXOutput.Result?,
        offscreen: inout ConvertedFrame,
        target: inout MTLTexture?,
        cacheKey: inout StillImageCacheKey?,
        commandBuffer: MTLCommandBuffer,
        preserveStillAlpha: Bool = false,
        dropsUnconvertedInput: Bool = false
    ) -> Layer? {
        let state = frame?.renderState ?? .identity
        let picture = fx?.texture ?? frame?.syphonTexture
            ?? bgraTexture(from: frame?.pixelBuffer, offscreen: &offscreen, commandBuffer: commandBuffer)
        // An empty deck is not a failure: Layers skips it before calling here.
        if picture == nil && dropsUnconvertedInput && frame?.pixelBuffer != nil { return nil }
        let source = picture ?? (preserveStillAlpha ? layerCompositor.transparentTexture : blackTexture)
        let flipped = fx == nil && frame?.syphonTexture != nil
        let keyed = fx?.producesAlpha == true
        let hasSourceAlpha = keyed || picture == nil || frame?.carriesAlpha == true
        let layer = Layer(texture: source, keyed: keyed, contentMode: state.contentMode,
                          flipped: flipped, transform: state.isStillImage ? state.transform : .identity,
                          hasSourceAlpha: hasSourceAlpha)

        // Fill stills keep the transform for the final viewport to avoid clipping.
        guard state.isStillImage && state.contentMode == .fit else {
            target = nil
            cacheKey = nil
            return layer
        }

        let canvasSize = MetalRenderer.stillImageCanvasSize(
            textureWidth: source.width,
            textureHeight: source.height
        )
        guard let transformed = ensureTexture(
            &target,
            width: canvasSize.width,
            height: canvasSize.height
        ) else { return nil }

        let nextCacheKey = frame?.sourceID(for: fx).map {
            StillImageCacheKey(
                sourceID: $0,
                transform: state.transform,
                textureWidth: source.width,
                textureHeight: source.height,
                flipped: flipped,
                contentMode: state.contentMode,
                preserveStillAlpha: preserveStillAlpha
            )
        }
        if nextCacheKey == nil || cacheKey != nextCacheKey {
            let size = CGSize(width: canvasSize.width, height: canvasSize.height)
            let drawn = preserveStillAlpha
                ? layerCompositor.renderForLayer(layer, over: nil, to: transformed, size: size, host: self,
                                                 commandBuffer: commandBuffer, pass: .stillCanvas)
                : render(layer, to: transformed, size: size, commandBuffer: commandBuffer, pass: .stillCanvas)
            // The key names the pixels on the canvas, so it moves on only
            // once they are encoded.
            guard drawn else {
                cacheKey = nil
                return nil
            }
            cacheKey = nextCacheKey
        }
        return Layer(texture: transformed, keyed: keyed, contentMode: .fit, hasSourceAlpha: hasSourceAlpha)
    }

    // MARK: - Internal Helpers for MasterLayerCompositor

    func clearTextureLocked(_ texture: MTLTexture, background: OutputBackground, commandBuffer: MTLCommandBuffer) -> Bool {
        clearTexture(texture, background: background, commandBuffer: commandBuffer)
    }

    func prepareLayerLocked(
        _ frame: MediaFrameSnapshot?,
        fx: DeckFXOutput.Result?,
        offscreen: inout ConvertedFrame,
        target: inout MTLTexture?,
        cacheKey: inout StillImageCacheKey?,
        commandBuffer: MTLCommandBuffer,
        preserveStillAlpha: Bool
    ) -> Layer? {
        prepareLayer(frame, fx: fx, offscreen: &offscreen, target: &target,
                     cacheKey: &cacheKey, commandBuffer: commandBuffer, preserveStillAlpha: preserveStillAlpha,
                     dropsUnconvertedInput: true)
    }

    func prepareABSideLocked(
        isA: Bool,
        frame: MediaFrameSnapshot?,
        fx: DeckFXOutput.Result?,
        commandBuffer: MTLCommandBuffer,
        dropsUnconvertedInput: Bool
    ) -> Layer? {
        if isA {
            return prepareLayer(frame, fx: fx, offscreen: &offscreenA, target: &transformedA,
                                cacheKey: &transformedKeyA, commandBuffer: commandBuffer,
                                preserveStillAlpha: true, dropsUnconvertedInput: dropsUnconvertedInput)
        } else {
            return prepareLayer(frame, fx: fx, offscreen: &offscreenB, target: &transformedB,
                                cacheKey: &transformedKeyB, commandBuffer: commandBuffer,
                                preserveStillAlpha: true, dropsUnconvertedInput: dropsUnconvertedInput)
        }
    }

    func releaseABStillCanvasLocked(isA: Bool) {
        if isA {
            transformedA = nil
            transformedKeyA = nil
        } else {
            transformedB = nil
            transformedKeyB = nil
        }
    }

    func ensureABOutputLocked(isA: Bool, size: CGSize) -> MTLTexture? {
        if isA {
            return ensureTexture(&outputA, width: Int(size.width), height: Int(size.height))
        } else {
            return ensureTexture(&outputB, width: Int(size.width), height: Int(size.height))
        }
    }

    func encodeLayerLocked(
        _ encoder: MTLRenderCommandEncoder,
        layer: Layer,
        size: CGSize,
        pipeline: MTLRenderPipelineState
    ) {
        encodeRender(encoder, layer: layer, size: size, pipeline: pipeline)
    }

    /// The A-B transition that keeps its gaps: its inputs are normalized and
    /// its result is premultiplied throughout (`premultipliedOutput`), so
    /// keyed Addition reads every side's alpha, and `additionKeys` says only
    /// which sides are keyed.
    func blendLayerLocked(
        textureA: MTLTexture,
        textureB: MTLTexture,
        to target: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        crossfade: Float,
        transitionDirection: Float,
        transitionOrigin: Float,
        blendMode: Int32,
        opacity: Float,
        additionKeys: Int32
    ) -> Bool {
        blend(textureA: textureA, textureB: textureB, to: target, commandBuffer: commandBuffer,
              crossfade: crossfade, transitionDirection: transitionDirection,
              transitionOrigin: transitionOrigin, blendMode: blendMode, opacity: opacity,
              additionKeys: additionKeys, premultipliedOutput: true)
    }

    static func makeRenderPassDescriptor(
        for texture: MTLTexture,
        clearColor: MTLClearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
    ) -> MTLRenderPassDescriptor {
        renderPassDescriptor(for: texture, clearColor: clearColor)
    }

    /// Both draws share one attachment and encoder. Only a keyed foreground
    /// uses source-over: ordinary inputs are drawn over black, whatever their
    /// alpha. Gaps in two keyed layers are opaque black. A keyed layer drawn
    /// without a background keeps its own.
    /// False when the pass could not be encoded.
    @discardableResult
    private func render(
        _ layer: Layer,
        over background: Layer? = nil,
        to target: MTLTexture,
        size: CGSize,
        commandBuffer: MTLCommandBuffer,
        pass: EncoderPass = .composite
    ) -> Bool {
        let rpd = Self.renderPassDescriptor(for: target)
        if background == nil && layer.keyed {
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        }
        guard let encoder = makeRenderEncoderLocked(pass, commandBuffer: commandBuffer, descriptor: rpd) else {
            return false
        }
        if let background {
            encodeRender(encoder, layer: background, size: size,
                         pipeline: background.keyed ? overPipelineState : opaquePipelineState)
        }
        encodeRender(encoder, layer: layer, size: size,
                     pipeline: !layer.keyed ? opaquePipelineState : background == nil ? bgraPipelineState : overPipelineState)
        encoder.endEncoding()
        return true
    }

    /// The drawable ignores alpha: a premultiplied texture shows black through its transparent parts.
    private func render(texture: MTLTexture, toDrawable drawable: CAMetalDrawable, showsCheckerboard: Bool,
                        commandBuffer: MTLCommandBuffer) -> Bool {
        let rpd = Self.renderPassDescriptor(for: drawable)
        guard let encoder = makeRenderEncoderLocked(.drawable, commandBuffer: commandBuffer, descriptor: rpd) else {
            return false
        }
        var uniforms = VideoVertexUniforms.identity
        encoder.setRenderPipelineState(showsCheckerboard ? overCheckerboardPipelineState : bgraPipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        if showsCheckerboard {
            // As large in the preview at any Master resolution.
            var size = Float(texture.height) / Self.checkerboardRows
            encoder.setFragmentBytes(&size, length: MemoryLayout<Float>.size, index: 0)
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()
        return true
    }

    private func blend(
        textureA: MTLTexture,
        textureB: MTLTexture,
        to target: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        crossfade: Float,
        transitionDirection: Float,
        transitionOrigin: Float,
        blendMode: Int32,
        opacity: Float,
        additionKeys: Int32,
        premultipliedOutput: Bool = false
    ) -> Bool {
        let rpd = Self.renderPassDescriptor(for: target)
        guard let encoder = makeRenderEncoderLocked(.composite, commandBuffer: commandBuffer, descriptor: rpd) else {
            return false
        }
        var uniforms = VideoVertexUniforms.identity
        var cf = crossfade
        var dir = transitionDirection
        var origin = transitionOrigin
        var mode = additionKeys == 0 ? blendMode : additionKeys
        var op = opacity
        var premultiplied: Int32 = premultipliedOutput ? 1 : 0
        encoder.setRenderPipelineState(additionKeys == 0 ? blendPipelineState : keyedAdditionPipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(textureA, index: 0)
        encoder.setFragmentTexture(textureB, index: 1)
        encoder.setFragmentBytes(&cf, length: MemoryLayout<Float>.size, index: 1)
        encoder.setFragmentBytes(&mode, length: MemoryLayout<Int32>.size, index: 2)
        encoder.setFragmentBytes(&op, length: MemoryLayout<Float>.size, index: 3)
        encoder.setFragmentBytes(&dir, length: MemoryLayout<Float>.size, index: 4)
        encoder.setFragmentBytes(&origin, length: MemoryLayout<Float>.size, index: 5)
        encoder.setFragmentBytes(&premultiplied, length: MemoryLayout<Int32>.size, index: 6)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()
        return true
    }

    /// Convert CVPixelBuffer to BGRA MTLTexture, converting YUV if needed.
    /// Nil when it cannot: the offscreen texture would still hold an earlier frame.
    private func bgraTexture(
        from pixelBuffer: CVPixelBuffer?,
        offscreen: inout ConvertedFrame,
        commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        guard let pixelBuffer = pixelBuffer, let cache = textureCache else { return nil }

        #if VJDECK_TESTING
        if failsInputConversionForTesting { return nil }
        #endif
        if offscreen.holds(pixelBuffer) { return offscreen.texture }
        #if VJDECK_TESTING
        conversionCount += 1
        #endif
        if YUVPlanes.canHold(pixelBuffer) {
            // YUV → BGRA conversion via offscreen render pass
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            guard let planes = YUVPlanes(pixelBuffer, cache: cache) else { return nil }

            // Create/reuse offscreen at video resolution
            if offscreen.texture?.width != w || offscreen.texture?.height != h {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false
                )
                desc.usage = [.renderTarget, .shaderRead]
                offscreen.texture = device.makeTexture(descriptor: desc)
            }
            guard let off = offscreen.texture else { return nil }

            let rpd = Self.renderPassDescriptor(for: off)
            guard let encoder = makeRenderEncoderLocked(.conversion, commandBuffer: commandBuffer,
                                                        descriptor: rpd) else { return nil }
            var uniforms = VideoVertexUniforms.identity
            encoder.setRenderPipelineState(yuvPipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
            planes.bind(to: encoder, keepsAlpha: true)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()
            offscreen.converted(pixelBuffer)
            return off
        } else {
            // BGRA — create texture directly
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTex
            )
            guard status == kCVReturnSuccess, let ref = cvTex,
                  let texture = CVMetalTextureGetTexture(ref) else { return nil }
            return LeasedFrameTexture.holdingLease(texture, of: pixelBuffer)
        }
    }

    private func renderForOutput(
        _ layer: Layer,
        over background: Layer?,
        target: inout MTLTexture?,
        size: CGSize,
        commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        if layer.texture === blackTexture { return blackTexture }
        guard let t = ensureTexture(&target, width: Int(size.width), height: Int(size.height)),
              render(layer, over: background, to: t, size: size, commandBuffer: commandBuffer) else { return nil }
        return t
    }

    private func encodeRender(
        _ encoder: MTLRenderCommandEncoder, layer: Layer, size: CGSize, pipeline: MTLRenderPipelineState
    ) {
        let texture = layer.texture
        let scale = MetalRenderer.presentationScale(
            textureSize: SIMD2<Float>(Float(texture.width), Float(texture.height)),
            viewSize: SIMD2<Float>(Float(size.width), Float(size.height)),
            contentMode: layer.contentMode
        )
        var uniforms = VideoVertexUniforms.make(
            baseScale: scale, viewSize: size, flipped: layer.flipped, transform: layer.transform
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    private static func renderPassDescriptor(
        for texture: MTLTexture,
        clearColor: MTLClearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
    ) -> MTLRenderPassDescriptor {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = clearColor
        return rpd
    }

    private static func renderPassDescriptor(for drawable: CAMetalDrawable) -> MTLRenderPassDescriptor {
        renderPassDescriptor(for: drawable.texture)
    }
}
