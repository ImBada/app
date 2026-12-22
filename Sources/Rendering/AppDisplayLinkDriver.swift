import SwiftUI
import Metal
import QuartzCore

/// AppKit owns the display-to-screen association while rendering remains off
/// the main thread. At most one render can be queued per driver, preventing a
/// slow frame from building an unbounded callback backlog.
///
/// The display links fire on `DisplayLinkThread`, not the main run loop, so deck
/// playback, Syphon and the master output keep the display's cadence while the
/// main thread is busy (starting Chromium when the Web Browser first opens,
/// building a window, a long layout pass).
final class AppDisplayLinkDriver: NSObject, @unchecked Sendable {
    private let callback: (DisplayRefresh) -> Void
    private let renderQueue: DispatchQueue
    private let renderQueueKey = DispatchSpecificKey<UInt8>()
    private let stateLock = NSLock()
    private var displayLink: CADisplayLink?
    private var boundScreen: NSScreen?
    private var renderScheduled = false
    private var refresh = DisplayRefresh(target: 0, period: 0, index: 0, rate: 0)
    /// Shared by the drivers bound to one screen. A view's link moves between
    /// screens by itself, so it counts alone.
    private var refreshCount = DisplayRefreshCount()
    private var invalidated = false

    convenience init(label: String, callback: @escaping () -> Void) {
        self.init(label: label, frameCallback: { _ in callback() })
    }

    /// For drawing that moves with time: the callback gets the time its frame will be shown.
    convenience init(label: String, frameCallback: @escaping (CFTimeInterval) -> Void) {
        self.init(label: label, timedCallback: { target, _ in frameCallback(target) })
    }

    /// Also passes the display's refresh period, for `FrameStats`.
    convenience init(label: String, timedCallback: @escaping (CFTimeInterval, CFTimeInterval) -> Void) {
        self.init(label: label, refreshCallback: { timedCallback($0.target, $0.period) })
    }

    /// Also passes which refresh it is, for views that skip some.
    init(label: String, refreshCallback: @escaping (DisplayRefresh) -> Void) {
        self.callback = refreshCallback
        self.renderQueue = DispatchQueue(label: label, qos: .userInteractive)
        self.renderQueue.setSpecific(key: renderQueueKey, value: 1)
    }

