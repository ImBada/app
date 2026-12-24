import CoreVideo
import Foundation
import Metal
import Synchronization

/// One producer per deck, shared by its display link, both Master views and
/// the effects of decks that read its picture (Displace).
/// The lock protects the value snapshot, Metal resources and last encoded frame.
///
/// A deck without a picture draws a chain that needs none (`FXChain.drawsAlone`), such as Title, on
/// a transparent canvas of Master's size. The result keeps that alpha for every view, in the one
/// lane: `AlphaLane` is for pictures, while the background is black.
final class DeckFXOutput: @unchecked Sendable {
    typealias Frame = MediaFrameSnapshot

    struct Result {
        let texture: MTLTexture
        let revision: UInt64
        let producesAlpha: Bool
    }

    /// Which picture of another deck a result was drawn with.
    private struct PictureKey: Equatable {
        let texture: ObjectIdentifier
        let revision: UInt64
    }

    // MARK: Decks that read other decks

    private struct Entry {
        weak var output: DeckFXOutput?
    }
    /// The open decks by number, for steps that read another deck.
    private static let decks = Mutex<[Int: Entry]>([:])
    /// This deck's number among them, 0 when it has none.
    private let number = Atomic<Int>(0)
    /// The decks the chain reads, as bits (`FXChain.sourceDecks`). Encoders
    /// read it before locking, to lock those decks too.
    private let readDecks = Atomic<UInt64>(0)
    /// When Master last drew the deck through this chain (`CACurrentMediaTime`
    /// seconds, as bits): its own view then draws it for Master's time.
    private let masterDrawnAt = Atomic<UInt64>((-Double.infinity).bitPattern)

    /// Master draws the deck through this chain at `time`.
    func noteDrawnByMaster(at time: CFTimeInterval) {
        masterDrawnAt.store(time.bitPattern, ordering: .relaxed)
    }

    /// Master drew the deck through this chain at `time` or since.
    func drawnByMaster(since time: CFTimeInterval) -> Bool {
        Double(bitPattern: masterDrawnAt.load(ordering: .relaxed)) >= time
    }

    /// The deck's current frame for decks that read it, set once by its deck
    /// before it registers. Called before any producer lock is taken.
    var frameSource: (@Sendable (TimeInterval) -> Frame?)?

    /// Lets other decks' effects read this deck as Deck `number`, or no longer
    /// when nil. A deck that had the number loses it.
    static func register(_ output: DeckFXOutput, as number: Int?) {
        decks.withLock { decks in
            for (key, entry) in decks where entry.output === output || entry.output == nil {
                decks[key] = nil
            }
            if let number {
                decks[number]?.output?.number.store(0, ordering: .relaxed)
                decks[number] = Entry(output: output)
            }
            output.number.store(number ?? 0, ordering: .relaxed)
        }
    }

    private static func deck(_ number: Int) -> DeckFXOutput? {
        decks.withLock { $0[number]?.output }
    }

    // Master can cull the hidden input before taking any producer locks.
    // The encoded result carries the actual flag for the snapshot rendered.
    private let keyed = Atomic<Bool>(false)
    var producesAlpha: Bool { keyed.load(ordering: .relaxed) }

    /// `FXChain.drawsAlone`, of the chain set or the one waiting: an empty deck has something to show.
    private let alone = Atomic<Bool>(false)
    var drawsAlone: Bool { alone.load(ordering: .relaxed) }

    /// `FXChain.drawsForEachView`, for the deck's own view to pick its time
    /// without a lock.
    private let perView = Atomic<Bool>(false)
    var drawsForEachView: Bool { perView.load(ordering: .relaxed) }

    /// The Master frame the chain's input covers, as `width << 32 | height`.
    /// A larger source shrinks to it first: effects scale with the frame, so
    /// only sharpness that Master would not show is lost. 0 keeps the source
    /// size, and so does a chain that can zoom in (`FXChain.magnifies`). An empty deck's canvas
    /// always has this size, and there is none at 0.
    private let coverSize = Atomic<UInt64>(0)
    /// While the deck's Syphon output has a receiver, the chain runs at the
    /// source size, which that output sends.
    private let keepsSourceSize = Atomic<Bool>(false)
    /// The background is transparent (`OutputBackground`): the chain runs on a picture's own alpha for
    /// every view, and nothing needs `AlphaLane`. Otherwise it runs on the picture over black.
    private let keepsSourceAlpha = Atomic<Bool>(false)

    private let renderer: MetalRenderer
    /// Its own: a deck without effects draws its frames through the
    /// renderer's cache on its display link, while readers convert them here.
    private let textureCache: CVMetalTextureCache?
    private let pipelineLoader: FXPipelines.Loader
    private let processor: FXProcessor
    private let lock = NSLock()
    /// The chain that runs, for the time of the last encode.
    private var chain = FXChain()
    /// The chain set, and the one that takes over from it at a beat.
    private var turn = FXChainTurn()
    /// The newest value edit, which the next encode applies, so that a mapped
    /// knob never waits for a frame being encoded.
    private let pendingChain = Mutex<FXChainTurn?>(nil)
    /// Main thread only: the history layout last applied under the lock.
    private var appliedSignature: FXChain.HistorySignature?
    /// Main thread only: the texts last applied under the lock, the waiting chain's too.
    private var appliedTexts: [FXChain.Text] = []
    private var conversion: MTLTexture?
    private let conversionPass = MTLRenderPassDescriptor()
    /// The latest time a frame needed `conversion`.
    private var conversionUsed = -TimeInterval.infinity
    /// Set when `conversion` was released: like the processor's textures,
    /// the next one comes ready from `preparedConversion`.
    private var conversionReleased = false
    private var preparedConversion: (size: ConversionSize, texture: FXTexturePreparation)?
    private struct ConversionSize: Equatable {
        let width: Int
        let height: Int
        let mipmapped: Bool
    }
    /// Whether `releaseIdleTextures` is due to run.
    private var releaseScheduled = false
    private let preparations = DispatchGroup()

    // Keep the pixel buffer alive so a pool cannot recycle its identity.
    private var pixels: CVPixelBuffer?
    private var loadID: Int?
    private var syphonFrameID: UInt64?
    private var stillID: MediaRenderSourceID?
    private var lastTime: TimeInterval = 0
    private var result: Result?
    /// The last frame drawn was an empty deck's canvas.
    private var showsCanvas = false
    /// The chain version `result` was drawn with.
    private var resultVersion: UInt64?
    /// The input size limit `result` was drawn with, as `sizeLimit`.
    private var resultLimit: UInt64 = 0
    /// Whether `result` was drawn from a picture with its alpha.
    private var resultKeepsAlpha = false
    private var revision: UInt64 = 0
    /// The other decks' pictures `result` was drawn with.
    private var pictureKeys: [Int: PictureKey] = [:]
    /// The web pages that the effects show. Tests set their own.
    var pageStore = FXPageStore.shared
    /// The pages' pictures `result` was drawn with, by effect (`FXPagePicture.revision`).
    private var pageKeys: [UUID: UInt64] = [:]
    /// Copy of the previous opaque frame saved right before a cyclic step
    /// overwrites it, so an alpha lane enabled mid-tick (or after idle
    /// release) can still read the exact picture the opaque pass used.
    private var loopSnapshot: MTLTexture?
    private var loopSnapshotResult: Result?
    private var loopSnapshotTime: TimeInterval = 0

