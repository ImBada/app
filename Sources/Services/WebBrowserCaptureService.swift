import AppKit
import Combine
import CoreVideo
import Foundation
import IOSurface
import Metal
import QuartzCore
import WebKit

/// Source element type mirrored directly from WebKit's GPU texture into VJDeck.
enum WebBrowserSourceMode: String, CaseIterable, Identifiable {
    /// Mirrors the active `<video>` element at its full native `videoWidth × videoHeight`.
    case video
    /// Mirrors the largest active `<canvas>` element (e.g. Shadertoy, WebGL, Hydra).
    case canvas

    var id: String { rawValue }

    var label: String {
        switch self {
        case .video:  return "Video"
        case .canvas: return "Canvas"
        }
    }
}

/// Lock-protected, actor-independent store for the latest zero-copy browser frame
/// (`IOSurface`-backed `CVPixelBuffer`) so display-link render threads (Decks,
/// Master Output, Mini Preview) can read frames without crossing `@MainActor`.
final class WebBrowserSharedFrameStore: @unchecked Sendable {
    static let shared = WebBrowserSharedFrameStore()

    private let lock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?

    func store(_ buffer: CVPixelBuffer?) {
        lock.lock()
        latestPixelBuffer = buffer
        lock.unlock()
    }

    func copyLatestPixelBuffer() -> CVPixelBuffer? {
        lock.lock()
        let buffer = latestPixelBuffer
        lock.unlock()
        return buffer
    }

    var hasLatestFrame: Bool {
        lock.lock()
        let has = latestPixelBuffer != nil
        lock.unlock()
        return has
    }
}

/// Extracts a raw `IOSurfaceRef` from a `CALayer.contents` object (`IOSurface` or
/// CoreAnimation's `CAIOSurface` wrapper) without any CPU copy or screen capture.
enum WebBrowserIOSurfaceExtractor {
    private typealias GetIOSurfaceFn = @convention(c) (CFTypeRef) -> IOSurfaceRef?

    private static let caGetIOSurface: GetIOSurfaceFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_NOW),
              let sym = dlsym(handle, "CAIOSurfaceGetIOSurface") else {
            return nil
        }
        return unsafeBitCast(sym, to: GetIOSurfaceFn.self)
    }()

    static func extractSurface(from contents: Any?) -> IOSurfaceRef? {
        guard let contents else { return nil }
        let cf = contents as CFTypeRef
        let typeID = CFGetTypeID(cf)
        if typeID == IOSurfaceGetTypeID() {
            return unsafeBitCast(cf, to: IOSurfaceRef.self)
        }
        if let desc = CFCopyTypeIDDescription(typeID) as String?,
           desc == "CAIOSurface",
           let getter = caGetIOSurface {
            return getter(cf)
        }
        return nil
    }

    static func metalPixelFormat(for surfaceFormat: OSType) -> MTLPixelFormat? {
        switch surfaceFormat {
        case kCVPixelFormatType_32BGRA:
            return .bgra8Unorm
        case kCVPixelFormatType_32RGBA:
            return .rgba8Unorm
        case kCVPixelFormatType_64RGBAHalf:
            return .rgba16Float
        case kCVPixelFormatType_ARGB2101010LEPacked:
            return .bgr10a2Unorm
        default:
            return nil
        }
    }

    /// Zero-copy wraps an `IOSurfaceRef` in a Metal-compatible `CVPixelBuffer`.
    static func wrapInPixelBuffer(_ surface: IOSurfaceRef) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var unmanaged: Unmanaged<CVPixelBuffer>?
        let status = CVPixelBufferCreateWithIOSurface(
            kCFAllocatorDefault,
            surface,
            attrs as CFDictionary,
            &unmanaged
        )
        guard status == kCVReturnSuccess else { return nil }
        return unmanaged?.takeRetainedValue()
    }
}

/// Pure matching logic for locating the injected WebGL2 mirror `<canvas>` layer
/// inside `WKWebView`'s `CALayer` tree.
enum WebBrowserMirrorLayerMatcher {
    /// Distinctive CSS size (in CSS pixels) assigned to the injected mirror `<canvas>`.
    static let markerCSSWidth: CGFloat = 7
    static let markerCSSHeight: CGFloat = 5
    static let frameTolerance: CGFloat = 1.0

