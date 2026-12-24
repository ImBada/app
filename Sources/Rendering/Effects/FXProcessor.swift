import Foundation
import Metal
import QuartzCore
import os

/// One processor per deck or Master. Call serially on one render thread at a
/// time with an immutable chain snapshot and an external BGRA input. The caller
/// commits in order and must order any cross-queue reads before the next reuse
/// of the returned texture. The processor never submits or waits for GPU work
/// on the caller's queue. Only textures made again after an idle release are
/// cleared on a queue of their own, and taken once that work has completed.
/// If the input has mip levels, a first step that needs mips regenerates them
/// in place, so pass a mipmapped input only when its owner allows that.
final class FXProcessor {
    // Deck and Master must see the same time for a given display-link tick.
    static let timeEpoch = CACurrentMediaTime()

    /// Seconds from `epoch`, clamped at 0, as whole seconds and a fraction.
    static func shaderTime(_ targetTimestamp: TimeInterval, since epoch: TimeInterval = timeEpoch) -> FXTime {
        let elapsed = min(max(targetTimestamp - epoch, 0), TimeInterval(UInt32.max))
        let seconds = elapsed.rounded(.down)
        let fraction = Float(elapsed - seconds)
        // Just under a whole second rounds up to 1 as a Float.
        if fraction >= 1 { return FXTime(seconds: UInt32(seconds) + 1, fraction: 0) }
        return FXTime(seconds: UInt32(seconds), fraction: fraction)
    }