    /// Master Layers composites a picture's own alpha (`MediaFrameSnapshot.carriesAlpha`),
    /// so for it the chain runs on that alpha. With a black background,
    /// everything else (the deck view, Layers OFF, decks reading this one)
    /// keeps the opaque input, and the two never share a result: the lane has
    /// its own processor, history, conversion texture and cache. Its processor shares the deck's clocks,
    /// so a Strobe flashes in step with the deck view however late Layers
    /// started, and gets every chain edit the deck's does (`applyLocked`).
    /// Made on first use, and dropped once unused for
    /// `FXProcessor.idleRelease` (`releaseIdleTextures`) or when the chain
    /// has no steps.
    private final class AlphaLane {
        let processor: FXProcessor
        var conversion: MTLTexture?
        let conversionPass = MTLRenderPassDescriptor()
        var result: Result?
        var resultVersion: UInt64?
        var resultLimit: UInt64 = 0
        var pixels: CVPixelBuffer?
        var loadID: Int?
        var syphonFrameID: UInt64?
        var stillID: MediaRenderSourceID?
        var pictureKeys: [Int: PictureKey] = [:]
        var pageKeys: [UUID: UInt64] = [:]
        var lastTime: TimeInterval = 0
        /// Latest timestamp processed by `processor`, kept distinct from
        /// tick-aligned `lastTime` so Feedback/history never runs backwards.
        var lastHistoryTime: TimeInterval = -TimeInterval.infinity
        var lastUsed: TimeInterval

        init(loader: FXPipelines.Loader, sharingClocksWith deck: FXProcessor, at time: TimeInterval) {
            processor = FXProcessor(loader: loader, sharingClocksWith: deck)
            lastUsed = time
            // A rounded Fill size can leave a fraction of a texel uncovered.
            conversionPass.colorAttachments[0].loadAction = .clear
            conversionPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            conversionPass.colorAttachments[0].storeAction = .store
        }

        func forget() {
            result = nil
            pixels = nil
            lastHistoryTime = -TimeInterval.infinity
        }
    }
    private var alphaLane: AlphaLane?

    /// How long after Layers last requested the alpha lane a deck view keeps
    /// proactively stepping it in lockstep for mutual-Displace loops.
    private static let alphaLaneSyncWindow: TimeInterval = 0.5

    /// How long after `lastTime` a request still gets `result` when its frame
    /// is the same, even from a chain that moves. Views draw at most 60 times
    /// a second, 1/60 s apart on 60 and 120 Hz displays, so one view alone
    /// gets a new result each time, while views on two displays whose vsyncs
    /// differ in phase get one between them.
    private static let tick: TimeInterval = 0.75 / 60
    /// The same for a chain that each view draws for its own time: under one
    /// refresh at 120 Hz, as a view one refresh ahead or behind needs its own.
    private static let ownViewTick: TimeInterval = 0.5 / 120

    /// A result drawn for `drawn` serves a view asking for `time`. An earlier
    /// time takes the newer result, unless each view draws for its own.
    private func isSameTickLocked(_ time: TimeInterval, as drawn: TimeInterval) -> Bool {
        chain.drawsForEachView ? abs(time - drawn) < Self.ownViewTick : time - drawn < Self.tick
    }

    /// The pipelines compile in the background. Until they are ready, frames
    /// pass through without effects, and no result is kept.
    init(renderer: MetalRenderer, pipelines: FXPipelines.Loader? = nil, audio: FXAudioListener? = nil) {
        self.renderer = renderer
        textureCache = renderer.makeTextureCache()
        pipelineLoader = pipelines ?? FXPipelines.loader(device: renderer.device)
        processor = FXProcessor(loader: pipelineLoader, audio: audio)
        conversionPass.colorAttachments[0].loadAction = .dontCare
        conversionPass.colorAttachments[0].storeAction = .store
        // For the passes that clear: an empty deck's canvas, and pictures with their alpha.
        conversionPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        // A deck restored at launch may draw no frame until an effect turns on.
        pipelineLoader.whenFinished { [weak self] in
            guard let self else { return }
            lock.withLock { self.prepareTextsLocked() }
        }
    }

    /// Called when Master's resolution changes.
    func setCoverSize(width: Int, height: Int) {
        let packed = width > 0 && height > 0 ? UInt64(width) << 32 | UInt64(height) : 0
        coverSize.store(packed, ordering: .relaxed)
    }

    /// Called by the deck's display link with whether its Syphon output has a receiver.
    func setKeepsSourceSize(_ keeps: Bool) {
        keepsSourceSize.store(keeps, ordering: .relaxed)
    }

    /// Called when the background changes. Takes effect with the next frame.
    func setKeepsSourceAlpha(_ keeps: Bool) {
        keepsSourceAlpha.store(keeps, ordering: .relaxed)
    }

    private var sizeLimit: UInt64 {
        keepsSourceSize.load(ordering: .relaxed) ? 0 : coverSize.load(ordering: .relaxed)
    }

    /// The size a `width` × `height` source enters the chain at: the smallest
    /// one with its aspect that still covers the limit, so Master's Fill mode
    /// draws it at no less than one texel per pixel. A smaller source keeps its size.
    static func inputSize(width: Int, height: Int, limit: UInt64) -> (width: Int, height: Int) {
        let (coverWidth, coverHeight) = canvasSize(limit)
        guard limit != 0, width > 0, height > 0 else { return (width, height) }
        let scale = max(Double(coverWidth) / Double(width), Double(coverHeight) / Double(height))
        guard scale < 1 else { return (width, height) }
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    /// An empty deck's canvas is all of `coverSize`.
    private static func canvasSize(_ cover: UInt64) -> (width: Int, height: Int) {
        (Int(cover >> 32), Int(cover & 0xffff_ffff))
    }

    /// The chain draws when the deck has no picture.
    private var drawsCanvasLocked: Bool { chain.drawsAlone && coverSize.load(ordering: .relaxed) != 0 }

    #if VJDECK_TESTING
    /// Edits that waited for the lock.
    private(set) var lockedChainCount = 0
    var isReleaseScheduled: Bool { lock.withLock { releaseScheduled } }
    /// Bytes of the effects' textures and the conversion texture held now.
    var heldBytes: Int {
        lock.withLock {
            var bytes = processor.heldBytes + (conversion?.allocatedSize ?? 0) + (loopSnapshot?.allocatedSize ?? 0)
            if case .ready(let textures) = preparedConversion?.texture.state { bytes += textures[0].allocatedSize }
            if let alphaLane {
                bytes += alphaLane.processor.heldBytes + (alphaLane.conversion?.allocatedSize ?? 0)
            }
            return bytes
        }
    }
    var hasAlphaLane: Bool { lock.withLock { alphaLane != nil } }
    var hasLoopSnapshot: Bool { lock.withLock { loopSnapshot != nil } }
    var textCount: Int { lock.withLock { processor.textCount } }
    /// Whether the last frame, or the last one of the alpha lane, lacked its text.
    var isAwaitingText: Bool { lock.withLock { processor.isAwaitingText || alphaLane?.processor.isAwaitingText == true } }
    func waitForTexts() { lock.withLock { processor.waitForTexts() } }
    /// Waits for the textures being prepared. The next frame uses them.
    func waitForPreparedTextures() {
        processor.waitForPreparedTextures()
        lock.withLock { alphaLane }?.processor.waitForPreparedTextures()
        preparations.wait()
    }
    #endif

    /// Called on the main thread for each edit. Like Master's `prepareFX`, only
    /// an edit that changes the history layout waits for a frame being
    /// encoded. So does one that leaves no steps, since no encode would follow
    /// to free the last frame, or to release the effects' textures once they
    /// have been idle for `FXProcessor.idleRelease`. And so does one that
    /// changes a text: it is made at once, for a deck that nothing draws until
    /// it goes on air.
    /// `next` takes over in the first frame that shows at its moment or later.
    func setChain(_ snapshot: FXChain, next: FXChainNext? = nil) {
        let turn = FXChainTurn(snapshot, next: next)
        keyed.store(turn.producesAlpha, ordering: .relaxed)
        alone.store(turn.drawsAlone, ordering: .relaxed)
        perView.store(snapshot.drawsForEachView, ordering: .relaxed)
        readDecks.store(turn.sourceDecks, ordering: .relaxed)
        let texts = snapshot.texts + (next?.chain.texts ?? [])
        if !snapshot.steps.isEmpty, snapshot.historySignature == appliedSignature, texts == appliedTexts {
            pendingChain.withLock { $0 = turn }
            return
        }
        appliedSignature = snapshot.historySignature
        appliedTexts = texts
        lock.lock()
        defer { lock.unlock() }
        #if VJDECK_TESTING
        lockedChainCount += 1
        #endif
        pendingChain.withLock { $0 = nil }
        self.turn = turn
        applyTurnLocked(at: max(CACurrentMediaTime(), lastTime))
        if chain.steps.isEmpty { scheduleReleaseLocked(after: FXProcessor.idleRelease) }
    }

    private func scheduleReleaseLocked(after delay: TimeInterval) {
        guard !releaseScheduled else { return }
        releaseScheduled = true
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.releaseIdleTextures()
        }
    }

