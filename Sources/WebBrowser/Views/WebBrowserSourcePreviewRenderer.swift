import AppKit
import Metal
import QuartzCore
import SwiftUI

// MARK: - Shared Live Metal Render Hub (Zero-Copy Deck & Preview Atlas IOSurfaces)

final class SourcePreviewRenderHub: @unchecked Sendable {
    struct TileConfig {
        let tabID: UUID
        let sourceID: Int
        let activeDeckSourceID: Int
        let isActive: Bool
        let uvRect: CGRect
        let expectedAtlasSize: CGSize
        let hasAtlasFrame: Bool
        let isCORSBlocked: Bool
    }

    private struct TileEntry {
        weak var layer: CAMetalLayer?
        var config: TileConfig
    }

    let renderer: MetalRenderer?
    private let lock = NSLock()
    private var entries: [ObjectIdentifier: TileEntry] = [:]
    private var displayLink: AppDisplayLinkDriver?
    private var throttle = DisplayLinkFrameThrottle()
    private var isRunning = false
    private var generation: UInt64 = 0

    init() {
        self.renderer = MetalRenderer()
    }

    func register(layer: CAMetalLayer, config: TileConfig) {
        let key = ObjectIdentifier(layer)
        lock.withLock {
            entries[key] = TileEntry(layer: layer, config: config)
        }
    }

    func unregister(layer: CAMetalLayer) {
        let key = ObjectIdentifier(layer)
        lock.withLock {
            _ = entries.removeValue(forKey: key)
        }
    }

    @MainActor
    func start(for view: NSView) {
        lock.withLock {
            isRunning = true
            generation &+= 1
        }
        if displayLink == nil {
            let driver = AppDisplayLinkDriver(label: "com.bada.VJDeck.web-browser-source-picker") { [weak self] in
                self?.renderAll()
            }
            displayLink = driver
            driver.start(for: view)
        }
    }

    @MainActor
    func stop() {
        lock.withLock {
            isRunning = false
            generation &+= 1
            entries.removeAll()
        }
        let driver = displayLink
        displayLink = nil
        driver?.stop()
        renderer?.flushTextureCache()
    }

    private func renderAll() {
        autoreleasepool {
            let now = CFAbsoluteTimeGetCurrent()
            let batch: (generation: UInt64, items: [(CAMetalLayer, TileConfig)])? = lock.withLock {
                guard isRunning else { return nil }
                guard throttle.shouldRender(at: now, interval: 1.0 / 30.0) else { return nil }
                var live: [(CAMetalLayer, TileConfig)] = []
                var deadKeys: [ObjectIdentifier] = []
                for (key, entry) in entries {
                    if let layer = entry.layer {
                        live.append((layer, entry.config))
                    } else {
                        deadKeys.append(key)
                    }
                }
                for key in deadKeys {
                    entries.removeValue(forKey: key)
                }
                return (generation, live)
            }

            guard let batch, !batch.items.isEmpty, let renderer else { return }

            var deckTextures: [UUID: MTLTexture] = [:]
            var atlasTextures: [UUID: MTLTexture] = [:]
            var lookedUpTabs = Set<UUID>()

            for (layer, config) in batch.items {
                let stillCurrent = lock.withLock { isRunning && generation == batch.generation }
                guard stillCurrent else { return }

                if !lookedUpTabs.contains(config.tabID) {
                    lookedUpTabs.insert(config.tabID)
                    if let deckPB = WebBrowserSharedFrameStore.shared.copyLatestPixelBuffer(for: config.tabID),
                       let deckTex = renderer.texture(from: deckPB) {
                        deckTextures[config.tabID] = deckTex
                    }
                    if let atlasPB = WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: config.tabID),
                       let atlasTex = renderer.texture(from: atlasPB) {
                        atlasTextures[config.tabID] = atlasTex
                    }
                }

                let size = layer.drawableSize
                guard size.width > 0, size.height > 0 else { continue }
                guard let drawable = layer.nextDrawable() else { continue }

                let matchesActiveDeck = config.isActive
                    && (config.activeDeckSourceID == 0 || config.sourceID == 0 || config.sourceID == config.activeDeckSourceID)
                let atlasMatchesGeometry: Bool = {
                    guard let atlasTex = atlasTextures[config.tabID] else { return false }
                    guard config.expectedAtlasSize.width > 0, config.expectedAtlasSize.height > 0 else { return true }
                    return atlasTex.width == Int(config.expectedAtlasSize.width)
                        && atlasTex.height == Int(config.expectedAtlasSize.height)
                }()

                if config.isCORSBlocked {
                    renderer.clearDrawable(drawable)
                } else if matchesActiveDeck, let deckTex = deckTextures[config.tabID] {
                    // Render the exact live GPU texture currently feeding the Deck.
                    renderer.render(texture: deckTex, toDrawable: drawable, viewSize: size)
                } else if config.hasAtlasFrame, atlasMatchesGeometry, let atlasTex = atlasTextures[config.tabID] {
                    // Render this source's tile directly from the live GPU preview atlas IOSurface.
                    renderer.renderTile(texture: atlasTex, uvRect: config.uvRect, toDrawable: drawable)
                } else {
                    renderer.clearDrawable(drawable)
                }
            }
        }
    }
}

final class PassThroughMetalLayerView: NSView {
    let metalLayer = CAMetalLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override var isOpaque: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let target = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if target.width > 0, target.height > 0, metalLayer.drawableSize != target {
            metalLayer.drawableSize = target
        }
    }
}

struct SourcePreviewMetalView: NSViewRepresentable {
    let hub: SourcePreviewRenderHub
    let config: SourcePreviewRenderHub.TileConfig

    final class Coordinator {
        let hub: SourcePreviewRenderHub
        init(hub: SourcePreviewRenderHub) { self.hub = hub }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(hub: hub)
    }

    func makeNSView(context: Context) -> PassThroughMetalLayerView {
        let view = PassThroughMetalLayerView(frame: .zero)
        view.metalLayer.device = hub.renderer?.device
        view.metalLayer.pixelFormat = .bgra8Unorm
        view.metalLayer.framebufferOnly = false
        view.metalLayer.isOpaque = true
        hub.register(layer: view.metalLayer, config: config)
        return view
    }

    func updateNSView(_ nsView: PassThroughMetalLayerView, context: Context) {
        hub.register(layer: nsView.metalLayer, config: config)
    }

    static func dismantleNSView(_ nsView: PassThroughMetalLayerView, coordinator: Coordinator) {
        coordinator.hub.unregister(layer: nsView.metalLayer)
    }
}
