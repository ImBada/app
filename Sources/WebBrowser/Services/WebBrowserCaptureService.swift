import AppKit
import Combine
import CoreVideo
import Foundation
import IOSurface

/// Source element type taken directly from Chromium's GPU textures into VJDeck.
enum WebBrowserSourceMode: String, CaseIterable, Identifiable {
    /// The active `<video>` element at its full native `videoWidth × videoHeight`, from the engine
    /// export (VJDeck's CEF build).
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
/// (`IOSurface`-backed `CVPixelBuffer`) keyed per tab ID. Display-link render threads
/// read directly without crossing `@MainActor`.
///
/// Engine-exported frames (VJDeck's CEF build) arrive on CEF's capture thread right after the GPU
/// finished them, so their arrival time wobbles by a few ms around the reading views' vsync. A view
/// that took "the latest" would then show some video frames twice and skip the next. Instead those
/// frames are kept in a short queue with their capture time, which lies on the display grid of the
/// compositor that drew them, and a view asking for its vsync gets the frame due then
/// (`WebBrowserExportPacer`). defaults `webBrowserVideoExportPacing` = NO reads the latest instead.
final class WebBrowserSharedFrameStore: @unchecked Sendable {
    static let shared = WebBrowserSharedFrameStore()

    private let lock = NSLock()
    private var framesByTabID: [UUID: CVPixelBuffer] = [:]
    private var previewAtlasByTabID: [UUID: CVPixelBuffer] = [:]
    /// Tabs whose engine-exported frames are taken (the tab has an active source). Set on the main
    /// actor; checked under the lock by the capture thread, so a frame arriving after the source went
    /// away cannot bring a cleared frame back.
    private var exportAcceptingTabIDs: Set<UUID> = []
    /// Size last announced to the main actor per tab, so exported frames hop there only on changes.
    private var exportAnnouncedSize: [UUID: SIMD2<Int32>] = [:]
    private var pacers: [UUID: WebBrowserExportPacer] = [:]
    /// The last exported frame that arrived while its tab was not accepting. A frame requested when a
    /// Deck connects (a paused video's refresh) can land before the main actor turns acceptance on;
    /// it is published then instead of being lost. Only for registered tabs: a frame that arrives
    /// after its tab closed (before the tab's export stopped) is dropped, not kept until `clearAll`.
    private var heldExports: [UUID: (buffer: CVPixelBuffer, captureTimestamp: Int64, arrival: CFTimeInterval)] = [:]
    /// Tabs alive in the browser window (`registerTab` … `removeTab` / `clearAll`).
    private var registeredTabIDs: Set<UUID> = []
    private var pacingEnabled = true
    private let pacingObserver = WebBrowserExportPacingObserver()

    init() {
        pacingObserver.onChange = { [weak self] enabled in
            guard let self else { return }
            self.lock.lock()
            self.pacingEnabled = enabled
            self.lock.unlock()
        }
        pacingObserver.start()
    }

    func registerTab(_ tabID: UUID) {
        lock.lock()
        registeredTabIDs.insert(tabID)
        lock.unlock()
    }

    func store(_ buffer: CVPixelBuffer?, for tabID: UUID) {
        lock.lock()
        // Mirror frames (Canvas mode) or a clear replace any engine-exported frames still queued.
        // The tab's state then follows the mirror's size, so the export announces its size again
        // when a video takes over.
        let dropped = pacers.removeValue(forKey: tabID)
        exportAnnouncedSize.removeValue(forKey: tabID)
        let replaced: CVPixelBuffer?
        if let buffer {
            replaced = framesByTabID.updateValue(buffer, forKey: tabID)
        } else {
            replaced = framesByTabID.removeValue(forKey: tabID)
        }
        lock.unlock()
        // Released after the lock: an exported frame's lease goes back to Chromium.
        withExtendedLifetime((dropped, replaced)) {}
    }

