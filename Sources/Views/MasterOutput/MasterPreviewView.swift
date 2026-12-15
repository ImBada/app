import SwiftUI
import Metal
import QuartzCore

/// Metal-rendered preview for the Master Output mixer.
/// Follows the same CADisplayLink + CAMetalLayer pattern as VideoPreviewView.
struct MasterPreviewView: NSViewRepresentable {
    let viewModel: MasterOutputViewModel
    let renderer: MasterMixerRenderer
    let syphonService: SyphonOutputService
    var publishesSyphon: Bool = true
    /// Fullscreen output on another monitor: show the deck frames for this
    /// display's own vsync, not the ones the decks picked for theirs.
    var picksFramesForOwnDisplay: Bool = false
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
            publishesSyphon: publishesSyphon,
            picksFramesForOwnDisplay: picksFramesForOwnDisplay
        )
    }

    private static func drawableSize(for settings: AppSettings) -> CGSize {
        CGSize(width: settings.masterWidth, height: settings.masterResolution)
    }

    final class Coordinator {
        private let viewModel: MasterOutputViewModel
        private let renderer: MasterMixerRenderer
        private let syphonService: SyphonOutputService
        private let publishesSyphon: Bool
        private let picksFramesForOwnDisplay: Bool
        private var displayLink: AppDisplayLinkDriver?
        private weak var displayView: MetalLayerView?
        private weak var metalLayer: CAMetalLayer?
        private var invalidated = false
        private var rendererSessionID: UInt64?
        private let invalidationLock = NSLock()

        private var frameInterval: Double = 1.0 / 60.0
        private var throttle = DisplayLinkFrameThrottle()
        private let timingLock = NSLock()
        private let stats: FrameStats?

        init(
            viewModel: MasterOutputViewModel,
            renderer: MasterMixerRenderer,
            syphonService: SyphonOutputService,
            publishesSyphon: Bool,
            picksFramesForOwnDisplay: Bool
        ) {
            self.viewModel = viewModel
            self.renderer = renderer
            self.syphonService = syphonService
            self.publishesSyphon = publishesSyphon
            self.picksFramesForOwnDisplay = picksFramesForOwnDisplay
            // Only the window preview publishes Syphon; fullscreen output does not.
            stats = FrameStats.make(publishesSyphon ? "Master preview" : "Master output")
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
            if publishesSyphon,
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
                guard let drawable = layer.nextDrawable() else { return }
                stats?.begin(period: max(currentFrameInterval(), refreshPeriod))
                stats?.present(drawable)

                let snapshot = viewModel.renderSnapshot()
                let transformTime = CACurrentMediaTime()
                let ownVsync = picksFramesForOwnDisplay
                let frameA = snapshot.playerA?.copyDeckFrame(
                    at: targetTimestamp, presentationTime: transformTime, ownVsync: ownVsync
                )
                let frameB = snapshot.playerB?.copyDeckFrame(
                    at: targetTimestamp, presentationTime: transformTime, ownVsync: ownVsync
                )
                if let (commandBuffer, texture) = renderer.renderBlended(
                    renderSessionID: renderSessionID,
                    frameA: frameA, frameB: frameB, targetTimestamp: targetTimestamp,
                    crossfade: snapshot.crossfade,
                    transitionDirection: snapshot.transitionDirection,
                    transitionOrigin: snapshot.transitionOrigin,
                    blendMode: snapshot.blendMode,
                    opacity: snapshot.masterOpacity,
                    fxChain: snapshot.fxChain,
                    toDrawable: drawable,
                    viewSize: size
                ) {
                    if publishesSyphon {
                        syphonService.publishFrame(texture: texture, commandBuffer: commandBuffer, flipped: true)
                    }
                    stats?.commit(commandBuffer)
                    commandBuffer.commit()
                }
            }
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
