import Metal
import Foundation

final class SyphonOutputService {
    private let device: MTLDevice
    private var syphonServer: SyphonMetalServer?
    private let serverLock = NSLock()

    /// Tracks all in-use instance numbers across all SyphonOutputService instances.
    /// Prevents race condition when multiple windows restore simultaneously.
    private static let allocLock = NSLock()
    private static var allocatedNumbers: Set<Int> = []

    var isActive: Bool { currentServer() != nil }
    /// Read on the render thread every frame, so it takes the server lock.
    var hasClients: Bool { currentServer()?.hasClients ?? false }
    private(set) var instanceNumber: Int = 0
    /// Whether this service still holds `instanceNumber` in the decks' pool, so it gives it back once.
    private var holdsPoolNumber = false

    init(device: MTLDevice) {
        self.device = device
    }

    /// Start with auto-assigned instance number (1-4): `preferredNumber` when it is free (a layout
    /// preset reopening its decks), else the lowest free one.
    /// Instance number is fixed once assigned — only base name changes on restart.
    func startWithAutoName(baseName: String = "VJDeck", preferredNumber: Int? = nil) -> String {
        // Only auto-pick number on first start
        if instanceNumber == 0 {
            instanceNumber = Self.allocateNumber(preferred: preferredNumber)
            holdsPoolNumber = true
        }

        let name = Self.serverName(baseName: baseName, number: instanceNumber)
        start(name: name)
        return name
    }

    /// Start as a mini deck's output under its own number (101–108), outside the decks' 1–4 pool.
    func start(miniDeckNumber number: Int, baseName: String = "VJDeck") -> String {
        instanceNumber = number
        let name = Self.serverName(baseName: baseName, number: number)
        start(name: name)
        return name
    }

    /// Restart with new base name, keeping the same instance number.
    func restart(baseName: String) -> String {
        let name = Self.serverName(baseName: baseName, number: instanceNumber)
        stop()
        start(name: name)
        return name
    }

    /// "VJDeck 2" for deck 2, "VJDeck M1" for mini deck 1 (101), matching the badge it shows.
    static func serverName(baseName: String, number: Int) -> String {
        let suffix = MiniDeckNumbers.isMini(number) ? MiniDeckNumbers.badge(for: number) : "\(number)"
        return "\(cleanBaseName(baseName)) \(suffix)"
    }

    func start(name: String = "VJDeck") {
        stop()
        let server = SyphonMetalServer(name: name, device: device, options: nil)
        serverLock.lock()
        syphonServer = server
        serverLock.unlock()
        print("[Syphon] Server started: \(name)")
    }

    func stop() {
        serverLock.lock()
        let server = syphonServer
        syphonServer = nil
        serverLock.unlock()
        server?.stop()
    }

    /// Release the instance number back to the pool.
    /// Only the first call gives the number back: by `deinit` another deck may hold it.
    func releaseNumber() {
        guard holdsPoolNumber else { return }
        holdsPoolNumber = false
        Self.allocLock.lock()
        Self.allocatedNumbers.remove(instanceNumber)
        Self.allocLock.unlock()
    }

    deinit {
        stop()
        releaseNumber()
    }

    /// Sends an upright premultiplied frame: with its transparency, or over black.
    func publishFrame(texture: MTLTexture, on background: OutputBackground, commandBuffer: MTLCommandBuffer) {
        // Syphon draws a frame that it has to flip, so the view's alpha counts.
        guard let frame = background == .transparent ? texture : MetalRenderer.opaqueView(of: texture) else { return }
        publishFrame(texture: frame, commandBuffer: commandBuffer, flipped: true)
    }

    func publishFrame(texture: MTLTexture, commandBuffer: MTLCommandBuffer, flipped: Bool = false) {
        guard let server = currentServer() else { return }
        let region = NSRect(x: 0, y: 0, width: texture.width, height: texture.height)
        server.publishFrameTexture(texture, on: commandBuffer, imageRegion: region, flipped: flipped)
    }

    #if VJDECK_TESTING
    /// What a receiver connects with.
    var serverDescription: [String: any NSCoding]? { currentServer()?.serverDescription }
    #endif

    // MARK: - Private

    private func currentServer() -> SyphonMetalServer? {
        serverLock.lock()
        defer { serverLock.unlock() }
        return syphonServer
    }

    /// Strip trailing " N" from base name to prevent "Name 1 2"
    private static func cleanBaseName(_ name: String) -> String {
        name.replacingOccurrences(of: #"\s+\d+$"#, with: "", options: .regularExpression)
    }

    /// Atomically allocate the first available instance number (1-4).
    private static func allocateNumber(preferred: Int? = nil) -> Int {
        allocLock.lock()
        defer { allocLock.unlock() }
        if let preferred, (1...4).contains(preferred), !allocatedNumbers.contains(preferred) {
            allocatedNumbers.insert(preferred)
            return preferred
        }
        for n in 1...4 {
            if !allocatedNumbers.contains(n) {
                allocatedNumbers.insert(n)
                return n
            }
        }
        // All slots taken — fallback (shouldn't happen with 4-window limit)
        return 1
    }
}