    /// Returns the size of a held frame published now (see `heldExports`), else nil.
    @discardableResult
    func setAcceptsExportedFrames(_ accepts: Bool, for tabID: UUID) -> (width: Int, height: Int)? {
        lock.lock()
        let held = heldExports.removeValue(forKey: tabID)
        var released: [Any] = []
        var published: (width: Int, height: Int)?
        if accepts {
            if exportAcceptingTabIDs.insert(tabID).inserted, let held, CACurrentMediaTime() - held.arrival < 1 {
                published = insertExportedFrameLocked(
                    held.buffer, captureTimestamp: held.captureTimestamp, arrival: held.arrival,
                    for: tabID, released: &released
                )
            }
        } else {
            exportAcceptingTabIDs.remove(tabID)
            exportAnnouncedSize.removeValue(forKey: tabID)
            if let pacer = pacers.removeValue(forKey: tabID) { released.append(pacer) }
        }
        lock.unlock()
        // Released after the lock: their leases go back to Chromium.
        withExtendedLifetime((released, held)) {}
        return published
    }

    /// Stores an engine-exported frame (any thread). Returns the frame's size when it differs from
    /// the size last announced for the tab, and nil when unchanged or not accepted.
    func storeExportedFrame(
        _ buffer: CVPixelBuffer,
        captureTimestamp: Int64,
        for tabID: UUID
    ) -> (width: Int, height: Int)? {
        let arrival = CACurrentMediaTime()
        var released: [Any] = []
        lock.lock()
        var changed: (width: Int, height: Int)?
        if exportAcceptingTabIDs.contains(tabID) {
            changed = insertExportedFrameLocked(
                buffer, captureTimestamp: captureTimestamp, arrival: arrival, for: tabID, released: &released
            )
        } else if registeredTabIDs.contains(tabID),
                  let replaced = heldExports.updateValue((buffer, captureTimestamp, arrival), forKey: tabID) {
            released.append(replaced.buffer)
        }
        lock.unlock()
        withExtendedLifetime(released) {}
        return changed
    }

    private func insertExportedFrameLocked(
        _ buffer: CVPixelBuffer,
        captureTimestamp: Int64,
        arrival: CFTimeInterval,
        for tabID: UUID,
        released: inout [Any]
    ) -> (width: Int, height: Int)? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let size = SIMD2<Int32>(Int32(clamping: width), Int32(clamping: height))
        if let replaced = framesByTabID.updateValue(buffer, forKey: tabID) { released.append(replaced) }
        let pacer = pacers[tabID] ?? {
            let p = WebBrowserExportPacer()
            pacers[tabID] = p
            return p
        }()
        released.append(contentsOf: pacer.add(buffer, captureTime: Double(captureTimestamp) / 1_000_000, arrival: arrival) as [Any])
        guard exportAnnouncedSize[tabID] != size else { return nil }
        exportAnnouncedSize[tabID] = size
        return (width, height)
    }

    /// The tab's export stopped because nothing shows the tab: drops its queued exported frames,
    /// keeping only the latest (a tab shown again starts from it, not from an empty frame).
    func releaseQueuedExportFrames(for tabID: UUID) {
        lock.lock()
        let dropped = pacers.removeValue(forKey: tabID)
        lock.unlock()
        withExtendedLifetime(dropped) {}
    }

    func storePreviewAtlas(_ buffer: CVPixelBuffer?, for tabID: UUID) {
        lock.lock()
        if let buffer {
            previewAtlasByTabID[tabID] = buffer
        } else {
            previewAtlasByTabID.removeValue(forKey: tabID)
        }
        lock.unlock()
    }

    func copyLatestPreviewAtlasPixelBuffer(for tabID: UUID) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return previewAtlasByTabID[tabID]
    }

    func removeTab(_ tabID: UUID) {
        lock.lock()
        registeredTabIDs.remove(tabID)
        framesByTabID.removeValue(forKey: tabID)
        previewAtlasByTabID.removeValue(forKey: tabID)
        exportAcceptingTabIDs.remove(tabID)
        exportAnnouncedSize.removeValue(forKey: tabID)
        let dropped = (pacers.removeValue(forKey: tabID), heldExports.removeValue(forKey: tabID))
        lock.unlock()
        withExtendedLifetime(dropped) {}
    }

    func clearAll() {
        lock.lock()
        registeredTabIDs.removeAll()
        framesByTabID.removeAll()
        previewAtlasByTabID.removeAll()
        exportAcceptingTabIDs.removeAll()
        exportAnnouncedSize.removeAll()
        let dropped = (pacers, heldExports)
        pacers.removeAll()
        heldExports.removeAll()
        lock.unlock()
        withExtendedLifetime(dropped) {}
    }

    /// Returns the latest zero-copy frame for a browser tab (used by the Decks and the
    /// per-tab GPU previews).
    func copyLatestPixelBuffer(for tabID: UUID) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return framesByTabID[tabID]
    }

    /// The frame for a view presenting at `vsync`: for engine-exported frames the one due then
    /// (see `WebBrowserExportPacer`), otherwise the latest.
    func copyPixelBuffer(for tabID: UUID, vsync: CFTimeInterval?) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        if pacingEnabled, let vsync, let pacer = pacers[tabID],
           let paced = pacer.frame(forVsync: vsync, now: CACurrentMediaTime()) {
            return paced
        }
        return framesByTabID[tabID]
    }
}