    /// Cycles counted from the BPM Clock's first beat, for a speed set in beats (#242). Whole
    /// cycles wrap around 32 bits, also below 0, before a followed track's first beat.
    static func shaderTime(cycles: Double) -> FXTime {
        guard cycles.isFinite else { return FXTime() }
        let cycles = min(max(cycles, -9e18), 9e18)
        let whole = cycles.rounded(.down)
        let fraction = Float(cycles - whole)
        let count = UInt32(truncatingIfNeeded: Int64(whole))
        if fraction >= 1 { return FXTime(seconds: count &+ 1, fraction: 0) }
        return FXTime(seconds: count, fraction: fraction)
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
    /// Where automated controls (#130) read the beat. Tests set a clock of their own.
    var beatClock = BeatClock.shared
    /// The sound that controls react to (#131), of the deck or Master the chain belongs to.
    private let audio: FXAudioListener?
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
        /// The first cell of the lit run it was written in, for a step with a
        /// pattern. Another run starts fresh, also when no frame was drawn in
        /// the dark cells between them.
        let run: Int64?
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
    /// A pattern's shortest dark cell, ¼ beat, at 300 BPM. A few frames, so one shorter still
    /// was drawn, and ended the trail.
    static let shortestDark: TimeInterval = 0.05
    /// When each `timeFromAppearance` step was first drawn, by step.
    /// Processors that draw one chain for different consumers share it, so
    /// a Strobe flashes in step on all of them whichever drew it first.
    private final class Clocks {
        struct Start {
            let time: TimeInterval
            /// The first cell of the lit run it started with, for a step with a pattern.
            let run: Int64?
            /// The earliest dark frame after that run. Later ones start again, also when a loop
            /// goes back to the same run; another view may still draw one before it.
            var end = TimeInterval.infinity
            /// The latest dark frame since then, or `time`. A run that would have begun before it
            /// was entered in its middle, by a loop.
            var dark: TimeInterval

            init(time: TimeInterval, run: Int64?) {
                self.time = time
                self.run = run
                dark = time
            }
        }
        var starts: [UUID: Start] = [:]
    }
    /// Shared with `init(loader:sharingClocksWith:)`, under the owners' lock.
    private let clocks: Clocks

    /// The stored past inputs of one step with `FXChain.Step.frames`.
    private final class FrameRing {
        let texture: MTLTexture
        /// When each slice was stored.
        var times: [TimeInterval]
        /// The slice stored last.
        var newest = 0
        /// Slices holding frames, counting back from `newest`. Zero after a
        /// bypass, a pause or a new ring, so no earlier picture comes back.
        var count = 0
        /// When the next frame is due. Due times step by the interval, so
        /// stored frames stay on that grid whatever the display rate.
        var due: TimeInterval = 0
        /// The last time the step ran, to tell how far off the next frame is.
        var seen: TimeInterval = 0
        /// The interval `due` was set by, 0 while frames are stored by the beat.
        var interval: TimeInterval = 0
        /// Where the BPM Clock was the last time the step ran, for an interval set in beats.
        var beats: Double?

        init(texture: MTLTexture) {
            self.texture = texture
            times = Array(repeating: 0, count: texture.arrayLength)
        }
    }

    /// A ring allocated off the render thread. A 4K ring is over 100 MB.
    private final class PendingRing: @unchecked Sendable {
        enum State {
            case allocating
            case ready(MTLTexture)
            case failed
        }

        let width: Int
        let height: Int
        private let lock = NSLock()
        private var value = State.allocating
        /// When to try again after a failure. Render thread only.
        var retryAt: TimeInterval?

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }

        func finish(_ texture: MTLTexture?) {
            lock.lock()
            value = texture.map { .ready($0) } ?? .failed
            lock.unlock()
        }

        var state: State {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private var frameRings: [UUID: FrameRing] = [:]
    private var pendingRings: [UUID: PendingRing] = [:]
    private let ringAllocations = DispatchGroup()

    /// How long the textures stay after the steps stop running: an empty
    /// chain, or one whose effects are all off. An effect turned back on
    /// within this time finds them. After it they are released (#140).
    static let idleRelease: TimeInterval = 30
    /// The latest `targetTimestamp` a step ran at, or its result was reused.
    private var lastActive = -TimeInterval.infinity
    /// Whether a step that ran in the last `process` can leave transparent parts. A keyer in a
    /// dark cell of its pattern does not, though its chain does, unless a later step still shows
    /// earlier frames, which it may have keyed.
    private(set) var producedAlpha = false
    /// Whether the last `process` drew another text, or none, in place of one still being made
    /// (`FXTextTexture`). Its result must not be kept for a picture that stands still.
    private(set) var isAwaitingText = false
    /// Set when the textures were released. The GPU maps a new texture's
    /// memory on its first use, which takes several milliseconds for a 4K
    /// chain, so the next ones come from `prepared`, made and written once
    /// off the render thread, and the chain passes its input through
    /// meanwhile. The first textures and those for a new size are made in
    /// `process` as before.
    private var released = false
    /// Shared like `clocks`.
    private let texts: FXTexts
    #if VJDECK_TESTING
    private let sharesTexts: Bool
    #endif
    private var prepared: (layout: Layout, textures: FXTexturePreparation)?

    /// The full-size textures, the pyramid, the scratch pairs and the Feedback
    /// storage a chain needs. Only adding or removing effects changes it, like
    /// the flags it is made from.
    private struct Layout: Equatable {
        let width: Int
        let height: Int
        let mipmapped: Bool
        let pyramid: Bool
        let scratchDivisors: [Int]
        let histories: Int

        init(width: Int, height: Int, chain: FXChain) {
            self.width = width
            self.height = height
            mipmapped = chain.mipmappedTextures
            pyramid = chain.usesPyramid
            scratchDivisors = chain.scratchDivisors
            // Only running steps: `process` makes storage for a bypassed
            // Feedback when it first runs.
            histories = Set(chain.steps.compactMap(\.historyID)).count
        }

        /// The textures in order: the pair, the pyramid pair, a pair for each
        /// divisor, then the histories.
        var descriptors: [MTLTextureDescriptor] {
            let full = FXProcessor.descriptor(width: width, height: height, mipmapped: mipmapped)
            var list = [full, full]
            if pyramid {
                let size = FXProcessor.pyramidSize(width: width, height: height)
                let level = FXProcessor.descriptor(width: size.width, height: size.height, mipmapped: true,
                                                   levels: FXProcessor.pyramidLevels)
                list += [level, level]
            }
            for divisor in scratchDivisors {
                let size = FXProcessor.scratchSize(width: width, height: height, divisor: divisor)
                let pass = FXProcessor.descriptor(width: size.width, height: size.height, mipmapped: false)
                list += [pass, pass]
            }
            return list + Array(repeating: full, count: histories)
        }
    }

    private let preparations = DispatchGroup()
    private var frameUniforms = FXFrames()
    /// A frame this much earlier than due is stored anyway, so a 100 ms
    /// interval stores every sixth frame at 60 Hz despite rounding.
    static let frameTolerance: TimeInterval = 0.001
    /// How long a step whose ring could not be allocated waits to try again.
    static let ringRetryDelay: TimeInterval = 1
    private static let logger = Logger(subsystem: "VJDeck", category: "FXProcessor")

    #if VJDECK_TESTING
    private(set) var encoderCount = 0
    private(set) var textureCount = 0
    private(set) var mipmapCount = 0
    private(set) var reduceCount = 0
    private(set) var copyCount = 0
    /// Rings allocated, and frames stored into them.
    private(set) var ringCount = 0
    private(set) var captureCount = 0
    /// Makes this many upcoming ring allocations fail.
    var ringFailures = 0
    /// Ring allocations wait for this before they finish.
    var ringGate: DispatchSemaphore?
    /// Bytes of every ring held now.
    var ringBytes: Int { frameRings.values.reduce(0) { $0 + $1.texture.allocatedSize } }

    /// Whether a Feedback step has a trail to go on from.
    var hasTrailForTesting: Bool { !histories.isEmpty }

    /// Waits for the rings being allocated. The next frame uses them.
    func waitForFrameRings() {
        ringAllocations.wait()
    }

    /// Makes this many upcoming preparations fail.
    var preparationFailures = 0
    /// Preparations started.
    private(set) var preparationCount = 0
    var isReleased: Bool { released }
    /// Bytes of every texture held now, prepared ones included.
    var heldBytes: Int {
        var textures: [MTLTexture] = []
        if let full { textures += [full.first, full.second] }
        if let pyramid { textures += [pyramid.first, pyramid.second] }
        textures += scratch.values.flatMap { [$0.first, $0.second] }
        textures += histories.values.map(\.texture) + spareHistories + frameRings.values.map(\.texture)
        if !sharesTexts { textures += texts.owned }
        if case .ready(let ready) = prepared?.textures.state { textures += ready }
        return textures.reduce(0) { $0 + $1.allocatedSize }
    }

    var textCount: Int { texts.count }

    /// Waits for the texts being made. The next frame uses them.
    func waitForTexts() {
        texts.wait()
    }

    /// Waits for the textures being prepared. The next frame uses them.
    func waitForPreparedTextures() {
        preparations.wait()
    }
    #endif

    /// The local time of day at a `targetTimestamp`, in seconds after midnight, as the Timecode
    /// window reads it. Tests set their own.
    var timeOfDay: @Sendable (TimeInterval) -> Double = TimecodeClock.localTimeOfDay(at:)

    /// Joins the device's background compile, starting it if needed.
    convenience init(device: MTLDevice, audio: FXAudioListener? = nil) {
        self.init(loader: FXPipelines.loader(device: device), audio: audio)
    }

    convenience init(pipelines: FXPipelines) {
        self.init(loader: FXPipelines.Loader(pipelines))
    }

    /// With `other`, both processors share when each Strobe-like step
    /// appeared (`Clocks`), their texts, and the sound. Both must then be called under one
    /// lock, with the same chain edits. Without `audio` controls hear silence.
    init(loader: FXPipelines.Loader, sharingClocksWith other: FXProcessor? = nil, audio: FXAudioListener? = nil) {
        self.loader = loader
        self.audio = audio ?? other?.audio
        clocks = other?.clocks ?? Clocks()
        texts = other?.texts ?? FXTexts(device: loader.device)
        #if VJDECK_TESTING
        sharesTexts = other != nil
        #endif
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
        for id in clocks.starts.keys where !chain.steps.contains(where: { $0.clockID == id }) {
            clocks.starts.removeValue(forKey: id)
        }
        // Past inputs follow the same rules: removal frees them, and bypass
        // keeps the storage but forgets the frames.
        for id in frameRings.keys where !chain.frameIDs.contains(id) { frameRings.removeValue(forKey: id) }
        for id in pendingRings.keys where !chain.frameIDs.contains(id) { pendingRings.removeValue(forKey: id) }
        for (id, ring) in frameRings where !chain.steps.contains(where: { $0.frames?.id == id }) { ring.count = 0 }
        texts.hold(chain, pipelines: readyPipelines())
        historyVersion = chain.version
    }

    /// Forgets Feedback trails and stored frames, keeping their storage: what the effects run on
    /// has nothing to do with the frames before.
    func forgetHistory() {
        spareHistories += histories.values.map(\.texture)
        histories.removeAll()
        for ring in frameRings.values { ring.count = 0 }
    }

    /// targetTimestamp is when the frame shows, in `CACurrentMediaTime` seconds:
    /// the view's vsync plus its `PresentationLatency` lead. On resource
    /// failure return the original input. A gap in Feedback starts fresh.
    /// Display links of different rates may call this at any interval, so
    /// Feedback shaders scale by `historyAge` rather than counting calls.
    /// `sources` holds the decks' pictures that steps read, by deck number. A
    /// step that reads `ownDeck` reads its own input instead, and one whose
    /// deck has no picture is skipped. So is one that shows a web page without
    /// a picture in `pages`, which holds them by effect.
    func process(input: MTLTexture, chain: FXChain, targetTimestamp: TimeInterval,
                 commandBuffer: MTLCommandBuffer, sources: [Int: MTLTexture] = [:],
                 ownDeck: Int? = nil, pages: [UUID: FXPagePicture] = [:]) -> MTLTexture {
        producedAlpha = false
        isAwaitingText = false
        prepareHistory(for: chain)
        guard !chain.steps.isEmpty else {
            releaseIdleTextures(at: targetTimestamp)
            return input
        }
        guard let pipelines = readyPipelines() else { return input }

        let width = input.width
        let height = input.height
        lastActive = max(lastActive, targetTimestamp)
        guard prepareTextures(width: width, height: height, chain: chain) else { return input }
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
        // Effects removed from the chain free theirs, as for the pyramid.
        if scratch.count > chain.scratchDivisors.count {
            scratch = scratch.filter { chain.scratchDivisors.contains($0.key) }
        }
        guard var targets = full else { return input }

        let resolution = SIMD2(Float(width), Float(height))
        let aspect = resolution.x / resolution.y
        let time = Self.shaderTime(targetTimestamp)
        var source = input
        // Steps written so far. A step whose frames are still being allocated,
        // whose deck has no picture, or in a dark cell of its pattern, is
        // skipped, so the pair alternates by this count, not the step index.
        var index = 0
        var alpha = false
        var restingAlpha = false
        // Read once a frame, for all that moves with the beat or the sound.
        let beat = chain.followsBeat ? automationBeat(at: targetTimestamp) : nil
        let sound = chain.hearsSound ? automationSound(at: targetTimestamp) : nil
        for step in chain.steps {
            guard let program = pipelines.programs[step.kindID] else { return input }
            var run: FXPatternCurve.LitRun?
            if let gate = step.gate, let beat {
                guard gate.isLit(atBeats: beat.beats) else {
                    guard rest(step, on: source, width: width, height: height, at: targetTimestamp, beat: beat,
                               pipelines: pipelines, commandBuffer: commandBuffer) else { return input }
                    restingAlpha = restingAlpha || step.producesAlpha
                    continue
                }
                run = gate.litRun(atBeats: beat.beats)
            }
            var uniforms = step.uniforms
            if !step.automations.isEmpty { uniforms = step.uniforms(atBeats: beat?.beats ?? 0, sound: sound) }
            var picture: MTLTexture?
            if let deck = step.sourceDeck(with: uniforms) {
                guard let texture = deck == ownDeck ? source : sources[deck] else { continue }
                picture = texture
            }
            if let page = step.page {
                guard let shown = pages[page.id] else { continue }
                picture = shown.texture
            }
            var frames: MTLTexture?
            if let history = step.frames {
                guard let ring = frameRing(history, width: width, height: height, at: targetTimestamp,
                                           pipelines: pipelines, commandBuffer: commandBuffer) else { continue }
                guard store(source, in: ring, for: history, at: targetTimestamp, beat: beat,
                            pipelines: pipelines, commandBuffer: commandBuffer) else { return input }
                frames = ring.texture
            }
            var text: MTLTexture?, lookup = program.lookup
            if let program = program.text, let wanted = step.text { text = current(texts.text(wanted, for: program)) }
            if let program = program.glyphs, let wanted = step.glyphs { lookup = current(texts.glyphs(wanted, for: program)) }
            uniforms.time = if let cycle = step.cycleBeats, let beat { Self.shaderTime(cycles: beat.beats / cycle) } else { time }
            uniforms.resolution = resolution
            uniforms.aspect = aspect
            var level = 0
            if let texel = step.pyramidTexel(with: uniforms) {
                // The finest level whose texels, 2 << level frame pixels tall,
                // are at least the effect's smallest texel.
                let pixels = texel * Float(height)
                while level < Self.pyramidLevels - 1 && Float(2 << level) < pixels { level += 1 }
            }
            uniforms.level = UInt32(level)
            if let id = step.clockID {
                let start: TimeInterval
                let known = clocks.starts[id]
                if let known, targetTimestamp < known.end, run == nil || known.run == run?.first {
                    // Another display link may sample slightly before the first frame.
                    start = known.time
                } else {
                    // A pattern starts it again each time its cells light, on the beat. Worked
                    // out from the beat, so views that draw at different times agree, and kept
                    // for the run, so a new BPM does not move its phase. One that appears while
                    // its cells are lit starts then, and so does one a loop takes into the
                    // middle of a run (`Clocks.Start.dark`).
                    var lit = targetTimestamp
                    if let known, let run, let beat, beat.bpm > 0 {
                        let begun = targetTimestamp - run.beats * 60 / beat.bpm
                        if begun > known.dark { lit = begun }
                    }
                    start = lit
                    clocks.starts[id] = Clocks.Start(time: start, run: run?.first)
                }
                uniforms.time = Self.shaderTime(targetTimestamp, since: start)
            }
            if step.timeOfDay { uniforms.time = Self.shaderTime(timeOfDay(targetTimestamp), since: 0) }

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
            let recent = history.flatMap { history -> History? in
                guard targetTimestamp - history.time <= Self.staleHistoryAge else { return nil }
                // From before the pattern was set, it goes on too. So does one from the last
                // frame, whatever run its cell was in: no dark cell was in between, so an edit
                // of the cells or a jump of the clock moved the run under a step that kept on.
                if let run, let written = history.run, !run.goesOn(from: written),
                   targetTimestamp - history.time > Self.shortestDark { return nil }
                return history
            }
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
                                 previous: feedback, lookup: lookup, frames: frames,
                                 text: text, uniforms: &uniforms, commandBuffer: commandBuffer)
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
            // The history keeps the unblended output, which is blended for show after that.
            let blendsAfter = step.historyID != nil
                && FXBlendMode(rawValue: uniforms.blendMode)?.blendsAfterHistory == true
            let (mix, blendMode) = (uniforms.mix, uniforms.blendMode)
            if blendsAfter { (uniforms.mix, uniforms.blendMode) = (1, FXBlendMode.normal.rawValue) }
            guard encode(program.final, from: current, to: target,
                         original: program.scratch.isEmpty ? nil : source, previous: feedback,
                         lookup: lookup, frames: frames, picture: picture, text: text,
                         uniforms: &uniforms, commandBuffer: commandBuffer)
            else { return input }
            var output = target
            if let id = step.historyID {
                // Save this step before downstream effects run. Its previous
                // texture can immediately rejoin the writable pair, without a blit.
                guard let spare = previous ?? spareHistories.popLast()
                        ?? makeTexture(width: width, height: height, mipmapped: mipmapped)
                else { return input }
                targets[index] = spare
                full = targets
                histories[id] = History(texture: target, time: max(history?.time ?? targetTimestamp, targetTimestamp),
                                        run: run?.first)
                if blendsAfter {
                    // The previous texture has been read, so it takes the blended output.
                    (uniforms.mix, uniforms.blendMode) = (mix, blendMode)
                    guard encode(pipelines.blendOver, from: target, to: spare, original: source, previous: nil,
                                 uniforms: &uniforms, commandBuffer: commandBuffer) else { return input }
                    output = spare
                }
            }
            source = output
            index += 1
            alpha = alpha || step.producesAlpha
                || (restingAlpha && (step.historyID != nil || step.frames != nil))
        }
        producedAlpha = alpha
        return source
    }

    /// A step in a dark cell of its pattern (#241): the picture passes through. An effect that
    /// reads past inputs goes on storing them, so its echoes are there when the cell lights.
    /// Feedback forgets its trail, as when it is turned off, but keeps the storage: each lit run
    /// starts from the live picture. A clock that starts with the step starts again with the next
    /// run. False if a frame could not be stored.
    private func rest(_ step: FXChain.Step, on source: MTLTexture, width: Int, height: Int, at time: TimeInterval,
                      beat: BeatClock.Reading, pipelines: FXPipelines, commandBuffer: MTLCommandBuffer) -> Bool {
        if let id = step.historyID, let history = histories.removeValue(forKey: id) {
            spareHistories.append(history.texture)
        }
        if let id = step.clockID {
            var start = clocks.starts[id] ?? Clocks.Start(time: time, run: nil)
            // Another view may draw a dark frame from before the run began.
            if time > start.time {
                start.end = min(start.end, time)
                start.dark = max(start.dark, time)
            }
            clocks.starts[id] = start
        }
        guard let frames = step.frames,
              let ring = frameRing(frames, width: width, height: height, at: time, pipelines: pipelines,
                                   commandBuffer: commandBuffer) else { return true }
        return store(source, in: ring, for: frames, at: time, beat: beat, pipelines: pipelines,
                     commandBuffer: commandBuffer)
    }

    /// Notes when another text stands in for one still being made.
    private func current(_ made: (texture: MTLTexture, isCurrent: Bool)) -> MTLTexture {
        if !made.isCurrent { isAwaitingText = true }
        return made.texture
    }

    /// The BPM Clock's count and BPM heard when the frame shows, but for the automation offset
    /// (`BeatClock.automationOffset`). A followed deck can only be read close to now, so the clock
    /// is read now and carried on to the target.
    private func automationBeat(at targetTimestamp: TimeInterval) -> BeatClock.Reading {
        let now = CACurrentMediaTime()
        return beatClock.reading(at: now, ahead: beatClock.automationTime(at: targetTimestamp) - now)
    }

    /// The sound heard when the frame shows, read as the clock is.
    private func automationSound(at targetTimestamp: TimeInterval) -> AudioReading? {
        let now = CACurrentMediaTime()
        return audio?.reading(at: now, ahead: beatClock.automationTime(at: targetTimestamp) - now)
    }

    /// An owner that reuses a result of this chain without running it again.
    func noteActive(at time: TimeInterval) {
        lastActive = max(lastActive, time)
    }

    /// Releases every texture but the texts (`FXTexts`) once no step has run for `idleRelease`
    /// seconds before `time`, Feedback trails and stored frames included.
    /// Otherwise returns how long until then, or nil when nothing is held.
    /// `process` calls it for a chain without steps, a deck under its lock
    /// while its chain has none, and Master once no view renders it,
    /// whatever its chain.
    @discardableResult
    func releaseIdleTextures(at time: TimeInterval) -> TimeInterval? {
        guard full != nil || pyramid != nil || !scratch.isEmpty || !histories.isEmpty || !spareHistories.isEmpty
                || !frameRings.isEmpty || !pendingRings.isEmpty || prepared != nil else { return nil }
        let wait = lastActive + Self.idleRelease - time
        guard wait <= 0 else { return wait }
        // Metal frees them once the GPU work that uses them completes. The
        // pass still holds the last texture drawn.
        pass.colorAttachments[0].texture = nil
        full = nil
        pyramid = nil
        scratch.removeAll()
        histories.removeAll()
        spareHistories.removeAll()
        frameRings.removeAll()
        pendingRings.removeAll()
        prepared = nil
        released = true
        return nil
    }

    /// After a release, starts making the textures `chain` needs for a
    /// `width` × `height` input, off the render thread, and takes them once
    /// they are ready. True when `process` can run the chain now. An owner
    /// that is still preparing the input itself calls this to start both.
    @discardableResult
    func prepareTextures(width: Int, height: Int, chain: FXChain) -> Bool {
        guard released, !chain.steps.isEmpty else { return true }
        let layout = Layout(width: width, height: height, chain: chain)
        if let prepared, prepared.layout == layout {
            switch prepared.textures.state {
            case .preparing:
                return false
            case .failed:
                // `process` tries itself, as for the first textures.
                Self.logger.error("Could not prepare effect textures of \(width) × \(height)")
            case .ready(let textures):
                full = Pair(first: textures[0], second: textures[1])
                mipmapped = layout.mipmapped
                pyramid = layout.pyramid ? Pair(first: textures[2], second: textures[3]) : nil
                for (index, divisor) in layout.scratchDivisors.enumerated() {
                    let first = (layout.pyramid ? 4 : 2) + 2 * index
                    scratch[divisor] = Pair(first: textures[first], second: textures[first + 1])
                }
                spareHistories = Array(textures.suffix(layout.histories))
            }
            self.prepared = nil
            released = false
            return true
        }
        #if VJDECK_TESTING
        preparationCount += 1
        let fails = preparationFailures > 0
        preparationFailures = max(preparationFailures - 1, 0)
        #else
        let fails = false
        #endif
        // A new size or chain replaces one still being made.
        prepared = (layout, FXTexturePreparation(layout.descriptors, device: loader.device, group: preparations,
                                                 fails: fails))
        return false
    }

    /// Makes the texts of the chain that waits to take over on a beat (#243), if any, so they show
    /// on it. The owner calls this for each frame and edit, whatever runs now, after `prepareHistory`.
    func prepareTexts(forNext next: FXChain?) {
        texts.expect(next, pipelines: readyPipelines())
    }

    /// For a chain without steps whose `next` waits to take over on a beat (#243): what an idle
    /// release took is made again meanwhile, so the effects start on the beat and not a few
    /// frames after it.
    func prepareTextures(forNext next: FXChain, width: Int, height: Int, at time: TimeInterval) {
        guard !next.steps.isEmpty else { return }
        // The wait counts as use, or the next idle check would take them again.
        noteActive(at: time)
        prepareTextures(width: width, height: height, chain: next)
    }

    /// Frames larger than `FXFrameHistory.maxPixels` are stored halved, as
    /// often as it takes.
    static func frameSize(width: Int, height: Int) -> (width: Int, height: Int) {
        var size = (width: width, height: height)
        while size.width * size.height > FXFrameHistory.maxPixels {
            size = ((size.width + 1) / 2, (size.height + 1) / 2)
        }
        return size
    }

    /// The step's ring, or nil until its first one is allocated. When the
    /// frame size changes, the old ring keeps the step drawing until one of
    /// the new size is ready, and its frames move over. One allocation runs at
    /// a time, so a window being resized does not pile them up.
    private func frameRing(_ history: FXChain.Step.Frames, width: Int, height: Int, at time: TimeInterval,
                           pipelines: FXPipelines, commandBuffer: MTLCommandBuffer) -> FrameRing? {
        let size = Self.frameSize(width: width, height: height)
        let current = frameRings[history.id]
        if let current, current.texture.width == size.width, current.texture.height == size.height,
           current.texture.arrayLength == history.capacity {
            // The size came back before another finished allocating.
            pendingRings.removeValue(forKey: history.id)
            return current
        }
        if let pending = pendingRings[history.id] {
            switch pending.state {
            case .allocating:
                return current
            case .failed:
                if pending.retryAt == nil {
                    pending.retryAt = time + Self.ringRetryDelay
                    Self.logger.error("No memory for \(history.capacity) frames of \(pending.width) × \(pending.height)")
                }
                if let retryAt = pending.retryAt, time < retryAt { return current }
            case .ready(let texture):
                if pending.width == size.width && pending.height == size.height {
                    pendingRings.removeValue(forKey: history.id)
                    let ring = FrameRing(texture: texture)
                    if let current { move(current, to: ring, pipelines: pipelines, commandBuffer: commandBuffer) }
                    frameRings[history.id] = ring
                    return ring
                }
                // Outdated: allocate the size wanted now.
            }
        }
        #if VJDECK_TESTING
        ringCount += 1
        let fails = ringFailures > 0
        ringFailures = max(ringFailures - 1, 0)
        let gate = ringGate
        #else
        let fails = false
        #endif
        let pending = PendingRing(width: size.width, height: size.height)
        pendingRings[history.id] = pending
        let loader = loader
        let capacity = history.capacity
        DispatchQueue.global(qos: .userInitiated).async(group: ringAllocations) {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: size.width, height: size.height, mipmapped: false
            )
            descriptor.textureType = .type2DArray
            descriptor.arrayLength = capacity
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            #if VJDECK_TESTING
            gate?.wait()
            #endif
            pending.finish(fails ? nil : loader.device.makeTexture(descriptor: descriptor))
        }
        return current
    }

