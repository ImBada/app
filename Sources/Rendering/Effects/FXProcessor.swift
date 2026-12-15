import Foundation
import Metal
import QuartzCore

/// One processor per deck or Master. Call serially on one render thread at a
/// time with an immutable chain snapshot and an external BGRA input. The caller
/// commits in order and must order any cross-queue reads before the next reuse
/// of the returned texture. The processor never submits or waits for GPU work.
/// If the input has mip levels, a first step that needs mips regenerates them
/// in place, so pass a mipmapped input only when its owner allows that.
final class FXProcessor {
    // Deck and Master must see the same time for a given display-link tick.
    static let timeEpoch = CACurrentMediaTime()

    static func shaderTime(_ targetTimestamp: TimeInterval, since epoch: TimeInterval = timeEpoch) -> Float {
        Float(targetTimestamp - epoch)
    }

    private struct Pair {
        var first: MTLTexture
        var second: MTLTexture

        subscript(pass: Int) -> MTLTexture {
            get { pass.isMultiple(of: 2) ? first : second }
            set {
                if pass.isMultiple(of: 2) { first = newValue } else { second = newValue }
            }
        }
    }

    private let loader: FXPipelines.Loader
    private var pipelines: FXPipelines?
    private let pass = MTLRenderPassDescriptor()
    private var full: Pair?
    /// Whether every full-size texture (pair, history, spare) has mip levels.
    private var mipmapped = false
    private var scratch: [Int: Pair] = [:]
    /// Half-size mipmapped scratch for pyramid effects. A margin of clamped
    /// frame edge surrounds the frame, then padding makes every level halve
    /// the one above exactly, so each reduction maps texels onto texels.
    private var pyramid: Pair?
    static let pyramidLevels = Int(FX_PYRAMID_MARGIN).trailingZeroBitCount + 1
    private struct History {
        let texture: MTLTexture
        /// The latest timestamp written. A display link that samples slightly
        /// earlier cannot age the history twice.
        let time: TimeInterval
    }
    private var histories: [UUID: History] = [:]
    private var spareHistories: [MTLTexture] = []
    private var historyVersion: UInt64 = 0
    /// Longest gap a Feedback step bridges in one frame.
    static let maxHistoryAge: TimeInterval = 0.1
    /// A history older than this was left by a pause: a closed output window,
    /// or a deck that drew nothing while unloaded or faded out. Feedback
    /// starts fresh instead of bringing the old picture back.
    static let staleHistoryAge: TimeInterval = 1
    /// When each `timeFromAppearance` step was first drawn.
    private var clockStarts: [UUID: TimeInterval] = [:]

    #if VJDECK_TESTING
    private(set) var encoderCount = 0
    private(set) var textureCount = 0
    private(set) var mipmapCount = 0
    private(set) var reduceCount = 0
    private(set) var copyCount = 0
    #endif

    /// Joins the device's background compile, starting it if needed.
    convenience init(device: MTLDevice) {
        self.init(loader: FXPipelines.loader(device: device))
    }

    convenience init(pipelines: FXPipelines) {
        self.init(loader: FXPipelines.Loader(pipelines))
    }

    init(loader: FXPipelines.Loader) {
        self.loader = loader
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
    }

    /// False until the pipelines finish compiling, and for good if that
    /// failed. Until then `process` returns its input unchanged.
    var isReady: Bool { readyPipelines() != nil }

    private func readyPipelines() -> FXPipelines? {
        if pipelines == nil { pipelines = loader.pipelines }
        return pipelines
    }

    /// Also called on deck edits so bypass resets Feedback and appearance
    /// clocks even when the renderer skips this processor entirely.
    func prepareHistory(for chain: FXChain) {
        guard historyVersion != chain.version else { return }
        // Discard trails on removal or bypass, but reuse the storage if the
        // fader comes back up. Reordering keeps the instance IDs.
        for id in histories.keys where !chain.steps.contains(where: { $0.historyID == id }) {
            if let spare = histories.removeValue(forKey: id) { spareHistories.append(spare.texture) }
        }
        // Effects removed from the chain free their storage.
        let unused = histories.count + spareHistories.count - chain.historyCount
        if unused > 0 { spareHistories.removeLast(min(unused, spareHistories.count)) }
        for id in clockStarts.keys where !chain.steps.contains(where: { $0.clockID == id }) {
            clockStarts.removeValue(forKey: id)
        }
        historyVersion = chain.version
    }