/// Picks engine-exported frames by time instead of arrival. Used under the frame store's lock.
///
/// Each frame's capture time (microseconds since the export's first frame) comes from the
/// compositor's frame times, so it lies on that display's refresh grid. `minOffset` maps it onto the
/// local clock as the earliest arrival seen; `jitter` is how much later frames arrive (p99). A view
/// asking for vsync V takes the newest frame whose grid time is at least `threshold` before V. The
/// threshold covers the delivery jitter plus how far ahead of V views draw (so the frame has
/// arrived), and is then pushed to half a grid step away from the frames' phase relative to V: small
/// timing noise can no longer flip between two frames. Views on the same display therefore step one
/// video frame per refresh whenever the compositor captured one per refresh.
final class WebBrowserExportPacer {
    private struct Frame {
        let buffer: CVPixelBuffer
        let captureTime: Double
    }

    private static let maxQueued = 5
    private static let historyCount = 120

    private var frames: [Frame] = []       // oldest first
    private var offsets: [Double] = []     // arrival − capture time, ring
    private var offsetIndex = 0
    private var minOffset = Double.infinity
    private var jitter = 0.004
    private var deltas: [Double] = []      // capture time steps, ring
    private var deltaIndex = 0
    private var period = 1.0 / 60
    private var lead = 0.0                 // how far ahead of their vsync views draw (decaying max)
    private var framesSinceStats = 0

    /// Adds a frame; returns the frames dropped from the queue (release them outside the lock).
    func add(_ buffer: CVPixelBuffer, captureTime: Double, arrival: CFTimeInterval) -> [CVPixelBuffer] {
        if let last = frames.last {
            let delta = captureTime - last.captureTime
            if delta <= 0 || delta > 1 {
                // A new capture session (retarget) restarts the capture clock.
                resetClock()
                let dropped = frames.map(\.buffer)
                frames.removeAll()
                frames.append(Frame(buffer: buffer, captureTime: captureTime))
                record(offset: arrival - captureTime)
                return dropped
            }
            record(delta: delta)
        }
        record(offset: arrival - captureTime)
        frames.append(Frame(buffer: buffer, captureTime: captureTime))
        var dropped: [CVPixelBuffer] = []
        while frames.count > Self.maxQueued { dropped.append(frames.removeFirst().buffer) }
        return dropped
    }

    func frame(forVsync vsync: CFTimeInterval, now: CFTimeInterval) -> CVPixelBuffer? {
        guard frames.count >= 2, minOffset.isFinite else { return frames.last?.buffer }
        lead = max(vsync - now, lead - 0.0002)
        let base = jitter + max(0, lead) + 0.001
        let t = period
        // Phase of the frames' grid times relative to this vsync (circular mean).
        var sx = 0.0, sy = 0.0
        for f in frames {
            let x = vsync - (f.captureTime + minOffset)
            let a = 2 * Double.pi * x / t
            sx += cos(a); sy += sin(a)
        }
        var phase = atan2(sy, sx) / (2 * Double.pi) * t
        if phase < 0 { phase += t }
        // Thresholds sit half a step away from the grid: phase − t/2 (mod t), raised past `base`.
        var anchor = (phase - t / 2).truncatingRemainder(dividingBy: t)
        if anchor < 0 { anchor += t }
        let threshold = anchor + max(0, ((base - anchor) / t).rounded(.up)) * t
        for f in frames.reversed() where vsync - (f.captureTime + minOffset) >= threshold {
            return f.buffer
        }
        return frames.first?.buffer
    }