    /// Copies a ring's frames into one of another size, which then carries on
    /// from them. If a copy cannot be encoded, the new ring starts empty.
    private func move(_ old: FrameRing, to new: FrameRing, pipelines: FXPipelines,
                      commandBuffer: MTLCommandBuffer) {
        let capacity = new.times.count
        guard old.times.count == capacity else { return }
        for back in 0..<old.count {
            let slice = (old.newest - back + capacity) % capacity
            frameUniforms.taps.0 = UInt32(slice)
            var uniforms = FXUniforms()
            guard encode(pipelines.frameCopy, from: old.texture, to: new.texture, slice: slice, original: nil,
                         previous: nil, frames: old.texture, uniforms: &uniforms, commandBuffer: commandBuffer)
            else { return }
        }
        new.times = old.times
        new.newest = old.newest
        new.count = old.count
        new.due = old.due
        new.seen = old.seen
        new.interval = old.interval
        new.beats = old.beats
    }

    /// Stores the step input when its interval has passed since the last
    /// frame stored, then lists the stored frames for the shader, newest
    /// first, and the one closest to each tap. With an interval set in beats, it stores the
    /// first input of each period instead, and taps count periods back.
    private func store(_ input: MTLTexture, in ring: FrameRing, for history: FXChain.Step.Frames,
                       at time: TimeInterval, beat: BeatClock.Reading?, pipelines: FXPipelines,
                       commandBuffer: MTLCommandBuffer) -> Bool {
        let interval = history.interval
        let capacity = ring.times.count
        // Like Feedback, a gap of over a second starts again from this frame.
        if ring.count > 0 && time - ring.seen > Self.staleHistoryAge { ring.count = 0 }
        // A frame is stored if it is closer to the due time than the next one
        // will be, judging by the last gap. An interval that is not a whole
        // number of frames then still averages out to the interval, instead
        // of rounding up to the next frame every time.
        // Another display link may run this with an earlier time; the gap is
        // measured from the latest, and only a later frame is stored, so the
        // stored times keep ascending.
        let ahead = min(max(time - ring.seen, 0), interval) / 2
        let isLater = time > ring.seen
        ring.seen = max(ring.seen, time)
        let isDue: Bool
        if let every = history.beats, let beat {
            ring.interval = 0
            let starts = ring.beats.map {
                // A loop can take the clock back to the start of the same period.
                FXPattern.cell(atBeats: beat.beats, step: every) != FXPattern.cell(atBeats: $0, step: every)
                    || beat.beats < $0 - 1.0 / 16
            } ?? true
            if isLater { ring.beats = beat.beats }
            // A clock that wavers at a beat stores one frame, not three. One that a short loop
            // keeps inside a period goes on storing.
            let length = every * 60 / max(beat.bpm, 1)
            isDue = ring.count > 0 && isLater && time - ring.times[ring.newest] > (starts ? length / 4 : length * 1.5)
        } else {
            ring.beats = nil
            // A new interval counts from the last frame stored, at once.
            if ring.interval != interval {
                ring.interval = interval
                if ring.count > 0 { ring.due = ring.times[ring.newest] + interval }
            }
            isDue = ring.count > 0 && time > ring.times[ring.newest] && time + ahead >= ring.due - Self.frameTolerance
        }
        if ring.count == 0 || isDue {
            let slice = ring.count == 0 ? 0 : (ring.newest + 1) % capacity
            #if VJDECK_TESTING
            captureCount += 1
            #endif
            var uniforms = FXUniforms()
            uniforms.resolution = SIMD2(Float(ring.texture.width), Float(ring.texture.height))
            guard encode(pipelines.frameCapture, from: input, to: ring.texture, slice: slice, original: nil,
                         previous: nil, uniforms: &uniforms, commandBuffer: commandBuffer) else { return false }
            // A late frame moves the grid rather than storing the next ones in a burst.
            ring.due = ring.count == 0 ? time + interval : max(ring.due + interval, time + interval / 2)
            ring.newest = slice
            ring.times[slice] = time
            ring.count = min(ring.count + 1, capacity)
        }
        let count = ring.count
        let newest = ring.newest
        withUnsafeMutableBytes(of: &frameUniforms.slices) { raw in
            let slices = raw.bindMemory(to: UInt32.self)
            for back in 0..<count { slices[back] = UInt32((newest - back + capacity) % capacity) }
        }
        withUnsafeMutableBytes(of: &frameUniforms.ages) { raw in
            let ages = raw.bindMemory(to: Float.self)
            for back in 0..<count {
                // Another display link may sample slightly before the newest frame.
                ages[back] = Float(max(time - ring.times[(newest - back + capacity) % capacity], 0))
            }
        }
        frameUniforms.count = UInt32(count)
        withUnsafeMutableBytes(of: &frameUniforms.taps) { raw in
            let taps = raw.bindMemory(to: UInt32.self)
            for (index, age) in history.taps.prefix(taps.count).enumerated() {
                if history.beats != nil, beat != nil {
                    let back = min(Int((age / interval).rounded()), count - 1)
                    taps[index] = UInt32((newest - back + capacity) % capacity)
                    continue
                }
                // Ages ascend: the first closer than the next one is the closest.
                // Ties go to the newer frame, as in fxFrameSlice.
                var back = 0
                while back + 1 < count
                        && abs(time - ring.times[(newest - back - 1 + capacity) % capacity] - age)
                        < abs(time - ring.times[(newest - back + capacity) % capacity] - age) {
                    back += 1
                }
                taps[index] = UInt32((newest - back + capacity) % capacity)
            }
        }
        return true
    }

