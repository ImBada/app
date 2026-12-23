import Darwin
import QuartzCore

/// Plays an offline engine as an output device would: calls its render callback every buffer period,
/// on a real-time thread as a device's. An ordinary thread's sleeps end up to tens of milliseconds
/// late on a busy machine such as CI's, and the audio clock would jump by as much.
final class RealTimePump: @unchecked Sendable {
    private let lock = NSLock()
    private var isRunning = true
    private var output: [Float] = []
    private var late: [(due: CFTimeInterval, rendered: CFTimeInterval)] = []
    private let done = DispatchSemaphore(value: 0)

    init(_ engine: PCMAudioEngine, frames: Int = 512) {
        let period = Double(frames) / 44_100
        let thread = Thread { [self] in
            Self.makeThisThreadRealTime(period: period)
            var next = CACurrentMediaTime()
            while lock.withLock({ isRunning }) {
                let buffer = engine.renderOffline(frameCount: frames)
                let rendered = CACurrentMediaTime()
                lock.withLock {
                    output += buffer
                    if rendered - next > Self.lateness { late.append((next, rendered)) }
                }
                next += period
                // The same clock as `CACurrentMediaTime`.
                mach_wait_until(Self.ticks(next))
            }
            done.signal()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// All it played since the start, or since the last `peak()`.
    @discardableResult
    func stop() -> [Float] {
        let wasRunning = lock.withLock {
            defer { isRunning = false }
            return isRunning
        }
        if wasRunning { done.wait() }
        return lock.withLock { output }
    }

    /// The loudest sample since the last call.
    func peak() -> Float {
        lock.withLock {
            defer { output = [] }
            return output.map(abs).max() ?? 0
        }
    }

    /// Whether a render due by `end` came late, and only after `start`: the audio clock then held,
    /// and jumped once it came, as no real output's does.
    func stalled(from start: CFTimeInterval, to end: CFTimeInterval) -> Bool {
        lock.withLock { late.contains { $0.due <= end && $0.rendered >= start } }
    }

    private static let lateness = 0.005

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private static func ticks(_ seconds: CFTimeInterval) -> UInt64 {
        UInt64(seconds * 1e9 * Double(timebase.denom) / Double(timebase.numer))
    }

    private static func makeThisThreadRealTime(period: Double) {
        var policy = thread_time_constraint_policy_data_t(
            period: UInt32(ticks(period)), computation: UInt32(ticks(period / 4)),
            constraint: UInt32(ticks(period / 2)), preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout.size(ofValue: policy) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(pthread_mach_thread_np(pthread_self()),
                                  thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
        if result != KERN_SUCCESS { print("[Pump] No real-time thread: \(result)") }
    }
}