    static func matches(
        layerFrame: CGRect,
        pageZoom: CGFloat,
        surfaceWidth: Int,
        surfaceHeight: Int,
        surfacePixelFormat: OSType,
        expectedWidth: Int,
        expectedHeight: Int
    ) -> Bool {
        guard expectedWidth > 0, expectedHeight > 0,
              surfaceWidth == expectedWidth,
              surfaceHeight == expectedHeight,
              WebBrowserIOSurfaceExtractor.metalPixelFormat(for: surfacePixelFormat) != nil else {
            return false
        }
        let zoom = pageZoom > 0 ? pageZoom : 1.0
        let targetW = markerCSSWidth * zoom
        let targetH = markerCSSHeight * zoom
        return abs(layerFrame.width - targetW) <= frameTolerance
            && abs(layerFrame.height - targetH) <= frameTolerance
    }
}

/// Observes the `WKCompositingLayer` backing our native-resolution WebGL2 mirror
/// canvas inside `WKWebView`, extracts each incoming `IOSurface` directly on the
/// GPU (zero CPU copy, zero ScreenCaptureKit), publishes it to Syphon, and exposes
/// it as a zero-copy `CVPixelBuffer` to Decks and Master Output.
@MainActor
final class WebBrowserCaptureService: NSObject, ObservableObject {
    enum CaptureState: Equatable {
        case idle
        case waitingForSource
        case live(width: Int, height: Int)
        case corsBlocked
        case error(String)

        var isLive: Bool {
            if case .live = self { return true }
            return false
        }
    }

    static let shared = WebBrowserCaptureService()
    nonisolated static let syphonSuffix = "Browser"

    @Published private(set) var isAvailable = false
    @Published private(set) var state: CaptureState = .idle
    @Published var sourceMode: WebBrowserSourceMode = .video
    @Published var isSyphonEnabled: Bool = true {
        didSet {
            if isAvailable {
                if isSyphonEnabled {
                    startSyphonServer()
                } else {
                    stopSyphonServer()
                }
            }
        }
    }
    @Published private(set) var syphonServerName: String = ""
    @Published private(set) var syphonHasClients: Bool = false
    @Published var pageTitle: String = "Web Browser"

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var textureCache: [IOSurfaceID: MTLTexture] = [:]

    nonisolated(unsafe) private var syphonService: SyphonOutputService?
    nonisolated private let syphonLock = NSLock()
    private var syphonNameObserver: AnyCancellable?
    private var syphonRestartWork: DispatchWorkItem?

    private weak var observedWebView: WKWebView?
    private weak var attachedLayer: CALayer?
    private var contentsObservation: NSKeyValueObservation?
    private var watchTimer: Timer?
    private var expectedSurfaceSize: (width: Int, height: Int) = (0, 0)
    private var hasActiveSource = false
    private var isCORSBlocked = false

    nonisolated private let frameStore = WebBrowserSharedFrameStore.shared

    override init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        super.init()
        self.syphonServerName = Self.resolvedSyphonName(baseName: AppSettings.shared.syphonBaseName)