    /// Drops the alpha lane once Layers has not used it for
    /// `FXProcessor.idleRelease` seconds, whatever the chain. While the chain
    /// has no steps, releases the effects' textures, and the conversion
    /// texture once other decks' effects stopped reading it too, after
    /// `FXProcessor.idleRelease` seconds without use. Checks again until then.
    func releaseIdleTextures(at now: TimeInterval = CACurrentMediaTime()) {
        lock.lock()
        defer { lock.unlock() }
        releaseScheduled = false
        applyPendingLocked(at: max(now, lastTime))
        var laneWait: TimeInterval?
        if let alphaLane {
            let left = alphaLane.lastUsed + FXProcessor.idleRelease - now
            if left > 0 { laneWait = left } else { self.alphaLane = nil }
        }
        if loopSnapshot != nil || loopSnapshotResult != nil {
            let left = loopSnapshotTime + FXProcessor.idleRelease - now
            if left > 0 {
                laneWait = min(laneWait ?? left, left)
            } else {
                loopSnapshot = nil
                loopSnapshotResult = nil
            }
        }
        // An edit that leaves no steps schedules the next check.
        guard chain.steps.isEmpty else {
            if let laneWait { scheduleReleaseLocked(after: laneWait) }
            return
        }
        alphaLane = nil
        loopSnapshot = nil
        loopSnapshotResult = nil
        var wait = processor.releaseIdleTextures(at: now)
        if conversion != nil || preparedConversion != nil {
            let left = conversionUsed + FXProcessor.idleRelease - now
            if left > 0 {
                wait = min(wait ?? left, left)
            } else {
                conversion = nil
                conversionPass.colorAttachments[0].texture = nil
                preparedConversion = nil
                conversionReleased = true
                // The frame kept for readers may be the conversion texture.
                forgetFrameLocked()
            }
        }
        if let wait { scheduleReleaseLocked(after: wait) }
    }

    /// Brings the chain up to date for a frame that shows at `time`.
    private func applyPendingLocked(at time: TimeInterval) {
        if let edit = pendingChain.withLock({ pending in defer { pending = nil }; return pending }) {
            turn = edit
        }
        applyTurnLocked(at: time)
    }

    private func applyTurnLocked(at time: TimeInterval) {
        applyLocked(turn.chain(at: time))
        prepareTextsLocked()
    }

    private func prepareTextsLocked() {
        processor.prepareTexts(forNext: turn.next?.chain)
    }

    private func applyLocked(_ snapshot: FXChain) {
        guard chain.version != snapshot.version else { return }
        // Give the conversion texture mip levels whenever the chain may need
        // them, so the processor generates them in place instead of copying.
        if let conversion, (conversion.mipmapLevelCount > 1) != snapshot.mipmappedTextures {
            setConversion(width: conversion.width, height: conversion.height, mipmapped: snapshot.mipmappedTextures)
        }
        chain = snapshot
        // A deck in a loop still hands its last frame to the deck reading it
        // while its knobs turn. The version keeps it from being reused here.
        if snapshot.steps.isEmpty {
            forgetFrameLocked()
            // Nothing runs on the alpha lane without steps.
            alphaLane = nil
        }
        processor.prepareHistory(for: snapshot)
        // A lane that draws nothing meanwhile, or reuses its result, still
        // sees a bypass: Feedback and Strobe restart with the deck's.
        alphaLane?.processor.prepareHistory(for: snapshot)
    }

    private func forgetFrameLocked() {
        alphaLane?.forget()
        loopSnapshot = nil
        loopSnapshotResult = nil
        // Master shows an empty deck every tick: flush once.
        guard result != nil || pixels != nil else { return }
        result = nil
        pixels = nil
        flushTexturesLocked()
    }

    /// An empty deck that goes on drawing: `forgetFrameLocked`, and what the effects kept of the
    /// picture.
    private func forgetPictureLocked() {
        forgetFrameLocked()
        processor.forgetHistory()
        alphaLane?.processor.forgetHistory()
    }

    /// Also when one file follows another, without an empty frame between them: a still or a
    /// paused video makes no texture after its first, which would let the cache drop those of the
    /// video before.
    private func flushTexturesLocked() {
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
    }

    /// Reserve the shared queue position *before* publishing any cache hit or
    /// miss. Even a reader committed first will run after its producer, and
    /// before later reuse of the processor's ping-pong or history textures.
    /// Callers must commit the buffer even if subsequent presentation fails,
    /// and whenever it is enqueued: drawing the decks a chain reads enqueues
    /// it even when no result comes back.
    static func encode(_ a: Frame?, _ b: Frame? = nil, at time: TimeInterval,
                       into buffer: MTLCommandBuffer) -> (Result?, Result?) {
        let (left, right, _) = encode(a, b, reading: 0, at: time, into: buffer)
        return (left, right)
    }

