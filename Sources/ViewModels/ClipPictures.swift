import Combine
import CoreGraphics
import Foundation

/// The pictures of the Clips window: one for each clip in sight, and a strip of them over the whole
/// video for the one under the pointer. Made off the main thread and kept as far as there is room;
/// the first kind on disk too. One for every Clips, so that they share what is kept.
@MainActor
final class ClipPictures {
    struct Key: Hashable {
        let url: URL
        /// Another one at the same place has other pictures.
        var modified: Date?
        /// Nil: its usual one.
        var time: Double?
    }
    struct Frame {
        let time: Double
        let picture: CGImage
    }

    /// Sharp on a Retina display in tiles up to 216 points wide, softer in larger ones: 400 KB each.
    private nonisolated static let size = CGSize(width: 432, height: 243)
    private nonisolated static let stripSize = CGSize(width: 256, height: 144)
    nonisolated static let stripCount = 24
    /// Those in sight stay beyond it: they would only be read again.
    private static let pictureLimit = 160
    private static let stripLimit = 12

    /// Sent after there are more pictures.
    let changes = PassthroughSubject<Void, Never>()
    /// Sent after there is more of the strip.
    let stripChanges = PassthroughSubject<Void, Never>()

    private var pictures: [Key: CGImage] = [:]
    /// The `turn` in which each was last in sight.
    private var lastSeen: [Key: Int] = [:]
    /// Counts what `want` was asked.
    private var turn = 0
    /// By the window that shows them, in order.
    private var shown: [ObjectIdentifier: [Key]] = [:]
    private var inSight: Set<Key> = []
    /// Files without a picture, such as damaged ones. Not tried again until `retry`.
    private var failed: Set<Key> = []
    private var wanted: [Key] = []
    private var reading: Key?
    private var hasTrimmed = false

    private var strips: [Key: [Frame]] = [:]
    private var stripOrder: [Key] = []
    private var finishedStrips: Set<Key> = []
    private var stripKey: Key?
    private var stripOwner: ObjectIdentifier?
    private var stripRequest: StripRequest?

    private let queue = DispatchQueue(label: "com.bada.VJDeck.clip-pictures", qos: .utility)
    private let stripQueue = DispatchQueue(label: "com.bada.VJDeck.clip-strips", qos: .userInitiated)

    /// Nil: only in memory.
    private let store: ClipPictureStore?

    init(store: ClipPictureStore? = nil) {
        self.store = store
    }

    // MARK: - One for each clip

    func picture(_ key: Key) -> CGImage? { pictures[key] }
    func hasFailed(_ key: Key) -> Bool { failed.contains(key) }

    /// The clips in sight in one window, the first ones first. What was wanted there before and is not any
    /// more is left out. The other windows' come after them.
    func want(_ keys: [Key], for owner: AnyObject) {
        turn += 1
        shown[ObjectIdentifier(owner)] = nil
        let all = keys + shown.values.joined()
        if !keys.isEmpty { shown[ObjectIdentifier(owner)] = keys }
        inSight = Set(all)
        for key in inSight where pictures[key] != nil { lastSeen[key] = turn }
        wanted = all.filter { pictures[$0] == nil && !failed.contains($0) }
        readNext()
    }

    /// Files may have come back.
    func retry() { failed = [] }

    private func readNext() {
        guard reading == nil, let key = wanted.first else { return }
        wanted.removeFirst()
        reading = key
        let trims = !hasTrimmed
        hasTrimmed = true
        queue.async { [weak self, store] in
            if trims { store?.trim() }
            let picture = Self.read(key, from: store)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.didRead(picture, for: key) } }
        }
    }

    private nonisolated static func read(_ key: Key, from store: ClipPictureStore?) -> CGImage? {
        guard let store, let modified = key.modified else { return ClipPictureReader.picture(of: key.url, at: key.time, fitting: size) }
        let saved = store.url(of: key.url, modified: modified, time: key.time)
        if let picture = store.picture(at: saved) { return picture }
        let picture = ClipPictureReader.picture(of: key.url, at: key.time, fitting: size)
        if let picture { store.save(picture, to: saved) }
        return picture
    }

    private func didRead(_ picture: CGImage?, for key: Key) {
        reading = nil
        wanted.removeAll { $0 == key }
        if let picture {
            keep(picture, for: key)
        } else {
            failed.insert(key)
        }
        changes.send()
        readNext()
    }

    private func keep(_ picture: CGImage, for key: Key) {
        pictures[key] = picture
        lastSeen[key] = turn
        let excess = pictures.count - Self.pictureLimit
        guard excess > 0 else { return }
        let old = lastSeen.filter { !inSight.contains($0.key) }.sorted { $0.value < $1.value }.prefix(excess)
        for (key, _) in old { (pictures[key], lastSeen[key]) = (nil, nil) }
    }

    // MARK: - The strip

    /// Whether a strip goes on being read, for the thread that reads it.
    private final class StripRequest: @unchecked Sendable {
        private let lock = NSLock()
        private var isCancelled = false
        var isWanted: Bool { lock.withLock { !isCancelled } }
        func cancel() { lock.withLock { isCancelled = true } }
    }

    /// Reads the video's strip, for the pointer over it in a window; nil once that is gone from there. It
    /// can be over another one's by then.
    func wantStrip(of key: Key?, for owner: AnyObject) {
        guard key != nil || stripOwner == ObjectIdentifier(owner) else { return }
        stripOwner = key == nil ? nil : ObjectIdentifier(owner)
        guard key != stripKey else { return }
        stripRequest?.cancel()
        stripRequest = nil
        stripKey = key
        guard let key else { return }
        stripOrder.removeAll { $0 == key }
        stripOrder.append(key)
        while stripOrder.count > Self.stripLimit {
            let old = stripOrder.removeFirst()
            strips[old] = nil
            finishedStrips.remove(old)
        }
        guard !finishedStrips.contains(key) else { return }
        strips[key] = nil
        let request = StripRequest()
        stripRequest = request
        stripQueue.async { [weak self] in
            ClipPictureReader.strip(of: key.url, count: Self.stripCount, fitting: Self.stripSize, isWanted: { request.isWanted }) { _, time, picture in
                let frame = Frame(time: time, picture: picture)
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.didRead(frame, of: key, for: request) } }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finishStrip(of: key, for: request) } }
        }
    }

    private func didRead(_ frame: Frame, of key: Key, for request: StripRequest) {
        guard stripRequest === request else { return }
        strips[key, default: []].append(frame)
        stripChanges.send()
    }

    private func finishStrip(of key: Key, for request: StripRequest) {
        guard stripRequest === request else { return }
        stripRequest = nil
        finishedStrips.insert(key)
    }

    /// The picture at `position` of the video, 0–1, or the nearest one that was read.
    func stripFrame(of key: Key, at position: Double) -> Frame? {
        guard let frames = strips[key], !frames.isEmpty else { return nil }
        let index = Int((position * Double(Self.stripCount)).rounded(.down))
        // They come in order: what is not there yet shows the last one that is.
        return frames[min(max(index, 0), frames.count - 1)]
    }
}
