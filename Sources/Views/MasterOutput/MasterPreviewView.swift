import SwiftUI
import Metal
import QuartzCore

/// Metal-rendered preview for the Master Output mixer.
/// Follows the same CADisplayLink + CAMetalLayer pattern as VideoPreviewView.
struct MasterPreviewView: NSViewRepresentable {
    enum Kind {
        /// The Master Output window. Its display link keeps running while the
        /// window is minimized or on an inactive Space, so Syphon keeps going.
        case preview
        /// Fullscreen output on another monitor. On a display slower than the
        /// preview's, it renders its own frames instead of showing the
        /// preview's, which were picked for earlier vsyncs.
        case output
    }

    let viewModel: MasterOutputViewModel
    let renderer: MasterMixerRenderer
    let syphonService: SyphonOutputService
    var kind: Kind = .preview
    @ObservedObject private var settings = AppSettings.shared

    func makeNSView(context: Context) -> MetalLayerView {
        let view = MetalLayerView(frame: .zero)
        view.metalLayer.device = renderer.device
        view.metalLayer.pixelFormat = .bgra8Unorm
        view.metalLayer.framebufferOnly = false
        view.fixedDrawableSize = true
        view.metalLayer.drawableSize = Self.drawableSize(for: settings)
        context.coordinator.updateFrameRate(settings.masterFrameRate)
        context.coordinator.start(view: view)
        return view
    }

    func updateNSView(_ nsView: MetalLayerView, context: Context) {
        let drawableSize = Self.drawableSize(for: settings)
        if nsView.metalLayer.drawableSize != drawableSize {
            nsView.metalLayer.drawableSize = drawableSize
        }
        context.coordinator.updateFrameRate(settings.masterFrameRate)
    }

    static func dismantleNSView(_ nsView: MetalLayerView, coordinator: Coordinator) {
        coordinator.stop()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            viewModel: viewModel,
            renderer: renderer,
            syphonService: syphonService,
            kind: kind
        )
    }

    private static func drawableSize(for settings: AppSettings) -> CGSize {
        CGSize(width: settings.masterWidth, height: settings.masterResolution)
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

        private var frameRate = 60
        private let timingLock = NSLock()
        private let stats: FrameStats?
        /// Each view measures its own path to the screen: a window's frames
        /// show later than the fullscreen output's.
        private let latency: PresentationLatency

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
                label: "com.bada.VJDeck.master-preview-display-link",
                refreshCallback: { [weak self] refresh in self?.render(refresh) }
            )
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
            timingLock.lock()
            self.frameRate = frameRate
            timingLock.unlock()
        }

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

        private func render(_ refresh: DisplayRefresh) {
            autoreleasepool {
                guard let renderSessionID = activeRendererSession(),
                      let layer = metalLayer else { return }

                let frameRate = currentFrameRate()
                guard refresh.startsFrame(fps: frameRate) else { return }
                let targetTimestamp = refresh.target

                let size = layer.drawableSize
                guard size.width > 0, size.height > 0 else { return }
                let period = max(1 / Double(frameRate), refresh.period)
                let role = renderer.role(for: renderSessionID, period: period, isOutput: kind == .output)
                // The fullscreen output's frames skip the window server and always show one
                // refresh on. Asked for a second one, they would run out of drawables.
                // The window counts as publishing while the output leads too: it takes over at once
                // when the output closes.
                let presentTime = kind == .preview
                    ? latency.presentTime(target: targetTimestamp, period: refresh.period,
                                          publishing: syphonService.hasClients) : nil
                guard case .render(let sharing, let publishing) = role else {
                    show(renderSessionID: renderSessionID, layer: layer, period: period, target: targetTimestamp,
                         presentAt: presentTime)
                    return
                }
                guard let drawable = layer.nextDrawable() else { return }
                stats?.begin(period: period)
                stats?.present(drawable)
                latency.track(drawable, target: targetTimestamp)

                let snapshot = viewModel.renderSnapshot()
                let transformTime = CACurrentMediaTime()
                // Drawn for when the frame reaches this view's screen: the
                // views showing it and Syphon follow the leader's.
                let lead = latency.lead(at: targetTimestamp)
                let shownAt = targetTimestamp + lead
                // Both views pick the deck frames due when they show, so a
                // view that also draws the other's frames shows them in order.
                let needAB = !snapshot.layerStack.isEnabled || snapshot.layerStack.isABMixerEffectivelyVisible
                var drawn: [PlayerViewModel] = []
                func copyFrame(_ player: PlayerViewModel?) -> MediaFrameSnapshot? {
                    guard let player else { return nil }
                    drawn.append(player)
                    return player.copyDeckFrame(at: targetTimestamp, lead: lead, presentationTime: transformTime)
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
                    for player in drawn { player.noteMasterLead(lead, at: transformTime) }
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
                    toDrawable: drawable,
                    viewSize: size,
                    sharing: sharing,
                    layerStack: snapshot.layerStack,
                    layerFrames: layerFrames,
                    presentAt: presentTime
                ) {
                    shownSerial = nil
                    // Only the leader publishes, so Syphon gets its frames once, in order.
                    if publishing {
                        syphonService.publishFrame(texture: texture, commandBuffer: commandBuffer, flipped: true)
                    }
                    stats?.commit(commandBuffer)
                    commandBuffer.commit()
                } else if let frame = renderer.latestSharedFrame(), frame.target > shownAt,
                          frame.serial != shownSerial {
                    // The chain keeps history and the other view already
                    // rendered a later time: show that frame instead.
                    draw(frame, renderSessionID: renderSessionID, drawable: drawable, publishing: publishing,
                         presentAt: presentTime)
                }
            }
        }

        /// Another view rendered Master: draw its newest frame, once.
        private func show(renderSessionID: UInt64, layer: CAMetalLayer, period: CFTimeInterval,
                          target targetTimestamp: CFTimeInterval, presentAt presentTime: CFTimeInterval?) {
            guard let frame = renderer.latestSharedFrame(), frame.serial != shownSerial,
                  let drawable = layer.nextDrawable() else { return }
            stats?.begin(period: period)
            stats?.present(drawable)
            // Measured while it shows the leader's frames too, ready for when it leads.
            latency.track(drawable, target: targetTimestamp)
            draw(frame, renderSessionID: renderSessionID, drawable: drawable, publishing: false, presentAt: presentTime)
        }

        private func draw(_ frame: MasterMixerRenderer.SharedFrame, renderSessionID: UInt64,
                          drawable: CAMetalDrawable, publishing: Bool, presentAt presentTime: CFTimeInterval?) {
            guard let commandBuffer = renderer.show(frame, renderSessionID: renderSessionID,
                                                    toDrawable: drawable, presentAt: presentTime) else { return }
            shownSerial = frame.serial
            if publishing {
                syphonService.publishFrame(texture: frame.texture, commandBuffer: commandBuffer, flipped: true)
            }
            stats?.commit(commandBuffer)
            commandBuffer.commit()
        }

        private func currentFrameRate() -> Int {
            timingLock.lock()
            defer { timingLock.unlock() }
            return frameRate
        }
    }
}
