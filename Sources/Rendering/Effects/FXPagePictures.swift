import Foundation
import IOSurface
import Metal
import QuartzCore
import Synchronization

/// A web page's picture for one frame.
struct FXPagePicture {
    let texture: MTLTexture
    /// Another for each picture of any page, so a page that stands still costs its reader nothing.
    let revision: UInt64
}

/// The pages' pictures by effect, for the decks and Master, which read them on their render threads.
/// `FXPageModel` says which effect shows which page.
final class FXPageStore: @unchecked Sendable {
    static let shared = FXPageStore()

    private let lock = NSLock()
    private var feeds: [UUID: FXPageFeed] = [:]
    /// When the pages were last told to draw, and the time from one frame of theirs to the next.
    private var frame: (start: CFTimeInterval, period: CFTimeInterval) = (0, 0)

    func setFeeds(_ feeds: [UUID: FXPageFeed]) {
        lock.withLock { self.feeds = feeds }
    }

    func setFrame(start: CFTimeInterval, period: CFTimeInterval) {
        lock.withLock { frame = (start, period) }
    }

    /// The pictures of the pages that the chain's steps show in a frame of this size, by effect.
    /// A page that has drawn none is left out.
    func pictures(for chain: FXChain, width: Int, height: Int, device: MTLDevice,
                  now: CFTimeInterval = CACurrentMediaTime()) -> [UUID: FXPagePicture] {
        guard chain.showsPages else { return [:] }
        let (feeds, frame) = lock.withLock { (self.feeds, self.frame) }
        // Decks and Master draw at different points of one refresh. All of them take the picture that
        // had come when the pages were told to draw the next one, so none sees one come in the middle
        // of it: each output then shows every picture once.
        var moment = now
        if frame.period > 0, now > frame.start {
            moment = frame.start + ((now - frame.start) / frame.period).rounded(.down) * frame.period
        }
        var pictures: [UUID: FXPagePicture] = [:]
        for step in chain.steps {
            guard let page = step.page, let feed = feeds[page.id] else { continue }
            let density = min(Float(width) / page.size.x, Float(height) / page.size.y) * page.scale
            pictures[page.id] = feed.picture(at: moment, density: density, device: device, now: now)
        }
        return pictures
    }
}

/// The last pictures of one page. The browser adds them on the main thread.
final class FXPageFeed: @unchecked Sendable {
    private struct Shot {
        let surface: IOSurfaceRef
        let time: CFTimeInterval
        let revision: UInt64
    }

    /// The one shown, one that has come since, and one more for when the browser is late.
    private static let kept = 3
    /// The browser draws into a few surfaces in turn.
    private static let maxTextures = 8

    private let lock = NSLock()
    /// Newest first.
    private var shots: [Shot] = []
    private var textures: [IOSurfaceID: MTLTexture] = [:]
    private var isBlankNow = false
    private var askedAt = -CFTimeInterval.infinity
    private var density: Float = 0
    private var isResting = true
    /// Called on a render thread when a page that rests is asked for.
    private let wake: @Sendable () -> Void

    private static let revisions = Atomic<UInt64>(0)

    init(wake: @escaping @Sendable () -> Void = {}) {
        self.wake = wake
    }

    // MARK: The page's side

    /// A picture the page has drawn. Handed on without a copy: the browser draws into two or three
    /// surfaces in turn, and into this one again two pictures on, held or not. An output that reads it
    /// has finished by then, unless the GPU is behind: that frame may show some of the later picture.
    func add(_ surface: IOSurfaceRef, at time: CFTimeInterval = CACurrentMediaTime()) {
        let revision = Self.revisions.wrappingAdd(1, ordering: .relaxed).newValue
        lock.lock()
        defer { lock.unlock() }
        guard !isBlankNow else { return }
        if let last = shots.first?.surface,
           IOSurfaceGetWidth(last) != IOSurfaceGetWidth(surface) || IOSurfaceGetHeight(last) != IOSurfaceGetHeight(surface) {
            textures.removeAll()
        }
        shots.insert(Shot(surface: surface, time: time, revision: revision), at: 0)
        if shots.count > Self.kept { shots.removeLast() }
    }