    private func resetClock() {
        offsets.removeAll(); offsetIndex = 0; minOffset = .infinity
        deltas.removeAll(); deltaIndex = 0
    }

    private func record(offset: Double) {
        if offsets.count < Self.historyCount { offsets.append(offset) } else { offsets[offsetIndex] = offset }
        offsetIndex = (offsetIndex + 1) % Self.historyCount
        framesSinceStats += 1
        if offset < minOffset || framesSinceStats >= 30 {
            framesSinceStats = 0
            let sorted = offsets.sorted()
            minOffset = sorted[0]
            jitter = min(0.012, sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.99))] - minOffset)
            if deltas.count >= 8 {
                // The grid step: the smallest regular capture interval (8–50 ms).
                let ds = deltas.sorted()
                period = min(0.05, max(0.004, ds[ds.count / 10]))
            }
        }
    }

    private func record(delta: Double) {
        if deltas.count < Self.historyCount { deltas.append(delta) } else { deltas[deltaIndex] = delta }
        deltaIndex = (deltaIndex + 1) % Self.historyCount
    }
}

/// Watches defaults `webBrowserVideoExportPacing` (also changes from `defaults write`).
private final class WebBrowserExportPacingObserver: NSObject {
    static let key = "webBrowserVideoExportPacing"
    var onChange: ((Bool) -> Void)?

    func start() {
        onChange?(Self.currentValue())
        UserDefaults.standard.addObserver(self, forKeyPath: Self.key, options: [], context: nil)
    }

    private static func currentValue() -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        onChange?(Self.currentValue())
    }
}

/// Zero-copy helper for the `IOSurfaceRef` frames Chromium (CEF) hands over from
/// `OnAcceleratedPaint`.
enum WebBrowserIOSurfaceExtractor {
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

    /// Copies a borrowed CEF `OnAcceleratedPaint` `IOSurfaceRef` into an app-owned Metal-compatible
    /// `CVPixelBuffer` synchronously during the paint callback so Chromium can safely recycle its
    /// pooled surface without tearing or cross-frame corruption in the preview atlas.
    static func copyToOwnedPixelBuffer(_ surface: IOSurfaceRef) -> CVPixelBuffer? {
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return nil }

        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var dstBuffer: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &dstBuffer
        )
        guard createStatus == kCVReturnSuccess, let dst = dstBuffer else { return nil }

        guard IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess else { return nil }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }

        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        guard let dstBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let srcBase = IOSurfaceGetBaseAddress(surface)
        let srcBytesPerRow = IOSurfaceGetBytesPerRow(surface)
        let dstBytesPerRow = CVPixelBufferGetBytesPerRow(dst)
        let copyBytesPerRow = min(width * 4, min(srcBytesPerRow, dstBytesPerRow))
        guard copyBytesPerRow > 0 else { return nil }

        if srcBytesPerRow == dstBytesPerRow && copyBytesPerRow == srcBytesPerRow {
            memcpy(dstBase, srcBase, srcBytesPerRow * height)
        } else {
            for row in 0..<height {
                memcpy(
                    dstBase.advanced(by: row * dstBytesPerRow),
                    srcBase.advanced(by: row * srcBytesPerRow),
                    copyBytesPerRow
                )
            }
        }
        return dst
    }
}