    /// Encodes an arbitrary set of deck frames together under one consistent lock order,
    /// also resolving any decks read by their effects or by Master's chain (`decks`).
    /// `preservingAlpha` (Master Layers) runs the chain of a picture that has
    /// alpha on it (`AlphaLane`), also with a black background, where pictures
    /// for readers stay opaque.
    /// `byMasterAt`: Master draws them, now; each deck drawn notes it
    /// (`noteDrawnByMaster`), the decks read included.
    static func encode(
        frames inputFrames: [Frame],
        reading decks: UInt64,
        at time: TimeInterval,
        into buffer: MTLCommandBuffer,
        preservingAlpha: Bool = false,
        byMasterAt master: CFTimeInterval? = nil
    ) -> ([ObjectIdentifier: Result], [Int: MTLTexture]) {
        var uniqueOutputs: [DeckFXOutput] = []
        var frameByID: [ObjectIdentifier: Frame] = [:]
        for frame in inputFrames {
            guard let output = frame.fxOutput else { continue }
            let id = ObjectIdentifier(output)
            if frameByID[id] == nil {
                uniqueOutputs.append(output)
                frameByID[id] = frame
            }
        }
        let reads = uniqueOutputs.reduce(decks) { $0 | $1.readDecks.load(ordering: .relaxed) }
        if reads != 0 {
            return encodeReading(uniqueOutputs, frames: frameByID, decks: decks, at: time, into: buffer,
                                 preservingAlpha: preservingAlpha, byMasterAt: master)
        }
        guard !uniqueOutputs.isEmpty else { return ([:], [:]) }
        let locked = uniqueOutputs.sorted { ObjectIdentifier($0) < ObjectIdentifier($1) }
        for output in locked { output.lock.lock() }
        for output in locked { output.applyPendingLocked(at: time) }
        if locked.contains(where: { $0.chain.sourceDecks != 0 }) {
            for output in locked.reversed() { output.lock.unlock() }
            return encodeReading(uniqueOutputs, frames: frameByID, decks: decks, at: time, into: buffer,
                                 preservingAlpha: preservingAlpha, byMasterAt: master)
        }
        defer { for output in locked.reversed() { output.lock.unlock() } }
        if let master { for output in uniqueOutputs { output.noteDrawnByMaster(at: master) } }
        var results: [ObjectIdentifier: Result] = [:]
        var used = false
        for output in uniqueOutputs {
            let id = ObjectIdentifier(output)
            guard let frame = frameByID[id] else { continue }
            let encoded = output.usesAlphaLaneLocked(for: frame, preservingAlpha: preservingAlpha)
                ? output.encodeAlphaLocked(frame, at: time, into: buffer)
                : output.encodeLocked(frame, at: time, into: buffer)
            if let res = encoded {
                results[id] = res
                used = true
            }
        }
        if used { buffer.enqueue() }
        return (results, [:])
    }

    /// Also returns the pictures of `decks` (bits, as `FXChain.sourceDecks`)
    /// by number, for Master's chain. Any of them leaves the buffer enqueued.
    /// `byMasterAt`: as for `encode(frames:)`.
    static func encode(_ a: Frame?, _ b: Frame?, reading decks: UInt64, at time: TimeInterval,
                       into buffer: MTLCommandBuffer,
                       byMasterAt master: CFTimeInterval? = nil) -> (Result?, Result?, [Int: MTLTexture]) {
        var first = a?.fxOutput
        var second = b?.fxOutput
        if first === second { second = nil }
        let reads = decks | (first?.readDecks.load(ordering: .relaxed) ?? 0)
            | (second?.readDecks.load(ordering: .relaxed) ?? 0)
        if reads != 0 {
            return encodeTwoReading(a, b, decks: decks, at: time, into: buffer, byMasterAt: master)
        }
        guard first != nil || second != nil else { return (nil, nil, [:]) }
        // Master reserves both decks together. Lock in the same order for A/B
        // and B/A, and only once if the same deck is routed to both sides.
        if let left = first, let right = second, ObjectIdentifier(left) > ObjectIdentifier(right) {
            swap(&first, &second)
        }
        first?.lock.lock()
        second?.lock.lock()
        first?.applyPendingLocked(at: time)
        second?.applyPendingLocked(at: time)
        // A value edit since the check may have started reading a deck.
        if (first?.chain.sourceDecks ?? 0) | (second?.chain.sourceDecks ?? 0) != 0 {
            second?.lock.unlock()
            first?.lock.unlock()
            return encodeTwoReading(a, b, decks: decks, at: time, into: buffer, byMasterAt: master)
        }
        defer {
            second?.lock.unlock()
            first?.lock.unlock()
        }
        if let master {
            first?.noteDrawnByMaster(at: master)
            second?.noteDrawnByMaster(at: master)
        }
        let left = a.flatMap { $0.fxOutput?.encodeLocked($0, at: time, into: buffer) }
        let right = a?.fxOutput === b?.fxOutput ? left
            : b.flatMap { $0.fxOutput?.encodeLocked($0, at: time, into: buffer) }
        if left != nil || right != nil { buffer.enqueue() }
        return (left, right, [:])
    }

    private static func encodeTwoReading(
        _ a: Frame?, _ b: Frame?, decks: UInt64, at time: TimeInterval, into buffer: MTLCommandBuffer,
        byMasterAt master: CFTimeInterval?
    ) -> (Result?, Result?, [Int: MTLTexture]) {
        var roots: [DeckFXOutput] = []
        var frames: [ObjectIdentifier: Frame] = [:]
        for frame in [a, b] {
            guard let frame, let output = frame.fxOutput, frames[ObjectIdentifier(output)] == nil else { continue }
            roots.append(output)
            frames[ObjectIdentifier(output)] = frame
        }
        let (results, pictures) = encodeReading(roots, frames: frames, decks: decks, at: time, into: buffer,
                                                byMasterAt: master)
        let left = a?.fxOutput.flatMap { results[ObjectIdentifier($0)] }
        let right = b?.fxOutput.flatMap { results[ObjectIdentifier($0)] }
        return (left, right, pictures)
    }

    /// The decks some chain reads are encoded too, under their locks, taken
    /// with the others in one order. Each deck is drawn once, after the decks
    /// it reads, so a reader sees their newest frames. A deck that reads
    /// itself reads its own input. In a loop (Deck 1 reads Deck 2, which
    /// reads Deck 1), the deck reached again gives the frame it last finished,
    /// one frame late, which the same buffer reads before overwriting it.
    /// A deck that no window or Master draws is drawn here for its readers.
    private static func encodeReading(
        _ initialRoots: [DeckFXOutput],
        frames initialFrames: [ObjectIdentifier: Frame],
        decks: UInt64,
        at time: TimeInterval,
        into buffer: MTLCommandBuffer,
        preservingAlpha: Bool = false,
        byMasterAt master: CFTimeInterval? = nil
    ) -> ([ObjectIdentifier: Result], [Int: MTLTexture]) {
        var outputs = initialRoots
        var frames = initialFrames
        var numbers: [Int: DeckFXOutput] = [:]
        var resolved: UInt64 = 0
        // A chain edited before the locks were taken may read a deck not
        // locked yet, or still read one its edit leaves. Then lock again with
        // it, a few times at most.
        var read = decks
        for attempt in 0..<4 {
            // Gather the decks read, and their frames, before taking any lock.
            var wanted = outputs.reduce(read) { $0 | $1.readDecks.load(ordering: .relaxed) }
            while wanted & ~resolved != 0 {
                let deck = (wanted & ~resolved).trailingZeroBitCount
                resolved |= 1 << UInt64(deck)
                guard let output = Self.deck(deck) else { continue }
                numbers[deck] = output
                guard frames[ObjectIdentifier(output)] == nil, !outputs.contains(where: { $0 === output }) else { continue }
                outputs.append(output)
                if let frame = output.frameSource?(time) { frames[ObjectIdentifier(output)] = frame }
                wanted |= output.readDecks.load(ordering: .relaxed)
            }
            let locked = outputs.sorted { ObjectIdentifier($0) < ObjectIdentifier($1) }
            for output in locked { output.lock.lock() }
            for output in locked { output.applyPendingLocked(at: time) }
            read = outputs.reduce(read) { $0 | $1.chain.sourceDecks }
            if read & ~resolved == 0 || attempt == 3 {
                defer { for output in locked.reversed() { output.lock.unlock() } }
                if let master { for output in outputs { output.noteDrawnByMaster(at: master) } }
                return encodeLocked(roots: initialRoots, frames: frames, numbers: numbers,
                                    decks: decks, at: time, into: buffer, preservingAlpha: preservingAlpha)
            }
            for output in locked.reversed() { output.lock.unlock() }
        }
        return ([:], [:])
    }

