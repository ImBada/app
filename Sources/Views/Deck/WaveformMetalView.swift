import SwiftUI
import Metal
import QuartzCore

// MARK: - Metal-backed waveform (renders on a display-link queue)

// Must match WaveformUniforms in MetalShaders.metal
private struct WaveformUniforms {
    var viewWidth: Float
    var viewHeight: Float
    var visibleSamples: Int32
    var halfVisible: Int32
    var barWidth: Float
    var gap: Float
    var hasBands: Int32
    var markerCount: Int32
    var pos: Float
    var visibleFraction: Float
    var cuePoint: Float   // normalized position, -1 if no cue
    var rangeStart: Float // normalized playback range; -1…2 when unset
    var rangeEnd: Float
}

struct WaveformMetalView: NSViewRepresentable {
    let samples: [Float]
    let bands: [FrequencyBand]
    let renderer: MetalRenderer
    let playerViewModel: PlayerViewModel
    var visibleSamples: Int = 200

    func makeNSView(context: Context) -> MetalLayerView {
        let view = MetalLayerView(frame: .zero)
        view.metalLayer.device = renderer.device
        view.metalLayer.pixelFormat = .bgra8Unorm
        view.metalLayer.framebufferOnly = false
        context.coordinator.renderer = renderer
        context.coordinator.playerViewModel = playerViewModel
        context.coordinator.start(view: view)
        return view
    }

    func updateNSView(_ nsView: MetalLayerView, context: Context) {
        context.coordinator.updateSamples(samples, bands: bands, visibleSampleCount: visibleSamples)
    }

