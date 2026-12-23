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
    private var wanted = FXText(string: "")
    private var made: (text: FXText, texture: MTLTexture)?
    /// Not tried again until another text is asked for.
    private var failed: FXText?
    private var isMaking = false
    /// Below the renderers and audio, but someone waits to see it.
    private static let queue = DispatchQueue(label: "com.bada.VJDeck.fx-text", qos: .userInitiated, attributes: .concurrent)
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

    /// Never waits. `isCurrent` is false while another text stands in for one being made.
    func texture(of text: FXText) -> (texture: MTLTexture, isCurrent: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if wanted != text {
            wanted = text
            failed = nil
        }
        if text == program.content { made = (text, program.texture) }
        if !isMaking, needed != nil {
            isMaking = true
            #if VJDECK_TESTING
            group.enter()
            #endif
            Self.queue.async { [weak self] in self?.run() }
        }
        return (made?.texture ?? program.empty, needed == nil)
    }

    /// The text to make, under the lock.
    private var needed: FXText? { wanted == made?.text || wanted == failed ? nil : wanted }

    private func run() {
        #if VJDECK_TESTING
        defer { group.leave() }
        #endif
        while true {
            let next = lock.withLock { () -> FXText? in
                if needed == nil { isMaking = false }
                return needed
            }
            guard let next else { return }
            let result = Result { try program.make(next, device) }
            lock.withLock {
                switch result {
                case .success(let texture):
                    // The default, asked for meanwhile, already shows.
                    if wanted != program.content { made = (next, texture) }
                case .failure(let error):
                    failed = next
                    Self.logger.error("Could not make an effect's text: \(error)")
                }
            }
        }
    }
}

/// The texts and characters of a chain's effects, running or not: one that turns on, or that a
/// waiting preset brings, shows its text on its first frame. They go with their effects, not with
/// an idle release. A deck's processors share one, under the deck's lock.
final class FXTexts {
    private let device: MTLDevice
    private var texts: [UUID: FXTextTexture] = [:]
    private var glyphs: [UUID: FXTextTexture] = [:]
    /// The chain's, and those of the one waiting to take over.
    private var held: [FXChain.Text] = []
    private var upcoming: [FXChain.Text] = []
    private var upcomingVersion: UInt64?
    /// The waiting one runs. Views that show a little earlier can still go back to the one before.
    private var tookOver = false
    /// The pipelines, which know how to make them, were not there yet.
    private var isWaiting = false

    init(device: MTLDevice) {
        self.device = device
    }

    func hold(_ chain: FXChain, pipelines: FXPipelines?) {
        tookOver = chain.version == upcomingVersion
        guard !tookOver, !held.isEmpty || !chain.texts.isEmpty else { return }
        held = chain.texts
        prepare(pipelines)
    }

    /// Called for each frame and edit, after `hold`, with the chain that waits, if any.
    func expect(_ next: FXChain?, pipelines: FXPipelines?) {
        guard next?.version != upcomingVersion || isWaiting && pipelines != nil else { return }
        if tookOver, next?.version != upcomingVersion {
            held = upcoming
            tookOver = false
        }
        upcomingVersion = next?.version
        upcoming = next?.texts ?? []
        prepare(pipelines)
    }

    private func prepare(_ pipelines: FXPipelines?) {
        let all = held + upcoming
        for id in texts.keys where !all.contains(where: { $0.text?.id == id }) { texts.removeValue(forKey: id) }
        for id in glyphs.keys where !all.contains(where: { $0.glyphs?.id == id }) { glyphs.removeValue(forKey: id) }
        isWaiting = pipelines == nil && !all.isEmpty
        guard let pipelines else { return }
        var asked = Set<UUID>()
        for item in all {
            // An effect in both chains keeps the text it shows now.
            guard let id = (item.text ?? item.glyphs)?.id, asked.insert(id).inserted,
                  let program = pipelines.programs[item.kindID] else { continue }
            if let program = program.text, let text = item.text { _ = self.text(text, for: program) }
            if let program = program.glyphs, let text = item.glyphs { _ = self.glyphs(text, for: program) }
        }
    }

    /// The texture to draw now. See `FXTextTexture.texture(of:)`.
    func text(_ text: FXChain.Step.Text, for program: FXPipelines.Program.Text) -> (texture: MTLTexture, isCurrent: Bool) {
        texture(of: text, for: program, in: &texts)
    }

    func glyphs(_ text: FXChain.Step.Text, for program: FXPipelines.Program.Text) -> (texture: MTLTexture, isCurrent: Bool) {
        texture(of: text, for: program, in: &glyphs)
    }

    private func texture(of text: FXChain.Step.Text, for program: FXPipelines.Program.Text,
                         in textures: inout [UUID: FXTextTexture]) -> (texture: MTLTexture, isCurrent: Bool) {
        let made = textures[text.id] ?? FXTextTexture(device: device, program: program)
        textures[text.id] = made
        return made.texture(of: text.content)
    }

    #if VJDECK_TESTING
    private var all: [FXTextTexture] { Array(texts.values) + Array(glyphs.values) }
    func wait() { all.forEach { $0.wait() } }
    var count: Int { all.count }
    var owned: [MTLTexture] { all.compactMap(\.owned) }
    #endif
}