    private func encode(_ state: MTLRenderPipelineState, from input: MTLTexture, to output: MTLTexture,
                        level: Int = 0, slice: Int = 0, original: MTLTexture?, previous: MTLTexture?,
                        lookup: MTLTexture? = nil, frames: MTLTexture? = nil, picture: MTLTexture? = nil,
                        text: MTLTexture? = nil, uniforms: inout FXUniforms, commandBuffer: MTLCommandBuffer) -> Bool {
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].level = level
        pass.colorAttachments[0].slice = slice
        #if VJDECK_TESTING
        encoderCount += 1
        #endif
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.setRenderPipelineState(state)
        encoder.setFragmentTexture(input, index: 0)
        if let original { encoder.setFragmentTexture(original, index: 1) }
        if let previous { encoder.setFragmentTexture(previous, index: 2) }
        if let lookup { encoder.setFragmentTexture(lookup, index: 3) }
        if let frames {
            encoder.setFragmentTexture(frames, index: 4)
            encoder.setFragmentBytes(&frameUniforms, length: MemoryLayout<FXFrames>.stride, index: 2)
        }
        if let picture { encoder.setFragmentTexture(picture, index: 5) }
        if let text { encoder.setFragmentTexture(text, index: 6) }
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<FXUniforms>.stride, index: 0)
        // Each effect reads its parameter slots by name from its own struct (FXCommon.h).
        withUnsafeBytes(of: &uniforms.parameters) { slots in
            encoder.setFragmentBytes(slots.baseAddress!, length: slots.count, index: 1)
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    private static func scratchSize(width: Int, height: Int, divisor: Int) -> (width: Int, height: Int) {
        (max(1, width / divisor), max(1, height / divisor))
    }

    private func scratchPair(width: Int, height: Int, divisor: Int) -> Pair? {
        if let pair = scratch[divisor] { return pair }
        let size = Self.scratchSize(width: width, height: height, divisor: divisor)
        let pair = makePair(width: size.width, height: size.height, mipmapped: false)
        scratch[divisor] = pair
        return pair
    }

    private static func pyramidSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let margin = Int(FX_PYRAMID_MARGIN)
        func padded(_ size: Int) -> Int { ((size + 1) / 2 + 2 * margin + margin - 1) / margin * margin }
        return (padded(width), padded(height))
    }

    private func makePyramid(width: Int, height: Int) -> Pair? {
        let size = Self.pyramidSize(width: width, height: height)
        return makePair(width: size.width, height: size.height, mipmapped: true, levels: Self.pyramidLevels)
    }

    private func makePair(width: Int, height: Int, mipmapped: Bool, levels: Int? = nil) -> Pair? {
        guard let first = makeTexture(width: width, height: height, mipmapped: mipmapped, levels: levels),
              let second = makeTexture(width: width, height: height, mipmapped: mipmapped, levels: levels)
        else { return nil }
        return Pair(first: first, second: second)
    }

    private static func descriptor(width: Int, height: Int, mipmapped: Bool,
                                   levels: Int? = nil) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: mipmapped
        )
        if let levels { descriptor.mipmapLevelCount = levels }
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        return descriptor
    }

    private func makeTexture(width: Int, height: Int, mipmapped: Bool, levels: Int? = nil) -> MTLTexture? {
        #if VJDECK_TESTING
        textureCount += 1
        #endif
        return loader.device.makeTexture(
            descriptor: Self.descriptor(width: width, height: height, mipmapped: mipmapped, levels: levels)
        )
    }
}

