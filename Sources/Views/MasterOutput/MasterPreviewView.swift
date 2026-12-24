import AppKit
import Metal
import QuartzCore
import Synchronization

/// Master's picture, drawn by the display link into a Metal layer that fills the view.
/// Follows the same CADisplayLink + CAMetalLayer pattern as the deck's preview.
final class MasterPreviewView: DeckModelView {
    enum Kind {
        /// The Master Output window. Its display link keeps running while the
        /// window is minimized or on an inactive Space, so Syphon keeps going.
        case preview
        /// Fullscreen output on another monitor. On a display slower than the
        /// preview's, it renders its own frames instead of showing the
        /// preview's, which were picked for earlier vsyncs.
        case output
    }

    let metalView = MetalLayerView(frame: .zero)
    private let settings = AppSettings.shared
    private let driver: Coordinator

    /// It draws from now until `stop()`.
    init(viewModel: MasterOutputViewModel, renderer: MasterMixerRenderer, syphonService: SyphonOutputService,
         kind: Kind = .preview) {
        driver = Coordinator(viewModel: viewModel, renderer: renderer, syphonService: syphonService, kind: kind)
        super.init(frame: .zero)
        metalView.metalLayer.device = renderer.device
        metalView.metalLayer.pixelFormat = .bgra8Unorm
        metalView.metalLayer.framebufferOnly = false
        metalView.fixedDrawableSize = true
        addSubview(metalView)
        observe(settings.$masterResolution)
        observe(settings.$masterFrameRate)
        observe(settings.$outputBackground)
        reconcile()
        driver.start(view: metalView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Ends the render session, now rather than when the view goes: until it ends, this view can
    /// stay the renderer's leader, and the other view and Syphon get no new frames.
    func stop() {
        driver.stop()
    }

    var showsCheckerboard: Bool { driver.showsCheckerboard }

    override func reconcile() {
        super.reconcile()
        let drawableSize = CGSize(width: settings.masterWidth, height: settings.masterResolution)
        if metalView.metalLayer.drawableSize != drawableSize {
            metalView.metalLayer.drawableSize = drawableSize
        }
        driver.updateFrameRate(settings.masterFrameRate)
        driver.setBackground(settings.outputBackground)
    }

    override func layout() {
        super.layout()
        metalView.frame = bounds
    }

    final class Coordinator {
        private let viewModel: MasterOutputViewModel
        private let renderer: MasterMixerRenderer
        private let syphonService: SyphonOutputService
        private let kind: Kind
        /// Render thread only: the shared frame last drawn while following.
        private var shownSerial: UInt64?
        private var displayLink: AppDisplayLinkDriver?
        private weak var displayView: MetalLayerView?
        private weak var metalLayer: CAMetalLayer?
        private var invalidated = false
        private var rendererSessionID: UInt64?
        private let invalidationLock = NSLock()

        private var frameInterval: Double = 1.0 / 60.0
        private var throttle = DisplayLinkFrameThrottle()
        private let timingLock = NSLock()
        private let hasTransparentBackground = Atomic<Bool>(false)
        private let stats: FrameStats?
        /// Each view measures its own path to the screen: a window's frames
        /// show later than the fullscreen output's.
        private let latency: PresentationLatency
        private let drawables = DrawableSource()

        init(
            viewModel: MasterOutputViewModel,
            renderer: MasterMixerRenderer,
            syphonService: SyphonOutputService,
            kind: Kind
        ) {
            self.viewModel = viewModel
            self.renderer = renderer
            self.syphonService = syphonService
            self.kind = kind
            stats = FrameStats.make(kind == .preview ? "Master preview" : "Master output")
            latency = PresentationLatency(name: kind == .preview ? "Master preview" : "Master output")
        }

        @MainActor
        func start(view: MetalLayerView) {
            displayView = view
            metalLayer = view.metalLayer
            let sessionID = renderer.activate()
            setActiveRendererSession(sessionID)

            let driver = AppDisplayLinkDriver(
                label: "com.bada.VJDeck.master-preview-display-link"
            ) { [weak self] targetTimestamp, refreshPeriod in
                self?.render(at: targetTimestamp, refreshPeriod: refreshPeriod)
            }
            displayLink = driver
            if kind == .preview,
               let screen = view.window?.screen ?? NSScreen.main ?? NSScreen.screens.first {
                view.displayScreenDidChange = { [weak driver] screen in
                    guard let screen else { return }
                    driver?.rebind(to: screen)
                }
                // The publishing preview must keep receiving callbacks while
                // its window is minimized or on an inactive Space.
                driver.start(for: screen)
            } else {
                driver.start(for: view)
            }
        }

        func updateFrameRate(_ frameRate: Int) {
            guard frameRate > 0 else { return }
            let nextInterval = 1.0 / Double(frameRate)

            timingLock.lock()
            if frameInterval != nextInterval {
                frameInterval = nextInterval
                throttle.reset()
            }
            timingLock.unlock()
        }

        func setBackground(_ background: OutputBackground) {
            hasTransparentBackground.store(background == .transparent, ordering: .relaxed)
        }

        private var background: OutputBackground {
            hasTransparentBackground.load(ordering: .relaxed) ? .transparent : .black
        }

        /// The preview shows what is transparent. The screen of the fullscreen output shows black there.
        var showsCheckerboard: Bool { kind == .preview && background == .transparent }

        @MainActor
        func stop() {
            let sessionID = invalidateRendererSession()
            displayView?.displayScreenDidChange = nil
            displayView = nil
            let driver = displayLink
            displayLink = nil
            driver?.stop()
            if let sessionID {
                renderer.deactivate(renderSessionID: sessionID)
            }
        }

        private func setActiveRendererSession(_ sessionID: UInt64) {
            invalidationLock.lock()
            invalidated = false
            rendererSessionID = sessionID
            invalidationLock.unlock()
        }

        private func invalidateRendererSession() -> UInt64? {
            invalidationLock.lock()
            invalidated = true
            let sessionID = rendererSessionID
            rendererSessionID = nil
            invalidationLock.unlock()
            return sessionID
        }

        private func activeRendererSession() -> UInt64? {
            invalidationLock.lock()
            let sessionID = invalidated ? nil : rendererSessionID
            invalidationLock.unlock()
            return sessionID
        }

        private func render(at targetTimestamp: CFTimeInterval, refreshPeriod: CFTimeInterval) {
            autoreleasepool {
                guard let renderSessionID = activeRendererSession(),
                      let layer = metalLayer else { return }

                let now = CFAbsoluteTimeGetCurrent()
                guard shouldRender(at: now) else { return }

                let size = layer.drawableSize
                guard size.width > 0, size.height > 0 else { return }
                let period = max(currentFrameInterval(), refreshPeriod)
                let role = renderer.role(for: renderSessionID, period: period, isOutput: kind == .output)
                guard case .render(let sharing, let publishing) = role else {
                    show(renderSessionID: renderSessionID, layer: layer, period: period, target: targetTimestamp)
                    return
                }
                let feedsSyphon = publishing && syphonService.hasClients
                let drawable = drawables.next(from: layer, publishing: feedsSyphon)
                if let drawable {
                    stats?.begin(period: period)
                    stats?.present(drawable)
                    latency.track(drawable, target: targetTimestamp)
                } else {
                    // Syphon goes on without the window.
                    guard feedsSyphon, drawables.takesWindowlessFrame else { return }
                }

                let transformTime = CACurrentMediaTime()
                // Drawn for when the frame reaches this view's screen: the
                // views showing it and Syphon follow the leader's.
                let lead = latency.lead(at: targetTimestamp)
                let shownAt = targetTimestamp + lead
                let snapshot = viewModel.renderSnapshot(at: shownAt)
                // Both views pick the deck frames due when they show, so a
                // view that also draws the other's frames shows them in order.
                let needAB = !snapshot.layerStack.isEnabled || snapshot.layerStack.isABMixerEffectivelyVisible
                var drawn: [PlayerViewModel] = []
                func copyFrame(_ player: PlayerViewModel?) -> MediaFrameSnapshot? {
                    guard let player else { return nil }
                    drawn.append(player)
                    return player.frameOutput.copyDeckFrame(at: targetTimestamp, lead: lead, presentationTime: transformTime)
                }
                let frameA = needAB ? copyFrame(snapshot.playerA) : nil
                let frameB = needAB ? copyFrame(snapshot.playerB) : nil
                var layerFrames: [Int: MediaFrameSnapshot] = [:]
                if snapshot.layerStack.isEnabled {
                    for (deckNumber, player) in snapshot.layerPlayers {
                        layerFrames[deckNumber] = copyFrame(player)
                    }
                }
                // The decks' own views draw shared effects for the same time.
                if publishing {
                    for player in drawn { player.frameOutput.noteMasterLead(lead, at: transformTime) }
                }
                if let (commandBuffer, texture) = renderer.renderBlended(
                    renderSessionID: renderSessionID,
                    frameA: frameA, frameB: frameB, targetTimestamp: shownAt,
                    crossfade: snapshot.crossfade,
                    transitionDirection: snapshot.transitionDirection,
                    transitionOrigin: snapshot.transitionOrigin,
                    blendMode: snapshot.blendMode,
                    opacity: snapshot.masterOpacity,
                    fxChain: snapshot.fxChain,
                    nextFXChain: snapshot.nextFXChain,
                    toDrawable: drawable,
                    viewSize: size,
                    background: background,
                    showsCheckerboard: showsCheckerboard,
                    sharing: sharing,
                    layerStack: snapshot.layerStack,
                    layerFrames: layerFrames
                ) {
                    shownSerial = nil
                    // Only the leader publishes, so Syphon gets its frames once, in order.
                    if publishing {
                        syphonService.publishFrame(texture: texture, on: background, commandBuffer: commandBuffer)
                    }
                    commit(commandBuffer, inWindow: drawable != nil)
                } else if let frame = renderer.latestSharedFrame(), frame.target > shownAt,
                          frame.serial != shownSerial {
                    // The chain keeps history and the other view already
                    // rendered a later time: show that frame instead.
                    draw(frame, renderSessionID: renderSessionID, drawable: drawable, publishing: publishing)
                }
            }
        }

        /// Another view rendered Master: draw its newest frame, once.
        private func show(renderSessionID: UInt64, layer: CAMetalLayer, period: CFTimeInterval,
                          target targetTimestamp: CFTimeInterval) {
            // A view waiting for a drawable could not take over Syphon when the leader closes.
            guard let frame = renderer.latestSharedFrame(), frame.serial != shownSerial,
                  let drawable = drawables.next(from: layer, publishing: syphonService.hasClients) else { return }
            stats?.begin(period: period)
            stats?.present(drawable)
            // Measured while it shows the leader's frames too, ready for when it leads.
            latency.track(drawable, target: targetTimestamp)
            draw(frame, renderSessionID: renderSessionID, drawable: drawable, publishing: false)
        }

        private func draw(_ frame: MasterMixerRenderer.SharedFrame, renderSessionID: UInt64,
                          drawable: CAMetalDrawable?, publishing: Bool) {
            guard let commandBuffer = renderer.show(frame, renderSessionID: renderSessionID, toDrawable: drawable,
                                                    showsCheckerboard: showsCheckerboard) else { return }
            shownSerial = frame.serial
            if publishing {
                syphonService.publishFrame(texture: frame.texture, on: background, commandBuffer: commandBuffer)
            }
            commit(commandBuffer, inWindow: drawable != nil)
        }

        private func commit(_ commandBuffer: MTLCommandBuffer, inWindow: Bool) {
            if inWindow {
                stats?.commit(commandBuffer)
            } else {
                drawables.trackWindowlessFrame(commandBuffer)
            }
            commandBuffer.commit()
        }

        private func currentFrameInterval() -> Double {
            timingLock.lock()
            defer { timingLock.unlock() }
            return frameInterval
        }

        private func shouldRender(at now: CFAbsoluteTime) -> Bool {
            timingLock.lock()
            defer { timingLock.unlock() }

            return throttle.shouldRender(at: now, interval: frameInterval)
        }
    }
}
