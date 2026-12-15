import CoreVideo
import Foundation
import Metal
import QuartzCore
import os

/// Opt-in frame timing for one renderer. Launch with VJDECK_FRAME_STATS=1 to
/// log a summary every 10 s under the VJDeck FrameStats category. Without it,
/// `make` returns nil, so a renderer pays only its nil checks.
///
/// Per frame, on the render thread: `begin` with the interval the renderer
/// aims for, `present` once it holds a drawable, then `commit` just before
/// committing the frame's command buffer.
final class FrameStats: @unchecked Sendable {
    static let isEnabled = ProcessInfo.processInfo.environment["VJDECK_FRAME_STATS"] == "1"
    private static let logger = Logger(subsystem: "VJDeck", category: "FrameStats")
    private static let window: CFTimeInterval = 10
    private static let namesLock = NSLock()
    nonisolated(unsafe) private static var counts: [String: Int] = [:]

    /// Numbers renderers of one kind in creation order, e.g. "Deck preview 2".
    static func make(_ kind: String) -> FrameStats? {
        guard isEnabled else { return nil }
        namesLock.lock()
        defer { namesLock.unlock() }
        let number = counts[kind, default: 0] + 1
        counts[kind] = number
        return FrameStats(name: "\(kind) \(number)")
    }

    private let name: String
    // Render thread only.
    private var windowStart: CFTimeInterval = 0
    private var encodeStart: CFTimeInterval = 0
    private var period: CFTimeInterval = 0
    private var frames = 0
    private var encodeTimes: [Double] = []
    private var source: ObjectIdentifier?
    private var sourceFrames = 0
    private var sourceSize = (width: 0, height: 0)
    // Metal's handler threads append under the lock.
    private let lock = NSLock()
    private var presentTimes: [CFTimeInterval] = []
    private var unshown = 0
    private var gpuTimes: [Double] = []
    private var lastPresent: CFTimeInterval = 0

    private init(name: String) {
        self.name = name
    }

    /// A frame is about to render. `period` is the interval it aims for: the
    /// display's refresh period or the renderer's cap, whichever is longer.
    func begin(period: CFTimeInterval) {
        let now = CACurrentMediaTime()
        if windowStart == 0 {
            windowStart = now
        } else if now - windowStart >= Self.window {
            log(seconds: now - windowStart)
            windowStart = now
        }
        self.period = period
        frames += 1
    }

    /// The frame holds its drawable; encoding starts now.
    func present(_ drawable: MTLDrawable) {
        encodeStart = CACurrentMediaTime()
        drawable.addPresentedHandler { [self] drawable in
            let time = drawable.presentedTime
            lock.lock()
            if time > 0 { presentTimes.append(time) } else { unshown += 1 }
            lock.unlock()
        }
    }

    /// Call before committing the frame's command buffer.
    func commit(_ commandBuffer: MTLCommandBuffer) {
        encodeTimes.append((CACurrentMediaTime() - encodeStart) * 1000)
        commandBuffer.addCompletedHandler { [self] buffer in
            guard buffer.status == .completed else { return }
            let gpu = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            lock.lock()
            gpuTimes.append(gpu)
            lock.unlock()
        }
    }

    /// Counts the frames a deck's decoder delivered.
    func source(_ pixelBuffer: CVPixelBuffer?) {
        guard let pixelBuffer else { return }
        let id = ObjectIdentifier(pixelBuffer)
        guard id != source else { return }
        source = id
        sourceFrames += 1
        sourceSize = (CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer))
    }

    private func log(seconds: CFTimeInterval) {
        lock.lock()
        let presents = presentTimes.sorted()
        let previous = lastPresent
        lastPresent = presents.last ?? lastPresent
        let missed = unshown
        let gpu = gpuTimes
        presentTimes.removeAll(keepingCapacity: true)
        gpuTimes.removeAll(keepingCapacity: true)
        unshown = 0
        lock.unlock()

        let summary = Self.summary(presents: presents, previous: previous, period: period)
        var line = "\(name): \(frames) frames in \(Self.format(seconds, digits: 1)) s, aiming at "
            + "\(Self.format(period * 1000, digits: 2)) ms; present interval p50/p95/p99 "
            + summary.intervals.map { Self.format($0 * 1000, digits: 2) }.joined(separator: "/")
            + " ms, \(summary.drops) drops (> 1.5 × period), \(missed) not shown; CPU encode p50/p95 "
            + Self.percentiles(encodeTimes, [0.5, 0.95]) + " ms; GPU p50/p95/p99 "
            + Self.percentiles(gpu, [0.5, 0.95, 0.99]) + " ms"
        if sourceFrames > 0 {
            line += "; \(sourceFrames) new source frames, \(sourceSize.width) × \(sourceSize.height)"
        }
        line += "; thermal \(Self.thermalState())"
        Self.logger.notice("\(line, privacy: .public)")
        frames = 0
        encodeTimes.removeAll(keepingCapacity: true)
        sourceFrames = 0
    }

    /// Present intervals at p50, p95 and p99, and how many exceed 1.5 periods.
    /// `previous` is the last present of the window before, or 0.
    static func summary(presents: [CFTimeInterval], previous: CFTimeInterval,
                        period: CFTimeInterval) -> (intervals: [Double], drops: Int) {
        var intervals: [Double] = []
        var last = previous
        for time in presents {
            if last > 0 { intervals.append(time - last) }
            last = time
        }
        let drops = intervals.count(where: { $0 > period * 1.5 })
        intervals.sort()
        return ([0.5, 0.95, 0.99].map { nearestRank(intervals, $0) }, drops)
    }

    /// The ceil(p · n)-th smallest value, or 0 without values.
    static func nearestRank(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[max(0, min(sorted.count - 1, rank - 1))]
    }

    private static func percentiles(_ values: [Double], _ ps: [Double]) -> String {
        let sorted = values.sorted()
        return ps.map { format(nearestRank(sorted, $0), digits: 2) }.joined(separator: "/")
    }

    private static func format(_ value: Double, digits: Int) -> String {
        String(format: "%.\(digits)f", value)
    }

    private static func thermalState() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}