        syphonNameObserver = AppSettings.shared.$syphonBaseName
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                self?.syphonRestartWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.isAvailable, self.isSyphonEnabled else { return }
                    self.startSyphonServer()
                }
                self?.syphonRestartWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
            }
    }

    static func resolvedSyphonName(baseName: String) -> String {
        let trimmed = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBase = (trimmed.isEmpty ? "VJDeck" : trimmed)
            .replacingOccurrences(of: #"\s+\d+$"#, with: "", options: .regularExpression)
        return "\(cleanBase) \(syphonSuffix)"
    }

    // MARK: - Frame Access (Display-link threads)

    nonisolated func copyLatestPixelBuffer() -> CVPixelBuffer? {
        frameStore.copyLatestPixelBuffer()
    }

    nonisolated var hasLatestFrame: Bool {
        frameStore.hasLatestFrame
    }

    #if VJDECK_TESTING
    func setStateForTesting(isAvailable: Bool, pixelBuffer: CVPixelBuffer?, pageTitle: String = "Test Browser") {
        self.pageTitle = pageTitle
        frameStore.store(pixelBuffer)
        self.isAvailable = isAvailable
        if let pixelBuffer {
            self.state = .live(
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer)
            )
        } else {
            self.state = isAvailable ? .waitingForSource : .idle
        }
    }
    #endif

    // MARK: - Lifecycle

    func activate() {
        isAvailable = true
        if state == .idle {
            state = .waitingForSource
        }
        if isSyphonEnabled {
            startSyphonServer()
        }
        startWatchTimer()
    }

    func attach(to webView: WKWebView) {
        observedWebView = webView
        scanAndAttachMirrorLayer()
    }

    func detach(from webView: WKWebView) {
        guard observedWebView === webView else { return }
        detachLayer()
        observedWebView = nil
    }

    func updateExpectedSource(width: Int, height: Int, hasSource: Bool, corsBlocked: Bool) {
        isCORSBlocked = corsBlocked
        hasActiveSource = hasSource && !corsBlocked && width > 0 && height > 0
        expectedSurfaceSize = hasActiveSource ? (width, height) : (0, 0)

        if corsBlocked {
            detachLayer()
            frameStore.store(nil)
            state = .corsBlocked
            return
        }

        if !hasActiveSource {
            detachLayer()
            frameStore.store(nil)
            if isAvailable {
                state = .waitingForSource
            }
            return
        }

        if let layer = attachedLayer {
            let matchesCurrent: Bool
            if let webView = observedWebView,
               let surface = WebBrowserIOSurfaceExtractor.extractSurface(from: layer.contents) {
                matchesCurrent = WebBrowserMirrorLayerMatcher.matches(
                    layerFrame: layer.frame,
                    pageZoom: webView.pageZoom,
                    surfaceWidth: IOSurfaceGetWidth(surface),
                    surfaceHeight: IOSurfaceGetHeight(surface),
                    surfacePixelFormat: IOSurfaceGetPixelFormat(surface),
                    expectedWidth: expectedSurfaceSize.width,
                    expectedHeight: expectedSurfaceSize.height
                )
            } else {
                matchesCurrent = false
            }

            if matchesCurrent {
                processLayerContents(layer.contents)
            } else {
                detachLayer()
                scanAndAttachMirrorLayer()
            }
        } else {
            scanAndAttachMirrorLayer()
        }
    }

    func deactivate() {
        stopWatchTimer()
        detachLayer()
        observedWebView = nil
        expectedSurfaceSize = (0, 0)
        hasActiveSource = false
        isCORSBlocked = false
        stopSyphonServer()
        frameStore.store(nil)
        state = .idle
        isAvailable = false
    }

    // MARK: - Layer Discovery & Observation

    private func startWatchTimer() {
        stopWatchTimer()
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.watchTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchTimer = timer
    }

    private func stopWatchTimer() {
        watchTimer?.invalidate()
        watchTimer = nil
    }

    private func watchTick() {
        let clients = syphonLock.withLock { syphonService?.hasClients ?? false }
        if syphonHasClients != clients {
            syphonHasClients = clients
        }

        guard isAvailable, hasActiveSource, let webView = observedWebView, let rootLayer = webView.layer else {
            return
        }

        if let current = attachedLayer {
            let stillValid: Bool
            if isLayer(current, descendantOf: rootLayer) {
                if let surface = WebBrowserIOSurfaceExtractor.extractSurface(from: current.contents) {
                    stillValid = WebBrowserMirrorLayerMatcher.matches(
                        layerFrame: current.frame,
                        pageZoom: webView.pageZoom,
                        surfaceWidth: IOSurfaceGetWidth(surface),
                        surfaceHeight: IOSurfaceGetHeight(surface),
                        surfacePixelFormat: IOSurfaceGetPixelFormat(surface),
                        expectedWidth: expectedSurfaceSize.width,
                        expectedHeight: expectedSurfaceSize.height
                    )
                } else {
                    stillValid = true
                }
            } else {
                stillValid = false
            }
            if stillValid {
                return
            }
            detachLayer()
        }

        scanAndAttachMirrorLayer()
    }

    private func scanAndAttachMirrorLayer() {
        guard hasActiveSource,
              let webView = observedWebView,
              let rootLayer = webView.layer else {
            return
        }

        let zoom = webView.pageZoom
        guard let mirrorLayer = findMirrorLayer(
            in: rootLayer,
            pageZoom: zoom,
            expectedWidth: expectedSurfaceSize.width,
            expectedHeight: expectedSurfaceSize.height
        ) else {
            return
        }

        if mirrorLayer === attachedLayer {
            return
        }

        detachLayer()
        attachedLayer = mirrorLayer
        contentsObservation = mirrorLayer.observe(\.contents, options: [.initial, .new]) { [weak self] layer, _ in
            let contents = layer.contents
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.processLayerContents(contents)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.processLayerContents(contents)
                }
            }
        }
    }

    private func detachLayer() {
        contentsObservation?.invalidate()
        contentsObservation = nil
        attachedLayer = nil
        textureCache.removeAll()
    }

    private func findMirrorLayer(
        in layer: CALayer,
        pageZoom: CGFloat,
        expectedWidth: Int,
        expectedHeight: Int
    ) -> CALayer? {
        if let surface = WebBrowserIOSurfaceExtractor.extractSurface(from: layer.contents) {
            let w = IOSurfaceGetWidth(surface)
            let h = IOSurfaceGetHeight(surface)
            let fmt = IOSurfaceGetPixelFormat(surface)
            if WebBrowserMirrorLayerMatcher.matches(
                layerFrame: layer.frame,
                pageZoom: pageZoom,
                surfaceWidth: w,
                surfaceHeight: h,
                surfacePixelFormat: fmt,
                expectedWidth: expectedWidth,
                expectedHeight: expectedHeight
            ) {
                return layer
            }
        }
        for sub in layer.sublayers ?? [] {
            if let found = findMirrorLayer(
                in: sub,
                pageZoom: pageZoom,
                expectedWidth: expectedWidth,
                expectedHeight: expectedHeight
            ) {
                return found
            }
        }
        return nil
    }

    private func isLayer(_ candidate: CALayer, descendantOf root: CALayer) -> Bool {
        var current: CALayer? = candidate
        while let layer = current {
            if layer === root { return true }
            current = layer.superlayer
        }
        return false
    }

    // MARK: - Zero-Copy GPU Publishing

    private func processLayerContents(_ contents: Any?) {
        guard isAvailable, hasActiveSource else { return }
        guard let surface = WebBrowserIOSurfaceExtractor.extractSurface(from: contents) else { return }

        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return }

        // Publish zero-copy CVPixelBuffer to Decks & Master Output
        if let pixelBuffer = WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface) {
            frameStore.store(pixelBuffer)
        }

        // Publish zero-copy MTLTexture directly to Syphon
        if isSyphonEnabled,
           let syphon = syphonLock.withLock({ syphonService }),
           let texture = metalTexture(for: surface),
           let commandBuffer = commandQueue?.makeCommandBuffer() {
            syphon.publishFrame(texture: texture, commandBuffer: commandBuffer, flipped: true)
            commandBuffer.commit()
        }

        let nextState: CaptureState = .live(width: width, height: height)
        if state != nextState {
            state = nextState
        }
    }

    private func metalTexture(for surface: IOSurfaceRef) -> MTLTexture? {
        guard let device else { return nil }
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        let surfaceFormat = IOSurfaceGetPixelFormat(surface)
        guard let pixelFormat = WebBrowserIOSurfaceExtractor.metalPixelFormat(for: surfaceFormat) else {
            return nil
        }

        let surfaceID = IOSurfaceGetID(surface)
        if surfaceID != 0,
           let cached = textureCache[surfaceID],
           cached.width == width,
           cached.height == height,
           cached.pixelFormat == pixelFormat {
            return cached
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else {
            return nil
        }

        if surfaceID != 0 {
            if textureCache.count >= 4 {
                textureCache.removeAll()
            }
            textureCache[surfaceID] = texture
        }
        return texture
    }

    // MARK: - Syphon Management

    private func startSyphonServer() {
        guard let device else { return }
        let name = Self.resolvedSyphonName(baseName: AppSettings.shared.syphonBaseName)
        syphonServerName = name

        syphonLock.lock()
        let old = syphonService
        let service = SyphonOutputService(device: device)
        service.start(name: name)
        syphonService = service
        syphonLock.unlock()

        old?.stop()
    }

    private func stopSyphonServer() {
        syphonLock.lock()
        let old = syphonService
        syphonService = nil
        syphonLock.unlock()

        old?.stop()
        textureCache.removeAll()
        syphonHasClients = false
    }
}