    /// targetTimestamp is CADisplayLink.targetTimestamp in seconds. On resource
    /// failure return the original input. A gap in Feedback starts fresh.
    /// Display links of different rates may call this at any interval, so
    /// Feedback shaders scale by `historyAge` rather than counting calls.
    /// `sources` holds the decks' pictures that steps read, by deck number. A
    /// step that reads `ownDeck` reads its own input instead, and one whose
    /// deck has no picture is skipped.
    func process(input: MTLTexture, chain: FXChain, targetTimestamp: TimeInterval,
                 commandBuffer: MTLCommandBuffer, sources: [Int: MTLTexture] = [:],
                 ownDeck: Int? = nil) -> MTLTexture {
        prepareHistory(for: chain)
        guard !chain.steps.isEmpty, let pipelines = readyPipelines() else { return input }

        let width = input.width
        let height = input.height
        let resized = full?.first.width != width || full?.first.height != height
        if resized || mipmapped != chain.mipmappedTextures {
            // Adding or removing the only mip-capable effect also restarts
            // Feedback, so every full-size texture agrees on having mips.
            mipmapped = chain.mipmappedTextures
            full = makePair(width: width, height: height, mipmapped: mipmapped)
            if resized { scratch.removeAll() }
            histories.removeAll()
            spareHistories.removeAll()
        }
        if !chain.usesPyramid {
            pyramid = nil
        } else if pyramid == nil || resized {
            pyramid = makePyramid(width: width, height: height)
        }
        guard var targets = full else { return input }

        let resolution = SIMD2(Float(width), Float(height))
        let aspect = resolution.x / resolution.y
        let time = Self.shaderTime(targetTimestamp)
        var source = input
        // The pair texture the next step writes. Skipped steps write nothing,
        // so the next step still reads the texture it does not write.
        var index = 0
        for step in chain.steps {
            guard let program = pipelines.programs[step.kindID] else { return input }
            var picture: MTLTexture?
            if let deck = step.sourceDeck {
                guard let texture = deck == ownDeck ? source : sources[deck] else { continue }
                picture = texture
            }
            var uniforms = step.uniforms
            uniforms.time = time
            uniforms.resolution = resolution
            uniforms.aspect = aspect
            var level = 0
            if let texel = step.pyramidTexel {
                // The finest level whose texels, 2 << level frame pixels tall,
                // are at least the effect's smallest texel.
                let pixels = texel * Float(height)
                while level < Self.pyramidLevels - 1 && Float(2 << level) < pixels { level += 1 }
            }
            uniforms.level = UInt32(level)
            if let id = step.clockID {
                // Another display link may sample slightly before the first frame.
                if let start = clockStarts[id] {
                    uniforms.time = Float(max(targetTimestamp - start, 0))
                } else {
                    clockStarts[id] = targetTimestamp
                    uniforms.time = 0
                }
            }

            if step.mipmappedInput {
                // Our own textures, and an input that already has levels, get
                // their mips in place. Any other input is drawn into the pair
                // texture this step does not write. Drawing keeps a swizzled
                // view's opaque alpha, which a blit would copy back out.
                if source === input && input.mipmapLevelCount == 1 {
                    #if VJDECK_TESTING
                    copyCount += 1
                    #endif
                    let copy = targets[index + 1]
                    guard encode(pipelines.copy, from: source, to: copy, original: nil, previous: nil,
                                 uniforms: &uniforms, commandBuffer: commandBuffer) else { return input }
                    source = copy
                }
                #if VJDECK_TESTING
                mipmapCount += 1
                #endif
                guard let blit = commandBuffer.makeBlitCommandEncoder() else { return input }
                blit.generateMipmaps(for: source)
                blit.endEncoding()
            }

            // Keep the effect input alive throughout all scratch passes for
            // blending and for effects that composite against the original.
            var current = source
            let history = step.historyID.flatMap { histories[$0] }
            // Its texture is still storage below.
            let previous = history?.texture
            let recent = history.flatMap { targetTimestamp - $0.time <= Self.staleHistoryAge ? $0 : nil }
            // Without a recent history, the step reads its own input at age 0.
            let feedback = step.historyID == nil ? nil : (recent?.texture ?? source)
            if let recent {
                uniforms.historyAge = Float(min(max(targetTimestamp - recent.time, 0), Self.maxHistoryAge))
            }
            if !program.scratch.isEmpty {
                let pyramidStep = step.pyramidTexel != nil
                guard let pair = pyramidStep ? pyramid
                        : scratchPair(width: width, height: height, divisor: program.divisor) else {
                    return input
                }
                for (passIndex, state) in program.scratch.enumerated() {
                    // Pyramid passes after the first follow the reductions in
                    // the alternation, so no pass reads the texture it writes.
                    let slot = pyramidStep && passIndex > 0 ? level + passIndex : passIndex
                    let target = pair[slot]
                    let targetLevel = pyramidStep && passIndex > 0 ? level : 0
                    guard encode(state, from: current, to: target, level: targetLevel, original: source,
                                 previous: feedback, uniforms: &uniforms, commandBuffer: commandBuffer)
                    else { return input }
                    current = target
                    if pyramidStep && passIndex == 0 {
                        for reduced in stride(from: 1, through: level, by: 1) {
                            #if VJDECK_TESTING
                            reduceCount += 1
                            #endif
                            uniforms.level = UInt32(reduced - 1)
                            guard encode(pipelines.reduce, from: current, to: pair[reduced], level: reduced,
                                         original: nil, previous: nil, uniforms: &uniforms,
                                         commandBuffer: commandBuffer) else { return input }
                            current = pair[reduced]
                        }
                        uniforms.level = UInt32(level)
                    }
                }
            }

            let target = targets[index]
            guard encode(program.final, from: current, to: target,
                         original: program.scratch.isEmpty ? nil : source, previous: feedback, picture: picture,
                         uniforms: &uniforms, commandBuffer: commandBuffer) else { return input }
            if let id = step.historyID {
                // Save this step before downstream effects run. Its previous
                // texture can immediately rejoin the writable pair, without a blit.
                guard let spare = previous ?? spareHistories.popLast()
                        ?? makeTexture(width: width, height: height, mipmapped: mipmapped)
                else { return input }
                targets[index] = spare
                full = targets
                histories[id] = History(texture: target, time: max(history?.time ?? targetTimestamp, targetTimestamp))
            }
            source = target
            index += 1
        }
        return source
    }

