import Foundation

/// How the player reads libav's timestamps.
enum LibavTime {
    static let noPTS = Int64(bitPattern: UInt64(0x8000000000000000))
    static let tolerance = 1.0 / Double(AV_TIME_BASE)

    /// The container's start time, which the player shows as 0.
    static func timelineStart(in format: UnsafeMutablePointer<AVFormatContext>) -> Double {
        let start = format.pointee.start_time
        return start == noPTS ? 0 : Double(start) / Double(AV_TIME_BASE)
    }

    static func correctedTimestamp(_ seconds: Double) -> Double {
        // Container start_time is rounded to microseconds. Preserve actual
        // negative preroll, but keep a rounded first frame on the zero origin.
        seconds < 0 && seconds >= -tolerance ? 0 : seconds
    }
}