    private enum Progress {
        case drawing
        /// `forReaders` tells whether a deck without effects gave its picture.
        case drawn(Result?, forReaders: Bool)
    }

    private static func encodeLocked(
        roots: [DeckFXOutput],
        frames: [ObjectIdentifier: Frame],
        numbers: [Int: DeckFXOutput],
        decks: UInt64,
        at time: TimeInterval,
        into buffer: MTLCommandBuffer,
        preservingAlpha: Bool
    ) -> ([ObjectIdentifier: Result], [Int: MTLTexture]) {
        var progress: [ObjectIdentifier: Progress] = [:]
        /// Roots that Layers draws on their alpha lane.
        let laneRoots: Set<ObjectIdentifier> = Set(roots.compactMap { root in
            let id = ObjectIdentifier(root)
            guard let frame = frames[id], root.usesAlphaLaneLocked(for: frame, preservingAlpha: preservingAlpha) else {
                return nil
            }
            return id
        })
        /// Their lanes' results, once encoded.
        var laneResults: [ObjectIdentifier: Result?] = [:]
        /// Decks read in a loop while being drawn: their last finished
        /// frame was handed out, and the next frame reads the one drawn now.
        var loopedBack: Set<ObjectIdentifier> = []
        /// Subset of `loopedBack` read by a deck whose frame can use an alpha
        /// lane: only those need a pre-overwrite copy.
        var loopedBackForAlpha: Set<ObjectIdentifier> = []
        var used = false
        func sourcePictures(for output: DeckFXOutput) -> [Int: Result] {
            var pictures: [Int: Result] = [:]
            let readerCanUseAlpha = frames[ObjectIdentifier(output)].map {
                output.usesAlphaLaneLocked(for: $0, preservingAlpha: true)
            } ?? false
            // By identity: a deck closing meanwhile no longer has its number.
            for deck in bits(output.chain.sourceDecks) {
                if let source = numbers[deck], source !== output,
                   let picture = draw(source, forReaders: true, forAlphaReader: readerCanUseAlpha) {
                    pictures[deck] = picture
                }
            }
            return pictures
        }
        func loopSnapshots(for output: DeckFXOutput) -> [Int: Result] {
            var snapshots: [Int: Result] = [:]
            for deck in bits(output.chain.sourceDecks) {
                if let source = numbers[deck], source !== output, let snap = source.loopSnapshotResult {
                    snapshots[deck] = snap
                }
            }
            return snapshots
        }
        /// The lane reads the very pictures the opaque result was drawn
        /// with, so it is encoded right after it: a deck drawn later in this
        /// buffer may draw its next frame into the texture of a picture it
        /// handed out in a loop.
        func encodeLane(_ output: DeckFXOutput, _ frame: Frame, pictures: [Int: Result]) {
            let id = ObjectIdentifier(output)
            guard laneRoots.contains(id), laneResults[id] == nil else { return }
            let result = output.encodeAlphaLocked(frame, at: time, pictures: pictures,
                                                  loopSnapshots: loopSnapshots(for: output), into: buffer)
            laneResults[id] = .some(result)
            used = used || result != nil
        }
        func draw(_ output: DeckFXOutput, forReaders: Bool, forAlphaReader: Bool = false) -> Result? {
            let id = ObjectIdentifier(output)
            switch progress[id] {
            case .drawn(let result, let drawnForReaders) where result != nil || drawnForReaders || !forReaders:
                return result
            case .drawing:
                // Reached again in a loop: its last finished frame.
                loopedBack.insert(id)
                if forAlphaReader { loopedBackForAlpha.insert(id) }
                used = used || output.result != nil
                return output.result
            default: break
            }
            // An empty deck that draws nothing reads nothing, and leaves no
            // frame for a loop to read: the picture it had before it emptied
            // is gone.
            guard let frame = frames[id], frame.hasPicture || output.drawsCanvasLocked else {
                output.forgetFrameLocked()
                progress[id] = .drawn(nil, forReaders: true)
                return nil
            }
            progress[id] = .drawing
            let pictures = sourcePictures(for: output)
            let result = output.encodeLocked(frame, at: time, pictures: pictures, forReaders: forReaders,
                                             savePreviousForLoop: loopedBackForAlpha.contains(id), into: buffer)
            progress[id] = .drawn(result, forReaders: forReaders)
            used = used || result != nil
            encodeLane(output, frame, pictures: pictures)
            return result
        }
        var results: [ObjectIdentifier: Result] = [:]
        for root in roots {
            let id = ObjectIdentifier(root)
            if laneRoots.contains(id), let frame = frames[id] {
                // Its readers, drawn through `draw`, still get the opaque
                // picture, and the lane reads the same frames of other decks
                // as that picture. Drawn already, its lane was encoded with
                // it. Otherwise the decks it reads are found with this deck
                // marked as being drawn, so a loop back to it reads its last
                // finished frame, as it would from its opaque picture.
                if laneResults[id] == nil {
                    progress[id] = .drawing
                    let pictures = sourcePictures(for: root)
                    if loopedBack.contains(id) {
                        // The loop reads this deck's opaque picture next
                        // frame, whether or not anything else draws it now.
                        // Encoded after the decks that read its last one.
                        let opaque = root.encodeLocked(frame, at: time, pictures: pictures, forReaders: true,
                                                       savePreviousForLoop: loopedBackForAlpha.contains(id),
                                                       into: buffer)
                        progress[id] = .drawn(opaque, forReaders: true)
                        used = used || opaque != nil
                    } else {
                        progress[id] = nil
                    }
                    encodeLane(root, frame, pictures: pictures)
                }
                if let res = laneResults[id] ?? nil { results[id] = res }
                continue
            }
            if let res = draw(root, forReaders: false) {
                results[id] = res
            }
        }
        var pictures: [Int: MTLTexture] = [:]
        for deck in bits(decks) {
            if let source = numbers[deck], let picture = draw(source, forReaders: true) {
                pictures[deck] = picture.texture
            }
        }
        if used { buffer.enqueue() }
        return (results, pictures)
    }

    private static func bits(_ set: UInt64) -> [Int] {
        (0..<64).filter { set & (1 << UInt64($0)) != 0 }
    }