    static func dismantleNSView(_ nsView: MetalLayerView, coordinator: Coordinator) {
        coordinator.stop()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var renderer: MetalRenderer?
        var playerViewModel: PlayerViewModel?
        private var displayLink: AppDisplayLinkDriver?
        private weak var metalLayer: CAMetalLayer?
        private var invalidated = false
        private let invalidationLock = NSLock()

        private let lock = NSLock()
        private var samples: [Float] = []
        private var bands: [FrequencyBand] = []
        private var visibleSampleCount: Int = 200

        // 60Hz render throttle
        private var throttle = DisplayLinkFrameThrottle()
        private let frameInterval: CFTimeInterval = 1.0 / 60.0

        // Metal waveform pipeline
        private struct WaveformFrameBuffers {
            let samples: MTLBuffer
            let bands: MTLBuffer
            let uniforms: MTLBuffer
            let markers: MTLBuffer
            // Eight float4 entries: RGB color and normalized position (-1 when unset).
            let hotCues: MTLBuffer
        }

        private var waveformPipeline: MTLRenderPipelineState?
        private var frameBuffers: [WaveformFrameBuffers] = []
        private var frameBufferIndex = 0
        private static let maxFramesInFlight = 3
        private let inFlightSemaphore = DispatchSemaphore(value: Coordinator.maxFramesInFlight)
        private let maxVisibleSamples = 1024
        private let maxMarkers = 16

        func updateSamples(_ newSamples: [Float], bands newBands: [FrequencyBand], visibleSampleCount: Int) {
            lock.lock()
            self.samples = newSamples
            self.bands = newBands
            self.visibleSampleCount = visibleSampleCount
            lock.unlock()
        }

        @MainActor
        func start(view: MetalLayerView) {
            metalLayer = view.metalLayer
            setInvalidated(false)

            let driver = AppDisplayLinkDriver(
                label: "com.bada.VJDeck.waveform-display-link"
            ) { [weak self] in
                self?.render()
            }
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

        private func render() {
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
            let curVisibleSampleCount = visibleSampleCount
            lock.unlock()

            let renderSnapshot = playerViewModel?.renderSnapshot()
            let curPos: Double
            if let pvm = playerViewModel,
               let snapshot = renderSnapshot,
               let t = pvm.playerService.audioCurrentTime, snapshot.duration > 0 {
                curPos = t / snapshot.duration
            } else {
                curPos = renderSnapshot?.normalizedPosition ?? 0
            }
            let curMarkers = renderSnapshot?.markers ?? []
            let curHotCues = renderSnapshot?.hotCues ?? []
            let curCuePointRaw: Double = renderSnapshot?.cuePoint ?? -1
            let curDuration: Double = renderSnapshot?.duration ?? 0
            let curRange = renderSnapshot?.playbackRange

            // Prepare visible sample slice
            let visSamples = min(curVisibleSampleCount, maxVisibleSamples)
            let sampleCount = curSamples.count
            let halfVisible = visSamples / 2
            let centerIndex = sampleCount > 0 ? Int(curPos * Double(sampleCount - 1)) : 0
            let barWidth = Float(w) / Float(visSamples)
            let gap: Float = barWidth > 3 ? 1 : 0
            let hasBands = curBands.count == sampleCount

            // Fill sample buffer (visible portion only)
            let sPtr = buffers.samples.contents().bindMemory(to: Float.self, capacity: visSamples)
            for i in 0..<visSamples {
                let si = centerIndex - halfVisible + i
                sPtr[i] = (si >= 0 && si < sampleCount) ? curSamples[si] : 0
            }

            // Fill band buffer
            if hasBands {
                let bPtr = buffers.bands.contents().assumingMemoryBound(to: Float.self)
                for i in 0..<visSamples {
                    let si = centerIndex - halfVisible + i
                    if si >= 0 && si < sampleCount {
                        bPtr[i * 3] = curBands[si].low
                        bPtr[i * 3 + 1] = curBands[si].mid
                        bPtr[i * 3 + 2] = curBands[si].high
                    } else {
                        bPtr[i * 3] = 0; bPtr[i * 3 + 1] = 0; bPtr[i * 3 + 2] = 0
                    }
                }
            }

            // Fill marker buffer
            let markerCount = min(curMarkers.count, maxMarkers)
            if markerCount > 0 {
                let mPtr = buffers.markers.contents().bindMemory(to: Float.self, capacity: markerCount)
                for i in 0..<markerCount { mPtr[i] = Float(curMarkers[i]) }
            }

            // Preserve empty slot indices so colors stay fixed when cues are removed.
            let hotCuePtr = buffers.hotCues.contents().bindMemory(to: SIMD4<Float>.self,
                                                                 capacity: HotCuePalette.slotCount)
            for index in 0..<HotCuePalette.slotCount {
                let position = index < curHotCues.count ? curHotCues[index] : nil
                hotCuePtr[index] = SIMD4(HotCuePalette.rgb(for: index), Float(position ?? -1))
            }

            // Fill uniforms
            let uPtr = buffers.uniforms.contents().bindMemory(to: WaveformUniforms.self, capacity: 1)
            uPtr.pointee = WaveformUniforms(
                viewWidth: Float(w),
                viewHeight: Float(h),
                visibleSamples: Int32(visSamples),
                halfVisible: Int32(halfVisible),
                barWidth: barWidth,
                gap: gap,
                hasBands: hasBands ? 1 : 0,
                markerCount: Int32(markerCount),
                pos: Float(curPos),
                visibleFraction: sampleCount > 0 ? Float(visSamples) / Float(sampleCount) : 1,
                cuePoint: (curCuePointRaw >= 0 && curDuration > 0) ? Float(curCuePointRaw / curDuration) : -1,
                rangeStart: curRange.map { Float($0.start) } ?? -1,
                rangeEnd: curRange.map { Float($0.end) } ?? 2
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
                guard let samples = device.makeBuffer(length: maxVisibleSamples * MemoryLayout<Float>.size, options: .storageModeShared),
                      let bands = device.makeBuffer(length: maxVisibleSamples * 3 * MemoryLayout<Float>.size, options: .storageModeShared),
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
}