    private func encode(_ state: MTLRenderPipelineState, from input: MTLTexture, to output: MTLTexture,
                        level: Int = 0, original: MTLTexture?, previous: MTLTexture?, picture: MTLTexture? = nil,
                        uniforms: inout FXUniforms, commandBuffer: MTLCommandBuffer) -> Bool {
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].level = level
        #if VJDECK_TESTING
        encoderCount += 1
        #endif
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.setRenderPipelineState(state)
        encoder.setFragmentTexture(input, index: 0)
        if let original { encoder.setFragmentTexture(original, index: 1) }
        if let previous { encoder.setFragmentTexture(previous, index: 2) }
        if let picture { encoder.setFragmentTexture(picture, index: 3) }
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<FXUniforms>.stride, index: 0)
        // Each effect reads its parameter slots by name from its own struct (FXCommon.h).
        withUnsafeBytes(of: &uniforms.parameters) { slots in
            encoder.setFragmentBytes(slots.baseAddress!, length: slots.count, index: 1)
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    private func scratchPair(width: Int, height: Int, divisor: Int) -> Pair? {
        if let pair = scratch[divisor] { return pair }
        let pair = makePair(width: max(1, width / divisor), height: max(1, height / divisor), mipmapped: false)
        scratch[divisor] = pair
        return pair
    }

    private func makePyramid(width: Int, height: Int) -> Pair? {
        let margin = Int(FX_PYRAMID_MARGIN)
        func padded(_ size: Int) -> Int { ((size + 1) / 2 + 2 * margin + margin - 1) / margin * margin }
        return makePair(width: padded(width), height: padded(height), mipmapped: true, levels: Self.pyramidLevels)
    }

    private func makePair(width: Int, height: Int, mipmapped: Bool, levels: Int? = nil) -> Pair? {
        guard let first = makeTexture(width: width, height: height, mipmapped: mipmapped, levels: levels),
              let second = makeTexture(width: width, height: height, mipmapped: mipmapped, levels: levels)
        else { return nil }
        return Pair(first: first, second: second)
    }

    private func makeTexture(width: Int, height: Int, mipmapped: Bool, levels: Int? = nil) -> MTLTexture? {
        #if VJDECK_TESTING
        textureCount += 1
        #endif
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: mipmapped
        )
        if let levels { descriptor.mipmapLevelCount = levels }
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        return loader.device.makeTexture(descriptor: descriptor)
    }
}
