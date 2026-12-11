import AppKit
import Metal
import QuartzCore

// MARK: - Metal-backed waveform (renders on a display-link queue)

// Must match WaveformUniforms in MetalShaders.metal. Positions are in drawable
// pixels from the left edge, so the shader never works in track-sized numbers.
private struct WaveformUniforms {
    var viewWidth: Float
    var viewHeight: Float
    var barCount: Int32    // bars in the sample buffer
    var originX: Float     // left edge of the buffer's first bar
    var barWidth: Float
    var gap: Float
    var hasBands: Int32
    var markerCount: Int32
    var playheadX: Float
    var cueX: Float        // -WaveformMetalDriver.offscreen when there is no cue
    var rangeStartX: Float // ±offscreen when the range has no edge there
    var rangeEndX: Float
}

/// The scrolling waveform: a Metal layer drawn on a display-link queue, off the main thread.
final class WaveformMetalView: NSView {
    private let layerView = MetalLayerView(frame: .zero)
    private let driver = WaveformMetalDriver()

    init(renderer: MetalRenderer, player: PlayerViewModel) {
        super.init(frame: .zero)
        layerView.metalLayer.device = renderer.device
        layerView.metalLayer.pixelFormat = .bgra8Unorm
        layerView.metalLayer.framebufferOnly = false
        layerView.autoresizingMask = [.width, .height]
        addSubview(layerView)
        driver.renderer = renderer
        driver.playerViewModel = player
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isOpaque: Bool { true }

    /// `duration` is the audio the samples span, which can differ from the media's.
    func update(samples: [Float], bands: [FrequencyBand], duration: Double, visibleSamples: Int) {
        driver.updateSamples(samples, bands: bands, duration: duration, visibleSampleCount: visibleSamples)
    }

    /// The tempo the last frame was drawn at: it spans `visibleSamples × tempoScale` bars.
    var tempoScale: Double { driver.drawnTempo }

    /// Draws while in a window; stops the display link when taken out.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            layerView.frame = bounds
            driver.stop()
            driver.start(view: layerView)
        } else {
            driver.stop()
        }
    }

    // Clicks belong to the strip around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class WaveformMetalDriver {
    var renderer: MetalRenderer?
    var playerViewModel: PlayerViewModel?
    private var displayLink: AppDisplayLinkDriver?
    private weak var metalLayer: CAMetalLayer?
    private var invalidated = false
    private let invalidationLock = NSLock()

    private let lock = NSLock()
    private var samples: [Float] = []
    private var bands: [FrequencyBand] = []
    private var samplesDuration: Double = 0
    private var visibleSampleCount: Int = 200
    private var lastDrawnTempo: Double = 1

    /// The waveform is drawn on the time the audio plays in at the deck's
    /// sustained rate (its fader or Auto Sync): `visibleSampleCount` bars span
    /// the width at 1x, `tempo ×` that many at another rate. The scroll speed
    /// stays the same at any such rate, the beats sit as far apart as they
    /// are heard, and changing it stretches the waveform around the playhead.
    /// A nudge is a moment's push to line beats up: the waveform keeps its
    /// scale and moves faster or slower.
    private static let tempoRange: ClosedRange<Double> = 0.25...4
    /// How quickly the drawn tempo follows the heard one, so a sudden rate
    /// change stretches the waveform over a moment instead of in one frame.
    private static let tempoSmoothingTime: Double = 0.06
    // Render queue only.
    private var smoothedTempo: Double = 0
    private var smoothedTempoTime: CFTimeInterval = 0

    var drawnTempo: Double {
        lock.lock()
        defer { lock.unlock() }
        return lastDrawnTempo
    }

    // 60Hz render throttle
    private var throttle = DisplayLinkFrameThrottle()
    private let frameInterval: CFTimeInterval = 1.0 / 60.0

    // Metal waveform pipeline
    private struct WaveformFrameBuffers {
        let samples: MTLBuffer
        let bands: MTLBuffer
        let uniforms: MTLBuffer
        let markers: MTLBuffer
        // Eight float4 entries: RGB color and pixel x (-WaveformMetalDriver.offscreen when unset).
        let hotCues: MTLBuffer
    }

    private var waveformPipeline: MTLRenderPipelineState?
    private var frameBuffers: [WaveformFrameBuffers] = []
    private var frameBufferIndex = 0
    private static let maxFramesInFlight = 3
    private let inFlightSemaphore = DispatchSemaphore(value: WaveformMetalDriver.maxFramesInFlight)
    private let maxVisibleSamples = 1024
    /// The bars of the widest zoom at the fastest tempo, plus the partly
    /// shown ones at the edges.
    private var maxBufferedBars: Int { Int(Double(maxVisibleSamples) * Self.tempoRange.upperBound) + 3 }
    private let maxMarkers = 16
    /// A pixel position the shader draws nothing at.
    static let offscreen: Float = 1e9

    func updateSamples(_ newSamples: [Float], bands newBands: [FrequencyBand],
                       duration: Double, visibleSampleCount: Int) {
        lock.lock()
        self.samples = newSamples
        self.bands = newBands
        self.samplesDuration = duration
        self.visibleSampleCount = visibleSampleCount
        lock.unlock()
    }

    @MainActor
    func start(view: MetalLayerView) {
        metalLayer = view.metalLayer
        setInvalidated(false)

        let driver = AppDisplayLinkDriver(
            label: "com.bada.VJDeck.waveform-display-link",
            frameCallback: { [weak self] targetTime in
                self?.render(targetTime: targetTime)
            }
        )
        displayLink = driver
        driver.start(for: view)
    }

    func stop() {
        setInvalidated(true)
        let driver = displayLink
        displayLink = nil
        driver?.stop()
    }

    private func setInvalidated(_ value: Bool) {
        invalidationLock.lock()
        invalidated = value
        invalidationLock.unlock()
    }

    private func isInvalidated() -> Bool {
        invalidationLock.lock()
        let value = invalidated
        invalidationLock.unlock()
        return value
    }

    private func render(targetTime: CFTimeInterval) {
        let now = CACurrentMediaTime()
        guard throttle.shouldRender(at: now, interval: frameInterval) else { return }
        autoreleasepool {
        guard !isInvalidated(), let layer = metalLayer, let renderer = renderer else { return }
        let size = layer.drawableSize
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0 else { return }

        // Lazy pipeline setup
        if waveformPipeline == nil { setupPipeline(device: renderer.device) }
        guard let pipeline = waveformPipeline, !frameBuffers.isEmpty else {
            if let drawable = layer.nextDrawable() {
                renderer.clearDrawable(drawable)
            }
            return
        }

        let semaphore = inFlightSemaphore
        guard semaphore.wait(timeout: .now()) == .success else { return }
        var submittedCommandBuffer = false
        defer {
            if !submittedCommandBuffer {
                semaphore.signal()
            }
        }

        guard let drawable = layer.nextDrawable() else { return }
        let bufferIndex = frameBufferIndex
        let buffers = frameBuffers[bufferIndex]

        lock.lock()
        let curSamples = samples
        let curBands = bands
        let curSamplesDuration = samplesDuration
        let curVisibleSampleCount = visibleSampleCount
        lock.unlock()

        let renderSnapshot = playerViewModel?.renderSnapshot()
        let mediaDuration = renderSnapshot.map { $0.duration.isFinite ? $0.duration : 0 } ?? 0
        // Where the playhead is when this frame appears, in seconds. Local
        // audio moves between its callbacks; a linked web video has no audio
        // engine and follows the deck's clock.
        let playheadSeconds: Double
        let heardTempo: Double
        let deckTempo = renderSnapshot?.tempo ?? 1
        if let state = playerViewModel?.playerService.audioDisplayState(at: targetTime, deckTempo: deckTempo) {
            playheadSeconds = state.seconds
            heardTempo = state.tempo
        } else {
            playheadSeconds = (renderSnapshot?.normalizedPosition ?? 0) * mediaDuration
            heardTempo = deckTempo
        }
        let tempo = smoothTempo(toward: heardTempo, at: targetTime)
        let curMarkers = renderSnapshot?.markers ?? []
        let curHotCues = renderSnapshot?.hotCues ?? []
        let curCuePointRaw: Double = renderSnapshot?.cuePoint ?? -1
        let curRange = renderSnapshot?.playbackRange

        // Bars are laid out in sample (bar) units: bar i covers seconds
        // [i, i + 1) / barsPerSecond, and the playhead sits at `centerBar`,
        // a fractional bar, so the waveform moves by sub-pixel amounts.
        let visSamples = min(curVisibleSampleCount, maxVisibleSamples)
        let visibleBars = Double(visSamples) * tempo
        let sampleCount = curSamples.count
        let halfVisible = Int((visibleBars / 2).rounded(.up))
        let spanSeconds = curSamplesDuration > 0 ? curSamplesDuration : mediaDuration
        let barsPerSecond = spanSeconds > 0 ? Double(sampleCount) / spanSeconds : 0
        // A web tab can report a live stream's duration as infinite.
        let centerBar = playheadSeconds.isFinite ? playheadSeconds * barsPerSecond : 0
        let firstBar = Int(centerBar.rounded(.down)) - halfVisible - 1
        let barCount = min(2 * halfVisible + 3, maxBufferedBars)
        let barWidth = Double(w) / visibleBars
        let playheadX = Double(w) / 2
        // The 1 px gap between bars fades in from 2 to 3 px wide bars, so a
        // tempo moving the width across them does not switch it every frame.
        let gap = Float(min(max(barWidth - 2, 0), 1))
        let hasBands = curBands.count == sampleCount
        // Pixel x of a time in seconds, or of a position normalized to the media.
        func pixelX(seconds: Double) -> Float {
            Float(playheadX + (seconds * barsPerSecond - centerBar) * barWidth)
        }
        func pixelX(normalized: Double) -> Float {
            pixelX(seconds: normalized * mediaDuration)
        }

        // Fill sample buffer (visible portion only)
        let sPtr = buffers.samples.contents().bindMemory(to: Float.self, capacity: barCount)
        for i in 0..<barCount {
            let si = firstBar + i
            sPtr[i] = (si >= 0 && si < sampleCount) ? curSamples[si] : 0
        }

        // Fill band buffer
        if hasBands {
            let bPtr = buffers.bands.contents().assumingMemoryBound(to: Float.self)
            for i in 0..<barCount {
                let si = firstBar + i
                if si >= 0 && si < sampleCount {
                    bPtr[i * 3] = curBands[si].low
                    bPtr[i * 3 + 1] = curBands[si].mid
                    bPtr[i * 3 + 2] = curBands[si].high
                } else {
                    bPtr[i * 3] = 0; bPtr[i * 3 + 1] = 0; bPtr[i * 3 + 2] = 0
                }
            }
        }

        // Markers, cues and range edges are stored as positions in the media;
        // they are drawn on the same time axis as the bars.
        let canPlaceMarks = mediaDuration > 0 && barsPerSecond > 0
        let markerCount = canPlaceMarks ? min(curMarkers.count, maxMarkers) : 0
        if markerCount > 0 {
            let mPtr = buffers.markers.contents().bindMemory(to: Float.self, capacity: markerCount)
            for i in 0..<markerCount { mPtr[i] = pixelX(normalized: curMarkers[i]) }
        }

        // Preserve empty slot indices so colors stay fixed when cues are removed.
        let hotCuePtr = buffers.hotCues.contents().bindMemory(to: SIMD4<Float>.self,
                                                             capacity: HotCuePalette.slotCount)
        for index in 0..<HotCuePalette.slotCount {
            let position = index < curHotCues.count ? curHotCues[index] : nil
            let x = canPlaceMarks ? position.map { pixelX(normalized: $0) } : nil
            hotCuePtr[index] = SIMD4(HotCuePalette.rgb(for: index), x ?? -Self.offscreen)
        }

        let cueX = (canPlaceMarks && curCuePointRaw >= 0) ? pixelX(seconds: curCuePointRaw) : -Self.offscreen
        var rangeStartX = -Self.offscreen
        var rangeEndX = Self.offscreen
        if canPlaceMarks, let curRange {
            if curRange.start > 0 { rangeStartX = pixelX(normalized: curRange.start) }
            if curRange.end < 1 { rangeEndX = pixelX(normalized: curRange.end) }
        }

        // Fill uniforms
        let uPtr = buffers.uniforms.contents().bindMemory(to: WaveformUniforms.self, capacity: 1)
        uPtr.pointee = WaveformUniforms(
            viewWidth: Float(w),
            viewHeight: Float(h),
            barCount: Int32(barCount),
            originX: Float(playheadX + (Double(firstBar) - centerBar) * barWidth),
            barWidth: Float(barWidth),
            gap: gap,
            hasBands: hasBands ? 1 : 0,
            markerCount: Int32(markerCount),
            playheadX: Float(playheadX),
            cueX: cueX,
            rangeStartX: rangeStartX,
            rangeEndX: rangeEndX
        )

        // Render directly to drawable
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].texture = drawable.texture
        guard let cb = renderer.commandQueue.makeCommandBuffer(),
              let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBuffer(buffers.uniforms, offset: 0, index: 0)
        enc.setFragmentBuffer(buffers.samples, offset: 0, index: 1)
        enc.setFragmentBuffer(buffers.bands, offset: 0, index: 2)
        enc.setFragmentBuffer(buffers.markers, offset: 0, index: 3)
        enc.setFragmentBuffer(buffers.hotCues, offset: 0, index: 4)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        cb.addCompletedHandler { _ in
            semaphore.signal()
        }
        cb.present(drawable)
        frameBufferIndex = (bufferIndex + 1) % frameBuffers.count
        submittedCommandBuffer = true
        cb.commit()
        } // autoreleasepool
    }

    /// The tempo to draw this frame at: `heard` clamped, eased in over
    /// `tempoSmoothingTime`, taken at once on the first frame or after a pause
    /// in drawing. Render queue only.
    private func smoothTempo(toward heard: Double, at time: CFTimeInterval) -> Double {
        let target = heard.isFinite ? min(max(heard, Self.tempoRange.lowerBound), Self.tempoRange.upperBound) : 1
        let elapsed = time - smoothedTempoTime
        if smoothedTempo == 0 || elapsed > 0.5 {
            smoothedTempo = target
        } else if elapsed > 0 {
            smoothedTempo += (target - smoothedTempo) * (1 - exp(-elapsed / Self.tempoSmoothingTime))
        }
        smoothedTempoTime = time
        lock.lock()
        lastDrawnTempo = smoothedTempo
        lock.unlock()
        return smoothedTempo
    }

    private func setupPipeline(device: MTLDevice) {
        guard let library = device.makeDefaultLibrary(),
              let vertFn = library.makeFunction(name: "waveformVertex"),
              let fragFn = library.makeFunction(name: "waveformFragment") else { return }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertFn
        desc.fragmentFunction = fragFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else { return }

        let newFrameBuffers = (0..<Self.maxFramesInFlight).compactMap { _ -> WaveformFrameBuffers? in
            guard let samples = device.makeBuffer(length: maxBufferedBars * MemoryLayout<Float>.size, options: .storageModeShared),
                  let bands = device.makeBuffer(length: maxBufferedBars * 3 * MemoryLayout<Float>.size, options: .storageModeShared),
                  let uniforms = device.makeBuffer(length: MemoryLayout<WaveformUniforms>.size, options: .storageModeShared),
                  let markers = device.makeBuffer(length: maxMarkers * MemoryLayout<Float>.size, options: .storageModeShared),
                  let hotCues = device.makeBuffer(length: HotCuePalette.slotCount * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared) else {
                return nil
            }
            return WaveformFrameBuffers(samples: samples, bands: bands, uniforms: uniforms,
                                        markers: markers, hotCues: hotCues)
        }
        guard newFrameBuffers.count == Self.maxFramesInFlight else { return }

        waveformPipeline = pipeline
        frameBuffers = newFrameBuffers
        frameBufferIndex = 0
    }

}