    private func encodeLocked(_ frame: Frame, at time: TimeInterval, pictures: [Int: Result] = [:],
                              forReaders: Bool = false, savePreviousForLoop: Bool = false,
                              into buffer: MTLCommandBuffer) -> Result? {
        // Callers applied the pending edit before reading the decks the chain
        // reads. One arriving since waits for the next frame, with its decks.
        if let alphaLane, time - alphaLane.lastUsed > FXProcessor.idleRelease { self.alphaLane = nil }
        let isCanvas = !frame.hasPicture
        if chain.steps.isEmpty || (isCanvas && !drawsCanvasLocked), let next = turn.next?.chain {
            prepareLocked(next, for: frame, at: time)
        }
        guard !isCanvas || drawsCanvasLocked else {
            forgetFrameLocked()
            return nil
        }
        // Readers get the plain picture of a deck without effects.
        guard !chain.steps.isEmpty || forReaders, chain.steps.isEmpty || processor.isReady else { return nil }
        // Each view brings the frame due when it shows (`copyDeckFrame`), at
        // `time`, so views on displays of different phases or refresh rates
        // take turns. The deck's own view draws for Master's time while
        // Master draws the deck (`DeckFrameOutput.ownViewLead`). Effects that
        // keep earlier frames must get them in playback order: a view asking
        // for an earlier time than the last result gets that newer result
        // instead of drawing its older frame after it. It can show that frame
        // early, by up to how much further ahead the other view asks (8.3 ms
        // for a 60 Hz output beside a 120 Hz deck screen). Other chains draw
        // each view its own frame.
        if isCanvas != showsCanvas {
            showsCanvas = isCanvas
            // The picture is gone at once, from trails and echoes too.
            if isCanvas { forgetPictureLocked() }
        }
        let limit = isCanvas ? coverSize.load(ordering: .relaxed) : chain.magnifies ? 0 : sizeLimit
        let keepsAlpha = keepsSourceAlpha.load(ordering: .relaxed) && frame.carriesAlpha
        if let result, time < lastTime, chain.keepsHistory,
           resultVersion == chain.version, limit == resultLimit {
            return reuseLocked(result, at: time)
        }
        let state = frame.renderState
        let still = state.isStillImage ? frame.sourceID : nil
        let syphon = frame.syphonTexture == nil ? nil : frame.syphonFrameID
        let sameTick = isSameTickLocked(time, as: lastTime)
        let pictureKeys = pictures.mapValues {
            PictureKey(texture: ObjectIdentifier($0.texture), revision: $0.revision)
        }
        let pages = pagesLocked(for: frame, limit: limit)
        let pageKeys = pages.mapValues(\.revision)
        let sameFrame = syphon == syphonFrameID && still == stillID && limit == resultLimit
            && keepsAlpha == resultKeepsAlpha
            && (syphon != nil || still != nil || pixels === frame.pixelBuffer)
        // Effects see the upright source. The deck and Master canvases apply
        // the still transform afterwards and key their caches on it, so a
        // rotating still reuses a static chain's result. Within one tick every
        // display link gets the same result, even for a chain that moves or
        // when decks reading each other hand it newer pictures: the loop
        // steps once a tick, not once per window.
        if let result, resultVersion == chain.version, sameFrame,
           sameTick || (pictureKeys == self.pictureKeys && pageKeys == self.pageKeys && !chain.isAnimated
                        && !processor.isAwaitingText) {
            return reuseLocked(result, at: time)
        }

        let input: MTLTexture
        if let texture = frame.syphonTexture {
            guard let upright = convert(texture, flipped: true, keepsAlpha: keepsAlpha, limit: limit,
                                        at: time, into: buffer) else { return nil }
            input = upright
        } else if let pixels = frame.pixelBuffer {
            if YUVPlanes.canHold(pixels) {
                guard let planes = renderer.yuvPlanes(from: pixels, cache: textureCache),
                      let bgra = convert(planes.y, planes: planes, keepsAlpha: keepsAlpha, limit: limit,
                                         at: time, into: buffer) else { return nil }
                input = bgra
            } else {
                guard let bgra = keepsAlpha ? renderer.texture(from: pixels, cache: textureCache)
                    : renderer.opaqueTexture(from: pixels, cache: textureCache) else { return nil }
                let size = Self.inputSize(width: bgra.width, height: bgra.height, limit: limit)
                if size == (bgra.width, bgra.height) {
                    input = bgra
                } else {
                    guard let smaller = convert(bgra, keepsAlpha: keepsAlpha, limit: limit,
                                                at: time, into: buffer) else { return nil }
                    input = smaller
                }
            }
        } else {
            guard let canvas = clearCanvas(limit, at: time, into: buffer) else { return nil }
            input = canvas
        }
        // After an idle release, the effects' textures are made on other
        // threads, and the deck shows its frames plain until they are ready.
        // Readers keep getting its plain picture, as they did while the
        // chain had no steps, unless the conversion is being made too.
        // Nothing is kept for reuse.
        guard processor.prepareTextures(width: input.width, height: input.height, chain: chain) else {
            guard forReaders else { return nil }
            revision &+= 1
            return Result(texture: input, revision: revision, producesAlpha: isCanvas)
        }

        if savePreviousForLoop, let previous = result {
            saveLoopSnapshotLocked(previous, at: time, into: buffer)
        }
        let own = number.load(ordering: .relaxed)
        let texture = processor.process(input: input, chain: chain, targetTimestamp: time, commandBuffer: buffer,
                                        sources: pictures.mapValues(\.texture), ownDeck: own == 0 ? nil : own, pages: pages)
        revision &+= 1
        result = Result(texture: texture, revision: revision, producesAlpha: isCanvas || processor.producedAlpha)
        resultVersion = chain.version
        resultLimit = limit
        resultKeepsAlpha = keepsAlpha
        pixels = frame.pixelBuffer
        if frame.sourceID?.loadID != loadID {
            loadID = frame.sourceID?.loadID
            flushTexturesLocked()
        }
        syphonFrameID = syphon
        stillID = still
        self.pictureKeys = pictureKeys
        self.pageKeys = pageKeys
        lastTime = time
        // When another display link steps a deck that reads other decks while
        // Layers is already using its alpha lane, step the lane with the same
        // pictures before any cyclic partner overwrites its previous-frame
        // texture in this buffer. `touchLastUsed: false` leaves idle release
        // driven solely by Layers' own requests.
        if let alphaLane, time - alphaLane.lastUsed <= Self.alphaLaneSyncWindow,
           chain.sourceDecks != 0, usesAlphaLaneLocked(for: frame, preservingAlpha: true) {
            _ = encodeAlphaLocked(frame, at: time, pictures: pictures,
                                  touchLastUsed: false, forceStep: true, into: buffer)
        }
        return result
    }