    @MainActor
    func start(for view: NSView) {
        install(
            view.displayLink(target: self, selector: #selector(displayLinkDidFire(_:))),
            boundScreen: nil
        )
    }

    @MainActor
    func start(for screen: NSScreen) {
        rebind(to: screen)
    }

    @MainActor
    func rebind(to screen: NSScreen) {
        stateLock.lock()
        guard !invalidated else {
            stateLock.unlock()
            return
        }
        if boundScreen === screen, displayLink != nil {
            stateLock.unlock()
            return
        }
        if let previousLink = displayLink {
            DisplayLinkThread.shared.perform { previousLink.invalidate() }
        }
        displayLink = nil
        boundScreen = nil
        stateLock.unlock()

        install(
            screen.displayLink(target: self, selector: #selector(displayLinkDidFire(_:))),
            boundScreen: screen
        )
    }

    func stop(waitForRender: Bool = false) {
        stateLock.lock()
        let shouldInvalidate = !invalidated
        invalidated = true
        if let link = displayLink {
            // Queued under the lock, so it runs after the link's own add.
            DisplayLinkThread.shared.perform { link.invalidate() }
        }
        displayLink = nil
        boundScreen = nil
        stateLock.unlock()

        guard shouldInvalidate else { return }
        // FFmpeg teardown needs a drained callback queue, while view teardown
        // uses its own invalidation/session guards and must never block main on
        // CAMetalLayer.nextDrawable().
        if waitForRender, DispatchQueue.getSpecific(key: renderQueueKey) == nil {
            renderQueue.sync {}
        }
    }

    @MainActor
    private func install(_ link: CADisplayLink, boundScreen: NSScreen?) {
        stateLock.lock()
        guard !invalidated, displayLink == nil else {
            stateLock.unlock()
            link.invalidate()
            return
        }
        displayLink = link
        self.boundScreen = boundScreen
        refreshCount = boundScreen.map(DisplayRefreshCount.shared(for:)) ?? DisplayRefreshCount()
        // Queued under the lock, so a stop() that takes this link queues its
        // invalidation after the add.
        DisplayLinkThread.shared.perform {
            link.add(to: .current, forMode: .common)
        }
        stateLock.unlock()
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        stateLock.lock()
        guard !invalidated, displayLink === link else {
            stateLock.unlock()
            return
        }
        // A render still waiting on the queue draws for this frame, not the
        // one that scheduled it.
        refresh = refreshCount.refresh(target: link.targetTimestamp, period: link.targetTimestamp - link.timestamp)
        guard !renderScheduled else {
            stateLock.unlock()
            return
        }
        renderScheduled = true
        stateLock.unlock()

        renderQueue.async { [weak self] in
            self?.runScheduledRender()
        }
    }

    private func runScheduledRender() {
        stateLock.lock()
        let shouldRender = !invalidated
        let refresh = refresh
        stateLock.unlock()

        if shouldRender {
            callback(refresh)
        }

        stateLock.lock()
        renderScheduled = false
        stateLock.unlock()
    }
}

/// The one thread every `AppDisplayLinkDriver` link fires on. Its callbacks only
/// record the target time and queue a render, so one thread serves them all.
/// Links are added and invalidated on it, in the order they were queued.
private final class DisplayLinkThread: @unchecked Sendable {
    static let shared = DisplayLinkThread()

    private let runLoop: CFRunLoop

    private init() {
        let ready = DispatchSemaphore(value: 0)
        let box = RunLoopBox()
        let thread = Thread {
            box.runLoop = CFRunLoopGetCurrent()
            // A run loop with no source returns at once; the port keeps it running
            // while no display link is installed.
            RunLoop.current.add(NSMachPort(), forMode: .default)
            ready.signal()
            while true {
                RunLoop.current.run()
            }
        }
        thread.name = "com.bada.VJDeck.display-link"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        runLoop = box.runLoop!
    }

    func perform(_ block: @escaping () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    private final class RunLoopBox: @unchecked Sendable {
        var runLoop: CFRunLoop?
    }
}

/// One refresh of a display.
struct DisplayRefresh: Equatable {
    /// When a frame drawn now will appear on screen (`CADisplayLink.targetTimestamp`,
    /// in `CACurrentMediaTime` seconds).
    let target: CFTimeInterval
    let period: CFTimeInterval
    /// Counts up by one each refresh, the same for every driver bound to one screen.
    let index: Int
    /// Whole refreshes per second: 59.94 Hz counts as 60.
    let rate: Int

    /// Whether a view limited to `fps` draws on this refresh. Views on one display agree on it
    /// whenever they started: at 120 Hz, 60 fps views all take the same half, and a 30 fps one
    /// takes refreshes the others draw on too. A view busy on its refresh waits for the next
    /// one that starts a frame, since drawing on the refresh between would keep it there.
    func startsFrame(fps: Int) -> Bool {
        rate <= fps || index * fps % rate < fps
    }
}

/// Numbers a display's refreshes. Only `DisplayLinkThread` counts.
final class DisplayRefreshCount: @unchecked Sendable {
    @MainActor private static var byDisplay: [CGDirectDisplayID: DisplayRefreshCount] = [:]

    private var last = DisplayRefresh(target: 0, period: 0, index: 0, rate: 0)
    /// Averaged, so that a period's jitter does not change the rate.
    private var averagePeriod: CFTimeInterval = 0

    @MainActor
    static func shared(for screen: NSScreen) -> DisplayRefreshCount {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            return DisplayRefreshCount()
        }
        if let count = byDisplay[id] { return count }
        let count = DisplayRefreshCount()
        byDisplay[id] = count
        return count
    }

    /// The refresh `target` belongs to: the last one for another link on the same refresh.
    func refresh(target: CFTimeInterval, period: CFTimeInterval) -> DisplayRefresh {
        guard period > 0 else { return DisplayRefresh(target: target, period: period, index: last.index, rate: 0) }
        let passed = last.period > 0 ? Int(((target - last.target) / period).rounded()) : 1
        // A link still on an earlier refresh does not move the count back.
        guard passed > 0 else {
            return DisplayRefresh(target: target, period: period, index: last.index + passed, rate: last.rate)
        }
        if abs(period - averagePeriod) > averagePeriod * 0.1 {
            averagePeriod = period
        } else {
            averagePeriod += (period - averagePeriod) * 0.05
        }
        last = DisplayRefresh(target: target, period: period, index: last.index + passed,
                              rate: Int((1 / averagePeriod).rounded()))
        return last
    }
}

/// Keeps display-link throttling on a stable target timeline instead of
/// anchoring each frame to the previous callback's jittered timestamp.
struct DisplayLinkFrameThrottle {
    private var nextRenderTime: Double = 0

    mutating func reset() {
        nextRenderTime = 0
    }

    mutating func shouldRender(at now: Double, interval: Double) -> Bool {
        let tolerance = min(0.0015, interval * 0.1)

        if nextRenderTime == 0 {
            nextRenderTime = now + interval
            return true
        }

        guard now + tolerance >= nextRenderTime else { return false }

        repeat {
            nextRenderTime += interval
        } while nextRenderTime <= now

        return true
    }
}
