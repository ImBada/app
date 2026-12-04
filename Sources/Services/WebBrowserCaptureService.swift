import AppKit
import Combine
import CoreVideo
import Foundation
import IOSurface
import Metal

/// Source element type mirrored directly from Chromium's GPU texture into VJDeck.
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

/// Zero-copy helpers for the `IOSurfaceRef` frames Chromium (CEF) hands over from
/// `OnAcceleratedPaint`: Metal pixel-format mapping and `CVPixelBuffer` wrapping.
enum WebBrowserIOSurfaceExtractor {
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

/// Publishes per-tab zero-copy GPU frames pushed by each Chromium (CEF) tab's hidden
/// shared-texture mirror. Each tab publishes its own `CVPixelBuffer` so multiple tabs
/// can drive different Decks (e.g. Tab 1 → Deck 1, Tab 2 → Deck 2) independently
/// without switching tabs disturbing any live Deck.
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
        var hasActiveSource = false
        var isCORSBlocked = false
        var state: CaptureState = .waitingForSource
        /// Last surface CEF delivered while a source was active; replayed when this tab
        /// becomes the pinned Syphon output. Cleared whenever the source goes away.
        /// It is CEF's pooled buffer, so a replay can show a newer frame (zero-copy trade-off,
        /// see `deliverExternalIOSurface`).
        var lastSurface: IOSurfaceRef?

        init(tabID: UUID) {
            self.tabID = tabID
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
    private var syphonClientPollTimer: Timer?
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
        startSyphonClientPolling()
    }

    func deactivate() {
        stopSyphonClientPolling()
        // Drops every retained CEF surface (`lastSurface`) along with the sessions.
        sessions.removeAll()
        textureCache.removeAll()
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
        if isAvailable,
           let tabID,
           let session = sessions[tabID],
           session.hasActiveSource,
           let surface = session.lastSurface {
            processSurface(surface, for: session)
        }
    }

    func removeTab(_ tabID: UUID) {
        sessions.removeValue(forKey: tabID)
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

        if corsBlocked {
            clearFrame(for: session)
            setTabState(.corsBlocked, for: session)
            return
        }

        if !session.hasActiveSource {
            clearFrame(for: session)
            if isAvailable {
                setTabState(.waitingForSource, for: session)
            }
        }
        // With an active source, frames arrive via `deliverExternalIOSurface`.
    }

    private func clearFrame(for session: TabCaptureSession) {
        session.lastSurface = nil
        frameStore.store(nil, for: session.tabID)
    }

    // MARK: - Syphon Client Polling

    private func startSyphonClientPolling() {
        stopSyphonClientPolling()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSyphonClientState()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        syphonClientPollTimer = timer
    }

    private func stopSyphonClientPolling() {
        syphonClientPollTimer?.invalidate()
        syphonClientPollTimer = nil
    }

    private func refreshSyphonClientState() {
        let clients = syphonLock.withLock { syphonService?.hasClients ?? false }
        if syphonHasClients != clients {
            syphonHasClients = clients
        }
    }

    // MARK: - Zero-Copy GPU Publishing

    /// Direct zero-copy `IOSurface` handoff from CEF `OnAcceleratedPaint`.
    ///
    /// Intentional trade-off: CEF documents this surface as pooled and valid only during the
    /// callback (clients should copy it into a texture they own). It is published as-is instead,
    /// and Decks, Master Output and Syphon read it later, to avoid a GPU copy per frame. If
    /// Chromium reuses the buffer while it is still being read, an output frame can tear or
    /// briefly show another frame's pixels.
    func deliverExternalIOSurface(_ surface: IOSurfaceRef, for tabID: UUID) {
        guard isAvailable, let session = sessions[tabID], session.hasActiveSource else { return }
        session.lastSurface = surface
        processSurface(surface, for: session)
    }

    private func processSurface(_ surface: IOSurfaceRef, for session: TabCaptureSession) {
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