/// Publishes per-tab zero-copy GPU frames pushed by each Chromium (CEF) tab: its videos' engine
/// export or its hidden shared-texture canvas mirror. Each tab publishes its own `CVPixelBuffer`
/// so multiple tabs can drive different Decks (e.g. Tab 1 → Deck 1, Tab 2 → Deck 2) independently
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
        /// The source mode of the tracker's last report. Mirror frames are taken only in Canvas mode:
        /// a mirror popup can still paint after the page switched to Video mode (`window.close()` does
        /// not guarantee it closes), and such a frame would cover the export's frame of a paused video.
        var sourceMode: WebBrowserSourceMode = .video
        var isCORSBlocked = false
        var isPreviewAtlasActive = false
        var state: CaptureState = .waitingForSource
        /// Bumped by every source report; a deferred clear (`clearFrameSoon`) runs only if unchanged.
        var sourceReportGeneration = 0

        init(tabID: UUID) {
            self.tabID = tabID
        }
    }

    static let shared = WebBrowserCaptureService()

    @Published private(set) var isAvailable = false
    /// Per-tab capture states for the browser toolbar.
    @Published private(set) var tabStates: [UUID: CaptureState] = [:]
    /// Per-tab titles for Decks displaying `[Browser] <tab title>`.
    @Published private(set) var tabTitles: [UUID: String] = [:]
    /// Tab IDs currently alive in the browser window.
    @Published private(set) var activeTabIDs: Set<UUID> = []

    private var sessions: [UUID: TabCaptureSession] = [:]
    nonisolated private let frameStore = WebBrowserSharedFrameStore.shared

    func state(for tabID: UUID) -> CaptureState {
        tabStates[tabID] ?? (isAvailable ? .waitingForSource : .idle)
    }

    func title(for tabID: UUID) -> String {
        if let t = tabTitles[tabID], !t.isEmpty {
            return t
        }
        return "Web Browser"
    }

    #if VJDECK_TESTING
    func setStateForTesting(
        isAvailable: Bool,
        pixelBuffer: CVPixelBuffer?,
        pageTitle: String = "Test Browser",
        tabID: UUID? = nil
    ) {
        if let tabID {
            if isAvailable {
                activeTabIDs.insert(tabID)
                tabTitles[tabID] = pageTitle
                frameStore.registerTab(tabID)
                frameStore.store(pixelBuffer, for: tabID)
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
        } else if !isAvailable {
            activeTabIDs.removeAll()
            tabTitles.removeAll()
            tabStates.removeAll()
            frameStore.clearAll()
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
    }

    func deactivate() {
        sessions.removeAll()
        tabStates.removeAll()
        tabTitles.removeAll()
        activeTabIDs.removeAll()
        frameStore.clearAll()
        isAvailable = false
    }

    // MARK: - Per-Tab Lifecycle

    func registerTab(_ tabID: UUID, title: String) {
        activeTabIDs.insert(tabID)
        tabTitles[tabID] = title
        frameStore.registerTab(tabID)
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
    }

    func updateTitle(_ title: String, for tabID: UUID) {
        tabTitles[tabID] = title
    }

    func removeTab(_ tabID: UUID) {
        sessions.removeValue(forKey: tabID)
        activeTabIDs.remove(tabID)
        tabStates.removeValue(forKey: tabID)
        tabTitles.removeValue(forKey: tabID)
        frameStore.removeTab(tabID)
    }

    func updateExpectedSource(
        for tabID: UUID,
        width: Int,
        height: Int,
        hasSource: Bool,
        corsBlocked: Bool,
        mode: WebBrowserSourceMode
    ) {
        let session = sessions[tabID] ?? {
            let s = TabCaptureSession(tabID: tabID)
            sessions[tabID] = s
            return s
        }()

        session.sourceMode = mode
        session.isCORSBlocked = corsBlocked
        session.hasActiveSource = hasSource && !corsBlocked && width > 0 && height > 0
        session.sourceReportGeneration &+= 1

        if corsBlocked {
            clearFrame(for: session)
            setTabState(.corsBlocked, for: session)
            return
        }

        if !session.hasActiveSource {
            clearFrameSoon(for: session)
            if isAvailable {
                setTabState(.waitingForSource, for: session)
            }
        } else if let size = frameStore.setAcceptsExportedFrames(true, for: tabID) {
            noteExportedFrameSize(width: size.width, height: size.height, for: tabID)
        }
        // With an active source, frames arrive via `deliverExportedFrame` (a video, engine export)
        // or `deliverExternalIOSurface` (a canvas, mirror; taken in Canvas mode only).
    }

    /// The page's source went away for good (navigation): clears the tab's frame now.
    func clearSource(for tabID: UUID) {
        updateExpectedSource(for: tabID, width: 0, height: 0, hasSource: false, corsBlocked: false, mode: .video)
        if let session = sessions[tabID] { clearFrame(for: session) }
    }

    /// How long Decks and Master keep a tab's last frame after its source went away. A page that
    /// swaps its <video> for a new element reports no source until the new one has a frame (a few
    /// vsyncs); clearing at once blanked the Decks and Master Output for that long.
    static let sourceLossHoldSeconds: TimeInterval = 0.2

    private func clearFrame(for session: TabCaptureSession) {
        frameStore.setAcceptsExportedFrames(false, for: session.tabID)
        frameStore.store(nil, for: session.tabID)
    }

    /// Stops taking frames now but keeps the last one on screen for `sourceLossHoldSeconds`, unless a
    /// new source is reported meanwhile.
    private func clearFrameSoon(for session: TabCaptureSession) {
        frameStore.setAcceptsExportedFrames(false, for: session.tabID)
        let tabID = session.tabID
        let generation = session.sourceReportGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sourceLossHoldSeconds) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let current = self.sessions[tabID], current === session,
                      current.sourceReportGeneration == generation, !current.hasActiveSource else { return }
                self.frameStore.store(nil, for: tabID)
            }
        }
    }

    // MARK: - Zero-Copy GPU Publishing

    /// Direct zero-copy `IOSurface` handoff from CEF `OnAcceleratedPaint`.
    ///
    /// Intentional trade-off: CEF documents this surface as pooled and valid only during the
    /// callback (clients should copy it into a texture they own). It is published as-is instead,
    /// and Decks and Master Output read it later, to avoid a GPU copy per frame. If
    /// Chromium reuses the buffer while it is still being read, an output frame can tear or
    /// briefly show another frame's pixels.
    ///
    /// Taken only while the tab's source is a canvas (`TabCaptureSession.sourceMode`). The check runs
    /// right in the frame path: the mirror paints on CEF's UI thread, the main thread.
    func deliverExternalIOSurface(_ surface: IOSurfaceRef, for tabID: UUID) {
        guard isAvailable, let session = sessions[tabID], session.hasActiveSource,
              session.sourceMode == .canvas else { return }
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return }

        // Publish zero-copy CVPixelBuffer into this tab's slot (Decks + Preview + Master Output)
        if let pixelBuffer = WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface) {
            frameStore.store(pixelBuffer, for: session.tabID)
        }

        setTabState(.live(width: width, height: height), for: session)
    }

    /// An engine-exported frame from VJDeck's CEF build, on CEF's capture thread. Stores it without
    /// touching the main actor; only a new size hops there to update the tab's state.
    nonisolated static func deliverExportedFrame(_ pixelBuffer: CVPixelBuffer, captureTimestamp: Int64, for tabID: UUID) {
        guard let size = WebBrowserSharedFrameStore.shared.storeExportedFrame(
            pixelBuffer, captureTimestamp: captureTimestamp, for: tabID
        ) else { return }
        Task { @MainActor in
            shared.noteExportedFrameSize(width: size.width, height: size.height, for: tabID)
        }
    }

    private func noteExportedFrameSize(width: Int, height: Int, for tabID: UUID) {
        guard isAvailable, let session = sessions[tabID], session.hasActiveSource, width > 0, height > 0 else { return }
        setTabState(.live(width: width, height: height), for: session)
    }

    func setPreviewAtlasActive(_ active: Bool, for tabID: UUID) {
        if let session = sessions[tabID] {
            session.isPreviewAtlasActive = active
        }
        if !active {
            frameStore.storePreviewAtlas(nil, for: tabID)
        }
    }

    func deliverPreviewAtlasIOSurface(_ surface: IOSurfaceRef, for tabID: UUID) {
        guard isAvailable, let session = sessions[tabID], session.isPreviewAtlasActive else { return }
        guard let pixelBuffer = WebBrowserIOSurfaceExtractor.copyToOwnedPixelBuffer(surface) else { return }
        frameStore.storePreviewAtlas(pixelBuffer, for: tabID)
    }

    func deliverOwnedPreviewAtlasPixelBuffer(_ pixelBuffer: CVPixelBuffer, for tabID: UUID) {
        guard isAvailable, let session = sessions[tabID], session.isPreviewAtlasActive else { return }
        frameStore.storePreviewAtlas(pixelBuffer, for: tabID)
    }

    func clearPreviewAtlas(for tabID: UUID) {
        sessions[tabID]?.isPreviewAtlasActive = false
        frameStore.storePreviewAtlas(nil, for: tabID)
    }

    private func setTabState(_ next: CaptureState, for session: TabCaptureSession) {
        if session.state != next {
            session.state = next
            tabStates[session.tabID] = next
        }
    }
}