/// Textures made off the render thread and cleared once on a queue of their
/// own, then handed over when that has completed. The GPU maps a texture's
/// memory on its first use: for a 4K chain that adds several milliseconds to
/// the first frame that draws into new textures (#140).
final class FXTexturePreparation: @unchecked Sendable {
    enum State {
        case preparing
        case ready([MTLTexture])
        case failed
    }

    private let lock = NSLock()
    private var value = State.preparing
    private static let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()

    /// Starts at once. `group`, if any, is left when the textures are ready or have failed.
    init(_ descriptors: [MTLTextureDescriptor], device: MTLDevice, group: DispatchGroup? = nil, fails: Bool = false) {
        group?.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let textures = descriptors.compactMap { device.makeTexture(descriptor: $0) }
            let queue = Self.queue?.device === device ? Self.queue : device.makeCommandQueue()
            guard !fails, textures.count == descriptors.count, let buffer = queue?.makeCommandBuffer() else {
                return finish(nil, group: group)
            }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            for texture in textures {
                pass.colorAttachments[0].texture = texture
                for level in 0..<texture.mipmapLevelCount {
                    pass.colorAttachments[0].level = level
                    guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else {
                        return finish(nil, group: group)
                    }
                    encoder.endEncoding()
                }
            }
            buffer.addCompletedHandler { [self] buffer in
                finish(buffer.status == .completed ? textures : nil, group: group)
            }
            buffer.commit()
        }
    }

    private func finish(_ textures: [MTLTexture]?, group: DispatchGroup?) {
        lock.lock()
        value = textures.map { .ready($0) } ?? .failed
        lock.unlock()
        group?.leave()
    }

    var state: State {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