    /// While set the page shows nothing, and what it draws is left out.
    var isBlank: Bool {
        get { lock.withLock { isBlankNow } }
        set {
            lock.withLock {
                isBlankNow = newValue
                if newValue { forget() }
            }
        }
    }

    /// The page stops drawing: when it is asked for again, it must not start with an old picture.
    func rest() {
        lock.withLock {
            isResting = true
            forget()
        }
    }

    /// Under the lock.
    private func forget() {
        shots.removeAll()
        textures.removeAll()
    }

    func wasAsked(since time: CFTimeInterval) -> Bool {
        lock.withLock { askedAt >= time }
    }

    /// The finest density asked for since this was last read, 0 for none.
    func takeDensity() -> Float {
        lock.withLock {
            defer { density = 0 }
            return density
        }
    }

    // MARK: The readers' side

    /// The newest picture that had come by `moment`, or the oldest kept. `density` is how many of the
    /// frame's pixels a CSS pixel covers.
    func picture(at moment: CFTimeInterval, density: Float, device: MTLDevice, now: CFTimeInterval) -> FXPagePicture? {
        lock.lock()
        defer { lock.unlock() }
        askedAt = max(askedAt, now)
        self.density = max(self.density, density)
        if isResting {
            isResting = false
            wake()
        }
        guard let shot = shots.first(where: { $0.time <= moment }) ?? shots.last else { return nil }
        let id = IOSurfaceGetID(shot.surface)
        if let texture = textures[id] { return FXPagePicture(texture: texture, revision: shot.revision) }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: IOSurfaceGetWidth(shot.surface), height: IOSurfaceGetHeight(shot.surface),
            mipmapped: false
        )
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor, iosurface: shot.surface, plane: 0) else { return nil }
        if textures.count >= Self.maxTextures { textures.removeAll() }
        // It holds the surface, so no other can take the ID meanwhile.
        textures[id] = texture
        return FXPagePicture(texture: texture, revision: shot.revision)
    }
}

/// How finely a page is drawn: device pixels for a CSS pixel, a few steps apart, at least as fine as
/// it is shown. Its letters are then sharp when it is enlarged, and one shown small costs less. Each
/// step makes the page draw all of itself again, so it is taken once the size has stood still.
struct FXPageDensity {
    static let steps: [Float] = [0.5, 0.75, 1, 1.5, 2, 3]
    /// The most pixels a page is drawn with, those of a 4K picture, unless its own size takes more.
    static let maxPixels: Float = 3840 * 2160
    /// How long a page must be shown larger, or smaller, before it is drawn so.
    static let growth: CFTimeInterval = 0.2, shrinkage: CFTimeInterval = 2

    private(set) var value: Float = 1
    private var wanted: (value: Float, since: CFTimeInterval)?

    static func step(for shown: Float, width: Int, height: Int) -> Float {
        let limit = max(1, (maxPixels / Float(width * height)).squareRoot())
        // Enlarged by a few percent nobody sees it.
        let step = steps.first { $0 * 1.05 >= shown } ?? steps[steps.count - 1]
        return step <= limit ? step : steps.last { $0 <= limit } ?? 1
    }

    /// The page has another size. One that is now too large for `value` must not be drawn so until it
    /// has been shown a while. True when `value` has changed.
    mutating func limit(width: Int, height: Int) -> Bool {
        let step = Self.step(for: value, width: width, height: height)
        guard step < value else { return false }
        value = step
        wanted = nil
        return true
    }

    /// `shown` is the density it was shown at since the last call, 0 while it was not. True when
    /// `value` has changed.
    mutating func update(shown: Float, width: Int, height: Int, at now: CFTimeInterval) -> Bool {
        guard shown > 0 else { return false }
        let step = Self.step(for: shown, width: width, height: height)
        guard step != value else {
            wanted = nil
            return false
        }
        if wanted?.value != step { wanted = (step, now) }
        guard let wanted, now - wanted.since >= (step > value ? Self.growth : Self.shrinkage) else { return false }
        value = step
        self.wanted = nil
        return true
    }
}