    /// The pictures of the pages the chain shows on this frame. Asking for them also keeps the pages drawing.
    private func pagesLocked(for frame: Frame, limit: UInt64) -> [UUID: FXPagePicture] {
        guard chain.showsPages else { return [:] }
        let size: (width: Int, height: Int)
        if let texture = frame.syphonTexture {
            size = Self.inputSize(width: texture.width, height: texture.height, limit: limit)
        } else if let pixels = frame.pixelBuffer {
            size = Self.inputSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels), limit: limit)
        } else {
            size = Self.canvasSize(limit)
        }
        return pageStore.pictures(for: chain, width: size.width, height: size.height, device: renderer.device)
    }

    /// Makes what an idle release took again for `next`, which waits for a beat to take over
    /// from no effects at all, or from none that an empty deck draws, so that they start on it.
    private func prepareLocked(_ next: FXChain, for frame: Frame, at time: TimeInterval) {
        guard !next.steps.isEmpty else { return }
        let source: (width: Int, height: Int)
        var converts = true
        if let texture = frame.syphonTexture {
            source = (texture.width, texture.height)
        } else if let pixels = frame.pixelBuffer {
            source = (CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
            converts = YUVPlanes.canHold(pixels)
        } else {
            guard next.drawsAlone else { return }
            source = Self.canvasSize(coverSize.load(ordering: .relaxed))
            guard source.width > 0, source.height > 0 else { return }
        }
        let size = Self.inputSize(width: source.width, height: source.height,
                                  limit: next.magnifies || !frame.hasPicture ? 0 : sizeLimit)
        processor.prepareTextures(forNext: next, width: size.width, height: size.height, at: time)
        guard conversionReleased, converts || size != source else { return }
        conversionUsed = max(conversionUsed, time)
        _ = takePreparedConversion(width: size.width, height: size.height, mipmapped: next.mipmappedTextures)
    }

    private func usesAlphaLaneLocked(for frame: Frame, preservingAlpha: Bool) -> Bool {
        preservingAlpha && !chain.steps.isEmpty && !keepsSourceAlpha.load(ordering: .relaxed) && frame.carriesAlpha
    }

    /// Copies `previous` before `processor.process` overwrites its texture so
    /// a newly created alpha lane in the same tick can still read that exact frame.
    private func saveLoopSnapshotLocked(_ previous: Result, at time: TimeInterval, into buffer: MTLCommandBuffer) {
        let src = previous.texture
        let needsAlloc = loopSnapshot == nil
            || loopSnapshot?.width != src.width
            || loopSnapshot?.height != src.height
            || loopSnapshot?.pixelFormat != src.pixelFormat
            || loopSnapshot?.mipmapLevelCount != src.mipmapLevelCount
        if needsAlloc {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: src.pixelFormat,
                width: src.width,
                height: src.height,
                mipmapped: src.mipmapLevelCount > 1
            )
            desc.storageMode = .private
            desc.usage = [.shaderRead]
            loopSnapshot = renderer.device.makeTexture(descriptor: desc)
            if loopSnapshot == nil { loopSnapshotResult = nil }
        }
        guard let dst = loopSnapshot, let blit = buffer.makeBlitCommandEncoder() else { return }
        for level in 0..<src.mipmapLevelCount {
            let w = max(1, src.width >> level)
            let h = max(1, src.height >> level)
            blit.copy(from: src, sourceSlice: 0, sourceLevel: level, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: w, height: h, depth: 1),
                      to: dst, destinationSlice: 0, destinationLevel: level, destinationOrigin: MTLOrigin())
        }
        blit.endEncoding()
        loopSnapshotResult = Result(texture: dst, revision: previous.revision, producesAlpha: previous.producesAlpha)
        loopSnapshotTime = max(loopSnapshotTime, time)
        scheduleReleaseLocked(after: FXProcessor.idleRelease)
    }

    /// `encodeLocked` for Master Layers on the alpha lane: the same reuse
    /// rules, on the source with its alpha instead of the opaque input.
    /// Revisions come from the deck's one counter, so a lane's result never
    /// shares a revision with an opaque one in a still's canvas key.
    private func encodeAlphaLocked(_ frame: Frame, at time: TimeInterval, pictures: [Int: Result] = [:],
                                   loopSnapshots: [Int: Result] = [:],
                                   touchLastUsed: Bool = true, forceStep: Bool = false,
                                   into buffer: MTLCommandBuffer) -> Result? {
        guard frame.pixelBuffer != nil || frame.syphonTexture != nil else { return nil }
        guard !chain.steps.isEmpty, processor.isReady else { return nil }
        showsCanvas = false
        let lane: AlphaLane
        if let alphaLane {
            lane = alphaLane
        } else {
            lane = AlphaLane(loader: pipelineLoader, sharingClocksWith: processor, at: time)
            alphaLane = lane
        }
        if touchLastUsed {
            lane.lastUsed = max(lane.lastUsed, time)
            // Layers may stop drawing it at any time, with the chain kept.
            scheduleReleaseLocked(after: FXProcessor.idleRelease)
        }
        let limit = chain.magnifies ? 0 : sizeLimit
        // Never feed an earlier timestamp into a stateful history chain, even
        // when another display link steps the opaque pass (`forceStep`) right
        // after a parameter edit bumped `chain.version`.
        if let result = lane.result, time < lane.lastHistoryTime, chain.keepsHistory,
           forceStep || (lane.resultVersion == chain.version && limit == lane.resultLimit) {
            lane.processor.noteActive(at: time)
            return result
        }
        let still = frame.renderState.isStillImage ? frame.sourceID : nil
        let syphon = frame.syphonTexture == nil ? nil : frame.syphonFrameID
        let sameTick = isSameTickLocked(time, as: lane.lastTime)
        let syncedWithOpaqueTick = !forceStep && result != nil && resultVersion == chain.version
            && isSameTickLocked(time, as: lastTime)
        let effectivePictures: [Int: Result]
        if syncedWithOpaqueTick {
            // Match the exact source revisions the opaque pass used this tick:
            // omit decks absent then (e.g. loop frame 0) and substitute a
            // saved pre-overwrite loop snapshot when the deck already stepped.
            var matched: [Int: Result] = [:]
            for (deck, key) in self.pictureKeys {
                if let pic = pictures[deck], pic.revision == key.revision {
                    matched[deck] = pic
                } else if let snap = loopSnapshots[deck], snap.revision == key.revision {
                    matched[deck] = snap
                } else if let pic = pictures[deck] {
                    matched[deck] = pic
                }
            }
            effectivePictures = matched
        } else {
            effectivePictures = pictures
        }
        let pictureKeys = effectivePictures.mapValues {
            PictureKey(texture: ObjectIdentifier($0.texture), revision: $0.revision)
        }
        let pages = pagesLocked(for: frame, limit: limit)
        let pageKeys = pages.mapValues(\.revision)
        let sameFrame = syphon == lane.syphonFrameID && still == lane.stillID && limit == lane.resultLimit
            && (syphon != nil || still != nil || lane.pixels === frame.pixelBuffer)
        if !forceStep, let result = lane.result, lane.resultVersion == chain.version, sameFrame,
           sameTick || (pictureKeys == lane.pictureKeys && pageKeys == lane.pageKeys && !chain.isAnimated
                        && !lane.processor.isAwaitingText) {
            lane.processor.noteActive(at: time)
            return result
        }

        let input: MTLTexture
        if let texture = frame.syphonTexture {
            guard let upright = convertKeepingAlpha(texture, flipped: true, limit: limit, lane: lane,
                                                    into: buffer) else { return nil }
            input = upright
        } else if let pixels = frame.pixelBuffer, YUVPlanes.canHold(pixels) {
            guard let planes = renderer.yuvPlanes(from: pixels, cache: textureCache),
                  let bgra = convertKeepingAlpha(planes.y, planes: planes, flipped: false, limit: limit, lane: lane,
                                                 into: buffer) else { return nil }
            input = bgra
        } else if let pixels = frame.pixelBuffer, let bgra = renderer.texture(from: pixels, cache: textureCache) {
            let size = Self.inputSize(width: bgra.width, height: bgra.height, limit: limit)
            if size == (bgra.width, bgra.height) {
                input = bgra
            } else {
                guard let smaller = convertKeepingAlpha(bgra, flipped: false, limit: limit, lane: lane,
                                                        into: buffer) else { return nil }
                input = smaller
            }
        } else {
            return nil
        }
        // The lane's processor is never idle-released, so this only fails
        // with the pipelines.
        guard lane.processor.prepareTextures(width: input.width, height: input.height, chain: chain) else {
            return nil
        }
        let own = number.load(ordering: .relaxed)
        let texture = lane.processor.process(input: input, chain: chain, targetTimestamp: time, commandBuffer: buffer,
                                             sources: effectivePictures.mapValues(\.texture), ownDeck: own == 0 ? nil : own,
                                             pages: pages)
        revision &+= 1
        let result = Result(texture: texture, revision: revision, producesAlpha: lane.processor.producedAlpha)
        lane.result = result
        lane.resultVersion = chain.version
        lane.resultLimit = limit
        lane.pixels = frame.pixelBuffer
        if frame.sourceID?.loadID != lane.loadID {
            lane.loadID = frame.sourceID?.loadID
            // With the deck's window covered only Layers draws it: the opaque
            // result is still the file's before.
            if loadID != lane.loadID {
                loadID = lane.loadID
                self.result = nil
                pixels = nil
            }
            flushTexturesLocked()
        }
        lane.syphonFrameID = syphon
        lane.stillID = still
        lane.pictureKeys = pictureKeys
        lane.pageKeys = pageKeys
        lane.lastHistoryTime = max(lane.lastHistoryTime, time)
        lane.lastTime = syncedWithOpaqueTick ? min(time, lastTime) : time
        return result
    }

    /// `convert` for the alpha lane: the same flip and shrink, keeping alpha.
    private func convertKeepingAlpha(_ source: MTLTexture, planes: YUVPlanes? = nil, flipped: Bool, limit: UInt64,
                                     lane: AlphaLane, into buffer: MTLCommandBuffer) -> MTLTexture? {
        let (width, height) = Self.inputSize(width: source.width, height: source.height, limit: limit)
        let mipmapped = chain.mipmappedTextures
        if lane.conversion?.width != width || lane.conversion?.height != height
            || (lane.conversion.map { $0.mipmapLevelCount > 1 } ?? false) != (mipmapped && max(width, height) > 1) {
            lane.conversion = renderer.device.makeTexture(
                descriptor: Self.conversionDescriptor(width: width, height: height, mipmapped: mipmapped)
            )
            lane.conversionPass.colorAttachments[0].texture = lane.conversion
        }
        guard let conversion = lane.conversion,
              let encoder = buffer.makeRenderCommandEncoder(descriptor: lane.conversionPass) else { return nil }
        encodeConversion(of: source, planes: planes, flipped: flipped, keepsAlpha: true,
                         size: CGSize(width: width, height: height), encoder: encoder)
        return conversion
    }

    /// A paused clip or a still reuses its result for as long as it shows,
    /// so the textures that made it count as used, or an idle release would
    /// take them from under it.
    private func reuseLocked(_ result: Result, at time: TimeInterval) -> Result {
        if !chain.steps.isEmpty { processor.noteActive(at: time) }
        // Without steps, the result is the input, converted or not.
        if result.texture === conversion { conversionUsed = max(conversionUsed, time) }
        return result
    }

    /// YUV and upside-down Syphon frames need a normalization pass, and so
    /// does a BGRA frame larger than the limit. The pass also shrinks to it.
    private func convert(_ source: MTLTexture, planes: YUVPlanes? = nil, flipped: Bool = false, keepsAlpha: Bool,
                         limit: UInt64, at time: TimeInterval, into buffer: MTLCommandBuffer) -> MTLTexture? {
        let (width, height) = Self.inputSize(width: source.width, height: source.height, limit: limit)
        guard makeConversion(width: width, height: height, at: time), let conversion,
              let encoder = conversionEncoder(clearing: keepsAlpha, into: buffer) else { return nil }
        encodeConversion(of: source, planes: planes, flipped: flipped, keepsAlpha: keepsAlpha,
                         size: CGSize(width: width, height: height), encoder: encoder)
        return conversion
    }

    /// Fill: a rounded size can differ from the source aspect by a fraction of a texel, and the pass
    /// may leave uncovered texels undefined.
    private func encodeConversion(of source: MTLTexture, planes: YUVPlanes?, flipped: Bool, keepsAlpha: Bool,
                                  size: CGSize, encoder: MTLRenderCommandEncoder) {
        let blending: MetalRenderer.PictureBlending = keepsAlpha ? .replace : .opaque
        if let planes {
            renderer.encodeYUVRender(encoder: encoder, planes: planes, viewSize: size,
                                     contentMode: .fill, blending: blending)
        } else {
            renderer.encodeRender(encoder: encoder, texture: source, viewSize: size, flipped: flipped,
                                  contentMode: .fill, blending: blending)
        }
        encoder.endEncoding()
    }

    /// An empty deck's input: `conversion`, transparent.
    private func clearCanvas(_ cover: UInt64, at time: TimeInterval, into buffer: MTLCommandBuffer) -> MTLTexture? {
        let (width, height) = Self.canvasSize(cover)
        guard makeConversion(width: width, height: height, at: time), let conversion,
              let encoder = conversionEncoder(clearing: true, into: buffer) else { return nil }
        encoder.endEncoding()
        return conversion
    }

    private func conversionEncoder(clearing: Bool, into buffer: MTLCommandBuffer) -> MTLRenderCommandEncoder? {
        conversionPass.colorAttachments[0].loadAction = clearing ? .clear : .dontCare
        return buffer.makeRenderCommandEncoder(descriptor: conversionPass)
    }

    /// Makes `conversion` this size. False while it is not ready.
    private func makeConversion(width: Int, height: Int, at time: TimeInterval) -> Bool {
        conversionUsed = max(conversionUsed, time)
        // Kept for decks that read this one, it is released once they stop.
        if chain.steps.isEmpty { scheduleReleaseLocked(after: FXProcessor.idleRelease) }
        if conversion?.width != width || conversion?.height != height {
            if conversionReleased {
                // The effects' textures, for an input of this size, are made
                // alongside. Until they are ready the deck and its readers
                // get no picture, which only happens after 30 s unused: the
                // read comes in 1–4 frames late, like an effect added back.
                processor.prepareTextures(width: width, height: height, chain: chain)
                guard takePreparedConversion(width: width, height: height, mipmapped: chain.mipmappedTextures) else {
                    return false
                }
            } else {
                setConversion(width: width, height: height, mipmapped: chain.mipmappedTextures)
            }
        }
        return conversion != nil
    }

    private static func conversionDescriptor(width: Int, height: Int, mipmapped: Bool) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: mipmapped
        )
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .renderTarget]
        return descriptor
    }

    private func setConversion(width: Int, height: Int, mipmapped: Bool) {
        conversion = renderer.device.makeTexture(
            descriptor: Self.conversionDescriptor(width: width, height: height, mipmapped: mipmapped)
        )
        conversionPass.colorAttachments[0].texture = conversion
    }

    /// After a release, starts making the conversion texture off the render
    /// thread, and takes it once it is ready. True when `conversion` is set.
    private func takePreparedConversion(width: Int, height: Int, mipmapped: Bool) -> Bool {
        let size = ConversionSize(width: width, height: height, mipmapped: mipmapped)
        guard let prepared = preparedConversion, prepared.size == size else {
            let descriptor = Self.conversionDescriptor(width: width, height: height, mipmapped: size.mipmapped)
            preparedConversion = (size, FXTexturePreparation([descriptor], device: renderer.device, group: preparations))
            return false
        }
        switch prepared.texture.state {
        case .preparing:
            return false
        case .failed:
            setConversion(width: width, height: height, mipmapped: size.mipmapped)
        case .ready(let textures):
            conversion = textures[0]
            conversionPass.colorAttachments[0].texture = conversion
        }
        preparedConversion = nil
        conversionReleased = false
        return true
    }

    #if VJDECK_TESTING
    var conversionLevels: Int { conversion?.mipmapLevelCount ?? 0 }
    var fxCopyCount: Int { processor.copyCount }
    var fxMipmapCount: Int { processor.mipmapCount }
    #endif
}
