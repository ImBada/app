import AppKit
import Metal
import QuartzCore
import SwiftUI

// MARK: - Compact Live GPU Output Preview

struct WebBrowserMiniPreviewView: NSViewRepresentable {
    let tabID: UUID

    func makeNSView(context: Context) -> MetalLayerView {
        let view = MetalLayerView(frame: .zero)
        view.metalLayer.device = context.coordinator.renderer?.device
        view.metalLayer.pixelFormat = .bgra8Unorm
        view.metalLayer.framebufferOnly = false
        context.coordinator.setTargetTabID(tabID)
        context.coordinator.start(view: view)
        return view
    }

    func updateNSView(_ nsView: MetalLayerView, context: Context) {
        context.coordinator.setTargetTabID(tabID)
    }

    static func dismantleNSView(_ nsView: MetalLayerView, coordinator: Coordinator) {
        coordinator.stop()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(tabID: tabID)
    }

    final class Coordinator {
        let renderer: MetalRenderer?
        private var displayLink: AppDisplayLinkDriver?
        private weak var metalLayer: CAMetalLayer?
        private var invalidated = false
        private var targetTabID: UUID
        private let lock = NSLock()
        private var throttle = DisplayLinkFrameThrottle()
        private var presentedEmptyFrame = false

        init(tabID: UUID) {
            self.targetTabID = tabID
            self.renderer = MetalRenderer()
        }

        func setTargetTabID(_ id: UUID) {
            lock.withLock {
                if targetTabID != id {
                    targetTabID = id
                    presentedEmptyFrame = false
                }
            }
        }

        @MainActor
        func start(view: MetalLayerView) {
            metalLayer = view.metalLayer
            lock.withLock { invalidated = false }
            let driver = AppDisplayLinkDriver(label: "com.bada.VJDeck.web-browser-mini-preview") { [weak self] in
                self?.render()
            }
            displayLink = driver
            driver.start(for: view)
        }

        @MainActor
        func stop() {
            lock.withLock { invalidated = true }
            let driver = displayLink
            displayLink = nil
            driver?.stop()
        }

        private func render() {
            autoreleasepool {
                let (isStopped, tabID) = lock.withLock { (invalidated, targetTabID) }
                guard !isStopped,
                      let layer = metalLayer,
                      let renderer = renderer else { return }

                let now = CFAbsoluteTimeGetCurrent()
                guard throttle.shouldRender(at: now, interval: 1.0 / 60.0) else { return }

                let pixelBuffer = WebBrowserSharedFrameStore.shared.copyLatestPixelBuffer(for: tabID)
                if pixelBuffer == nil && presentedEmptyFrame {
                    return
                }

                let size = layer.drawableSize
                guard size.width > 0, size.height > 0 else { return }
                guard let drawable = layer.nextDrawable() else { return }

                guard let pixelBuffer,
                      let texture = renderer.texture(from: pixelBuffer) else {
                    renderer.clearDrawable(drawable)
                    presentedEmptyFrame = true
                    return
                }
                renderer.render(texture: texture, toDrawable: drawable, viewSize: size)
                presentedEmptyFrame = false
            }
        }
    }
}
