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

/// Lock-protected, actor-independent store for the latest zero-copy browser frames
/// (`IOSurface`-backed `CVPixelBuffer`) keyed per tab ID, plus a pinned primary tab
/// for Master Output and Syphon. Display-link render threads read directly without
/// crossing `@MainActor`.
final class WebBrowserSharedFrameStore: @unchecked Sendable {
    static let shared = WebBrowserSharedFrameStore()

    private let lock = NSLock()
    private var framesByTabID: [UUID: CVPixelBuffer] = [:]
    private var primaryTabID: UUID?
    private var fallbackBuffer: CVPixelBuffer?

    func setPrimaryTabID(_ tabID: UUID?) {
        lock.lock()
        primaryTabID = tabID
        lock.unlock()
    }

    func store(_ buffer: CVPixelBuffer?, for tabID: UUID) {
        lock.lock()
        if let buffer {
            framesByTabID[tabID] = buffer
        } else {
            framesByTabID.removeValue(forKey: tabID)
        }
        lock.unlock()
    }

    func storeFallback(_ buffer: CVPixelBuffer?) {
        lock.lock()
        fallbackBuffer = buffer
        lock.unlock()
    }

    func removeTab(_ tabID: UUID) {
        lock.lock()
        framesByTabID.removeValue(forKey: tabID)
        if primaryTabID == tabID {
            primaryTabID = nil
        }
        lock.unlock()
    }

    func clearAll() {
        lock.lock()
        framesByTabID.removeAll()
        primaryTabID = nil
        fallbackBuffer = nil
        lock.unlock()
    }

