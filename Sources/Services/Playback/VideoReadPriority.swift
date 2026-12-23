import Darwin
import os
import QuartzCore

/// Video that plays has its disk before sound that is decoded ahead. On a slow disk, a sound read
/// at full speed would keep the frames of every deck playing from that disk from coming in time.
///
/// All decks share it. How fast a disk is does not have to be known.
enum VideoReadPriority {
    typealias Volume = dev_t

    /// A read that took this long waited for a disk: from memory or an SSD it takes a fraction.
    private static let slowRead = 0.004
    /// A disk with too much to do ends slow reads more often than this.
    private static let memory = 0.25
    private static let lastShort = OSAllocatedUnfairLock(initialState: [Volume: Double]())

    /// The disk a file is on.
    static func volume(of url: URL) -> Volume? {
        var info = stat()
        return stat(url.path, &info) == 0 ? info.st_dev : nil
    }

    /// A deck's video read its next packet, `framesAhead` of `capacity` frames being decoded ahead.
    /// Short of frames without slow reads, it is the decoder that is slow, and waiting would not help it.
    static func videoDidRead(from volume: Volume?, in duration: Double, framesAhead: Int, of capacity: Int) {
        #if VJDECK_TESTING
        if let volume { readsForTesting.withLock { $0[volume, default: 0] += 1 } }
        #endif
        guard let volume, duration >= slowRead, framesAhead < capacity / 2 else { return }
        let now = CACurrentMediaTime()
        lastShort.withLock { $0[volume] = max($0[volume] ?? 0, now) }
    }

    /// Whether a deck's video is short of frames for this disk, now or a moment ago.
    static func isVideoShort(on volume: Volume?) -> Bool {
        guard let volume, let last = lastShort.withLock({ $0[volume] }) else { return false }
        return CACurrentMediaTime() - last < memory
    }

    #if VJDECK_TESTING
    static let readsForTesting = OSAllocatedUnfairLock(initialState: [Volume: Int]())
    /// Until reset.
    static func keepVideoShortForTesting(on volume: Volume) { lastShort.withLock { $0[volume] = .infinity } }
    static func resetForTesting() { lastShort.withLock { $0 = [:] } }
    #endif
}
