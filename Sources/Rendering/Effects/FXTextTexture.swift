import Foundation
import Metal
import os

/// The texture of one running effect's text. The render thread asks for the
/// text it draws. A new one is made on a background queue, one at a time and
/// only the last one asked for, so typing does not pile them up. Until it is
/// ready the text before it shows, or nothing if there was none: a view that
/// starts to draw after the count has ended never flashes the default text.
final class FXTextTexture: @unchecked Sendable {
    private let device: MTLDevice
    private let program: FXPipelines.Program.Text
    private let lock = NSLock()
    private var wanted = ""
    private var made: (string: String, texture: MTLTexture)?
    /// Not tried again until another text is asked for.
    private var failed: String?
    private var isMaking = false
    /// Below the renderers and audio: a text has the whole count to get ready.
    private static let queue = DispatchQueue(label: "com.bada.VJDeck.fx-text", qos: .utility, attributes: .concurrent)
    private static let logger = Logger(subsystem: "VJDeck", category: "FXTextTexture")
    #if VJDECK_TESTING
    private let group = DispatchGroup()
    /// Waits for the text being made.
    func wait() { group.wait() }
    /// The texture it owns, not the program's.
    var owned: MTLTexture? { lock.withLock { made.flatMap { $0.texture === program.texture ? nil : $0.texture } } }
    #endif

    init(device: MTLDevice, program: FXPipelines.Program.Text) {
        self.device = device
        self.program = program
    }

    /// Never waits.
    func texture(of string: String) -> MTLTexture {
        lock.lock()
        defer { lock.unlock() }
        if wanted != string {
            wanted = string
            failed = nil
        }
        if string == program.string { made = (string, program.texture) }
        if !isMaking, needed != nil {
            isMaking = true
            #if VJDECK_TESTING
            group.enter()
            #endif
            Self.queue.async { [weak self] in self?.run() }
        }
        return made?.texture ?? program.empty
    }

    /// The text to make, under the lock.
    private var needed: String? { wanted == made?.string || wanted == failed ? nil : wanted }

    private func run() {
        #if VJDECK_TESTING
        defer { group.leave() }
        #endif
        while true {
            let next = lock.withLock { () -> String? in
                if needed == nil { isMaking = false }
                return needed
            }
            guard let next else { return }
            let result = Result { try program.make(next, device) }
            lock.withLock {
                switch result {
                case .success(let texture):
                    // The default, asked for meanwhile, already shows.
                    if wanted != program.string { made = (next, texture) }
                case .failure(let error):
                    failed = next
                    Self.logger.error("Could not make an effect's text: \(error)")
                }
            }
        }
    }
}