    /// Returns the latest zero-copy frame for a specific browser tab (used by Deck 1~4
    /// and the per-tab GPU preview sidebar). If `tabID` is `nil`, returns the pinned
    /// primary tab's frame (used by Master Output).
    func copyLatestPixelBuffer(for tabID: UUID? = nil) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        if let tabID {
            return framesByTabID[tabID] ?? fallbackBuffer
        }
        if let primaryTabID, let buffer = framesByTabID[primaryTabID] {
            return buffer
        }
        return fallbackBuffer
    }

    func hasLatestFrame(for tabID: UUID? = nil) -> Bool {
        copyLatestPixelBuffer(for: tabID) != nil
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

/// Manages per-tab zero-copy GPU `IOSurface` extraction across all active/routed
/// `WKWebView` tabs simultaneously. Each tab publishes its own `CVPixelBuffer` so
/// multiple tabs can drive different Decks (e.g. Tab 1 → Deck 1, Tab 2 → Deck 2)
/// independently without switching tabs disturbing any live Deck.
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

    private final class TabCaptureSession {
        let tabID: UUID
        weak var webView: WKWebView?
        weak var attachedLayer: CALayer?
        var contentsObservation: NSKeyValueObservation?
        var expectedWidth: Int = 0
        var expectedHeight: Int = 0
        var hasActiveSource = false
        var isCORSBlocked = false
        var state: CaptureState = .waitingForSource

        init(tabID: UUID, webView: WKWebView? = nil) {
            self.tabID = tabID
            self.webView = webView
        }

        func detachLayer() {
            contentsObservation?.invalidate()
            contentsObservation = nil
            attachedLayer = nil
        }
    }

    static let shared = WebBrowserCaptureService()
    nonisolated static let syphonSuffix = "Browser"

    @Published private(set) var isAvailable = false
    /// Per-tab capture states for the browser toolbar.
    @Published private(set) var tabStates: [UUID: CaptureState] = [:]
    /// Per-tab titles for Decks displaying `[Browser] <tab title>`.
    @Published private(set) var tabTitles: [UUID: String] = [:]
    /// Tab IDs currently alive in the browser window.
    @Published private(set) var activeTabIDs: Set<UUID> = []
    /// Active tab ID published to Syphon and Master Output (`Browser` source).
    @Published private(set) var primaryOutputTabID: UUID?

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

    private var sessions: [UUID: TabCaptureSession] = [:]
    private var watchTimer: Timer?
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

    func state(for tabID: UUID) -> CaptureState {
        tabStates[tabID] ?? (isAvailable ? .waitingForSource : .idle)
    }

    func title(for tabID: UUID?) -> String {
        if let tabID, let t = tabTitles[tabID], !t.isEmpty {
            return t
        }
        return pageTitle
    }

    // MARK: - Frame Access (Display-link threads)

    nonisolated func copyLatestPixelBuffer(for tabID: UUID? = nil) -> CVPixelBuffer? {
        frameStore.copyLatestPixelBuffer(for: tabID)
    }

    nonisolated var hasLatestFrame: Bool {
        frameStore.hasLatestFrame(for: nil)
    }

    #if VJDECK_TESTING
    func setStateForTesting(
        isAvailable: Bool,
        pixelBuffer: CVPixelBuffer?,
        pageTitle: String = "Test Browser",
        tabID: UUID? = nil
    ) {
        self.pageTitle = pageTitle
        if let tabID {
            if isAvailable {
                activeTabIDs.insert(tabID)
                tabTitles[tabID] = pageTitle
                frameStore.store(pixelBuffer, for: tabID)
                if primaryOutputTabID == nil {
                    primaryOutputTabID = tabID
                    frameStore.setPrimaryTabID(tabID)
                }
                if let pixelBuffer {
                    tabStates[tabID] = .live(
                        width: CVPixelBufferGetWidth(pixelBuffer),
                        height: CVPixelBufferGetHeight(pixelBuffer)
                    )
                } else {
                    tabStates[tabID] = .waitingForSource
                }
            } else {
                activeTabIDs.remove(tabID)
                tabTitles.removeValue(forKey: tabID)
                tabStates.removeValue(forKey: tabID)
                frameStore.removeTab(tabID)
            }
        } else {
            if isAvailable {
                frameStore.storeFallback(pixelBuffer)
            } else {
                activeTabIDs.removeAll()
                tabTitles.removeAll()
                tabStates.removeAll()
                primaryOutputTabID = nil
                frameStore.clearAll()
            }
        }
        self.isAvailable = isAvailable
    }
    #endif

    // MARK: - Window Lifecycle

    func activate() {
        isAvailable = true
        for (id, session) in sessions where session.state == .idle {
            setTabState(.waitingForSource, for: session)
            tabStates[id] = .waitingForSource
        }
        if isSyphonEnabled {
            startSyphonServer()
        }
        startWatchTimer()
    }

    func deactivate() {
        stopWatchTimer()
        for session in sessions.values {
            session.detachLayer()
        }
        sessions.removeAll()
        tabStates.removeAll()
        tabTitles.removeAll()
        activeTabIDs.removeAll()
        primaryOutputTabID = nil
        stopSyphonServer()
        frameStore.clearAll()
        isAvailable = false
    }

    // MARK: - Per-Tab Lifecycle

    func registerTab(_ tabID: UUID, title: String) {
        activeTabIDs.insert(tabID)
        tabTitles[tabID] = title
        let session = sessions[tabID] ?? {
            let s = TabCaptureSession(tabID: tabID)
            sessions[tabID] = s
            return s
        }()
        if tabStates[tabID] == nil || (isAvailable && tabStates[tabID] == .idle) {
            let next: CaptureState = isAvailable ? .waitingForSource : .idle
            session.state = next
            tabStates[tabID] = next
        }
        if primaryOutputTabID == nil {
            setPrimaryOutputTab(tabID)
        }
    }

    func updateTitle(_ title: String, for tabID: UUID) {
        tabTitles[tabID] = title
        if primaryOutputTabID == tabID {
            pageTitle = title
        }
    }

    func setPrimaryOutputTab(_ tabID: UUID?) {
        primaryOutputTabID = tabID
        frameStore.setPrimaryTabID(tabID)
        if let tabID, let title = tabTitles[tabID] {
            pageTitle = title
        } else {
            pageTitle = "Web Browser"
        }
        // Publish latest surface of newly pinned primary tab to Syphon right away.
        if let tabID, let session = sessions[tabID], let layer = session.attachedLayer {
            processLayerContents(layer.contents, for: session)
        }
    }

    func attach(webView: WKWebView, for tabID: UUID) {
        activeTabIDs.insert(tabID)
        let session = sessions[tabID] ?? {
            let s = TabCaptureSession(tabID: tabID, webView: webView)
            sessions[tabID] = s
            return s
        }()

        if session.webView !== webView {
            session.detachLayer()
            frameStore.store(nil, for: tabID)
            session.webView = webView
            if isAvailable && !session.hasActiveSource {
                setTabState(.waitingForSource, for: session)
            }
        }
        scanAndAttachMirrorLayer(for: session)
    }

    func detach(webView: WKWebView, for tabID: UUID) {
        guard let session = sessions[tabID], session.webView === webView else { return }
        session.detachLayer()
        session.webView = nil
    }

    func removeTab(_ tabID: UUID) {
        if let session = sessions.removeValue(forKey: tabID) {
            session.detachLayer()
        }
        activeTabIDs.remove(tabID)
        tabStates.removeValue(forKey: tabID)
        tabTitles.removeValue(forKey: tabID)
        frameStore.removeTab(tabID)
        if primaryOutputTabID == tabID {
            primaryOutputTabID = nil
            frameStore.setPrimaryTabID(nil)
        }
    }

    func updateExpectedSource(
        for tabID: UUID,
        width: Int,
        height: Int,
        hasSource: Bool,
        corsBlocked: Bool
    ) {
        let session = sessions[tabID] ?? {
            let s = TabCaptureSession(tabID: tabID)
            sessions[tabID] = s
            return s
        }()

        session.isCORSBlocked = corsBlocked
        session.hasActiveSource = hasSource && !corsBlocked && width > 0 && height > 0
        session.expectedWidth = session.hasActiveSource ? width : 0
        session.expectedHeight = session.hasActiveSource ? height : 0

        if corsBlocked {
            session.detachLayer()
            frameStore.store(nil, for: tabID)
            setTabState(.corsBlocked, for: session)
            return
        }

        if !session.hasActiveSource {
            session.detachLayer()
            frameStore.store(nil, for: tabID)
            if isAvailable {
                setTabState(.waitingForSource, for: session)
            }
            return
        }

        if let layer = session.attachedLayer {
            let matchesCurrent: Bool
            if let webView = session.webView,
               let surface = WebBrowserIOSurfaceExtractor.extractSurface(from: layer.contents) {
                matchesCurrent = WebBrowserMirrorLayerMatcher.matches(
                    layerFrame: layer.frame,
                    pageZoom: webView.pageZoom,
                    surfaceWidth: IOSurfaceGetWidth(surface),
                    surfaceHeight: IOSurfaceGetHeight(surface),
                    surfacePixelFormat: IOSurfaceGetPixelFormat(surface),
                    expectedWidth: session.expectedWidth,
                    expectedHeight: session.expectedHeight
                )
            } else {
                matchesCurrent = false
            }

            if matchesCurrent {
                processLayerContents(layer.contents, for: session)
            } else {
                session.detachLayer()
                scanAndAttachMirrorLayer(for: session)
            }
        } else {
            scanAndAttachMirrorLayer(for: session)
        }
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

        guard isAvailable else { return }

        for session in sessions.values {
            guard session.hasActiveSource,
                  let webView = session.webView,
                  let rootLayer = webView.layer else {
                continue
            }

            if let current = session.attachedLayer {
                let stillValid: Bool
                if isLayer(current, descendantOf: rootLayer) {
                    if let surface = WebBrowserIOSurfaceExtractor.extractSurface(from: current.contents) {
                        stillValid = WebBrowserMirrorLayerMatcher.matches(
                            layerFrame: current.frame,
                            pageZoom: webView.pageZoom,
                            surfaceWidth: IOSurfaceGetWidth(surface),
                            surfaceHeight: IOSurfaceGetHeight(surface),
                            surfacePixelFormat: IOSurfaceGetPixelFormat(surface),
                            expectedWidth: session.expectedWidth,
                            expectedHeight: session.expectedHeight
                        )
                    } else {
                        stillValid = true
                    }
                } else {
                    stillValid = false
                }
                if stillValid {
                    continue
                }
                session.detachLayer()
            }

            scanAndAttachMirrorLayer(for: session)
        }
    }

    private func scanAndAttachMirrorLayer(for session: TabCaptureSession) {
        guard session.hasActiveSource,
              let webView = session.webView,
              let rootLayer = webView.layer else {
            return
        }

        let zoom = webView.pageZoom
        guard let mirrorLayer = findMirrorLayer(
            in: rootLayer,
            pageZoom: zoom,
            expectedWidth: session.expectedWidth,
            expectedHeight: session.expectedHeight
        ) else {
            return
        }

        if mirrorLayer === session.attachedLayer {
            return
        }

        session.detachLayer()
        session.attachedLayer = mirrorLayer
        let tabID = session.tabID
        session.contentsObservation = mirrorLayer.observe(\.contents, options: [.initial, .new]) { [weak self] layer, _ in
            let contents = layer.contents
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, let liveSession = self.sessions[tabID] else { return }
                    self.processLayerContents(contents, for: liveSession)
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, let liveSession = self.sessions[tabID] else { return }
                    self.processLayerContents(contents, for: liveSession)
                }
            }
        }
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

    private func processLayerContents(_ contents: Any?, for session: TabCaptureSession) {
        guard isAvailable, session.hasActiveSource else { return }
        guard let surface = WebBrowserIOSurfaceExtractor.extractSurface(from: contents) else { return }

        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return }

        // Publish zero-copy CVPixelBuffer into this tab's slot (Decks + Preview + Master Output)
        if let pixelBuffer = WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface) {
            frameStore.store(pixelBuffer, for: session.tabID)
        }

        // Publish zero-copy MTLTexture to Syphon if this tab is the pinned primary output tab
        if primaryOutputTabID == session.tabID,
           isSyphonEnabled,
           let syphon = syphonLock.withLock({ syphonService }),
           let texture = metalTexture(for: surface),
           let commandBuffer = commandQueue?.makeCommandBuffer() {
            syphon.publishFrame(texture: texture, commandBuffer: commandBuffer, flipped: true)
            commandBuffer.commit()
        }

        setTabState(.live(width: width, height: height), for: session)
    }

    private func setTabState(_ next: CaptureState, for session: TabCaptureSession) {
        if session.state != next {
            session.state = next
            tabStates[session.tabID] = next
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
