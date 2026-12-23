import Foundation
import Metal

/// Makes the texture an effect's fragments read at index 3
/// (`FXDefinition.lookup`), once per device on the compile queue.
struct FXLookup: Sendable {
    let make: @Sendable (MTLDevice) throws -> MTLTexture
}

/// Makes the texture of an effect's text (`FXDefinition.textLookup`): the
/// default's with the pipelines, and any other off the render thread
/// (`FXTextTexture`).
struct FXTextLookup: Sendable {
    /// The `.text` parameter's ID.
    let parameter: String
    /// The `.font` parameter's, if the text has one.
    var font: String? = nil
    let make: @Sendable (FXText, MTLDevice) throws -> MTLTexture
}

/// Makes the sheet of the characters an effect sets its numbers from, in the font of its `.font`
/// parameter (`FXDefinition.glyphLookup`), at the same times as `FXTextLookup`'s texture.
struct FXGlyphLookup: Sendable {
    let characters: String
    /// The `.font` parameter's ID.
    let font: String
    /// Without characters, a sheet that draws nothing.
    let make: @Sendable (FXText, MTLDevice) throws -> MTLTexture
}

/// Compiles every effect pipeline once per device on a background queue. The
/// first compile after an app update takes about 0.2 s, which would otherwise
/// stall the main thread while it creates the first deck.
final class FXPipelines {
    struct Program {
        let scratch: [MTLRenderPipelineState]
        let divisor: Int
        let final: MTLRenderPipelineState
        /// FXDefinition.lookup's texture, made with the pipelines.
        let lookup: MTLTexture?
        let text: Text?
        /// FXDefinition.glyphLookup's, read in place of `lookup`.
        let glyphs: Text?

        struct Text {
            let make: @Sendable (FXText, MTLDevice) throws -> MTLTexture
            /// The text at the parameters' defaults, and its texture.
            let content: FXText
            let texture: MTLTexture
            /// No text.
            let empty: MTLTexture
        }
    }

    /// Hands the pipelines from the compiling thread to the render threads.
    final class Loader: @unchecked Sendable {
        let device: MTLDevice
        private let condition = NSCondition()
        private var result: Result<FXPipelines, Error>?
        private var waiting: [@Sendable () -> Void] = []

        init(device: MTLDevice) {
            self.device = device
        }

        init(_ pipelines: FXPipelines) {
            device = pipelines.device
            result = .success(pipelines)
        }

        /// Never waits. Nil until the compile finishes, and for good if it failed.
        var pipelines: FXPipelines? {
            condition.lock()
            defer { condition.unlock() }
            return try? result?.get()
        }

        func finish(_ result: Result<FXPipelines, Error>) {
            condition.lock()
            self.result = result
            let waiting = waiting
            self.waiting = []
            condition.broadcast()
            condition.unlock()
            waiting.forEach { $0() }
        }

        /// Runs `body` on the compiling thread once the compile finishes. Not at all if it has.
        func whenFinished(_ body: @escaping @Sendable () -> Void) {
            condition.lock()
            defer { condition.unlock() }
            if result == nil { waiting.append(body) }
        }

        #if VJDECK_TESTING
        func wait() throws -> FXPipelines {
            condition.lock()
            defer { condition.unlock() }
            while result == nil { condition.wait() }
            return try result!.get()
        }
        #endif
    }

    private static let lock = NSLock()
    private static var loaders: [ObjectIdentifier: Loader] = [:]

    /// Starts the device's compile on first use and returns at once.
    static func loader(device: MTLDevice) -> Loader {
        lock.lock()
        defer { lock.unlock() }
        let key = ObjectIdentifier(device)
        if let cached = loaders[key] { return cached }
        let loader = Loader(device: device)
        loaders[key] = loader
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try FXPipelines(device: device, definitions: FXDefinition.all) }
            if case .failure(let error) = result { print("[FX] Pipeline setup failed: \(error)") }
            loader.finish(result)
        }
        return loader
    }

    #if VJDECK_TESTING
    /// Waits for the device's compile.
    static func shared(device: MTLDevice) throws -> FXPipelines {
        try loader(device: device).wait()
    }
    #endif

    let device: MTLDevice
    let programs: [String: Program]
    /// Draws the external input into a mipmapped texture before mip generation.
    let copy: MTLRenderPipelineState
    /// Blends a step's output over its input, once the unblended output is history.
    let blendOver: MTLRenderPipelineState
    /// Builds each pyramid level from the one above.
    let reduce: MTLRenderPipelineState
    /// Stores a step input into a slice of its frame ring.
    let frameCapture: MTLRenderPipelineState
    /// Copies a frame into a ring of another size.
    let frameCopy: MTLRenderPipelineState

    enum SetupError: Error {
        case missingFunction(String)
    }

    init(device: MTLDevice, definitions: [FXDefinition]) throws {
        self.device = device
        let library = try device.makeDefaultLibrary(bundle: Bundle(for: FXPipelines.self))
        guard let vertex = library.makeFunction(name: "fxVertex") else {
            throw SetupError.missingFunction("fxVertex")
        }

        var states: [String: MTLRenderPipelineState] = [:]
        func pipeline(_ name: String) throws -> MTLRenderPipelineState {
            if let cached = states[name] { return cached }
            guard let fragment = library.makeFunction(name: name) else {
                throw SetupError.missingFunction(name)
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            let state = try device.makeRenderPipelineState(descriptor: descriptor)
            states[name] = state
            return state
        }

        var programs: [String: Program] = [:]
        for definition in definitions {
            precondition(definition.parameters.count <= FX_PARAMETER_COUNT && definition.divisor > 0)
            precondition(definition.pyramidTexelWhen == nil || !definition.scratchFragments.isEmpty)
            precondition(definition.frames.map { (1...Int(FX_FRAME_CAPACITY)).contains($0.capacity) } ?? true)
            precondition(programs[definition.id] == nil, "Duplicate FX kind: \(definition.id)")
            precondition(definition.lookup == nil || definition.glyphLookup == nil, "Both are read at index 3")
            func text(_ content: FXText?, _ make: @escaping @Sendable (FXText, MTLDevice) throws -> MTLTexture) throws -> Program.Text {
                guard let content else { preconditionFailure("\(definition.id) lacks its text or font parameter") }
                return Program.Text(make: make, content: content, texture: try make(content, device),
                                    empty: try make(FXText(string: ""), device))
            }
            programs[definition.id] = try Program(
                scratch: definition.scratchFragments.map(pipeline),
                divisor: definition.divisor,
                final: pipeline(definition.fragment),
                lookup: definition.lookup?.make(device),
                text: definition.textLookup.map { try text(definition.text([:]), $0.make) },
                glyphs: definition.glyphLookup.map { try text(definition.glyphs([:]), $0.make) }
            )
        }
        self.programs = programs
        self.copy = try pipeline("fxCopy")
        self.blendOver = try pipeline("fxBlendOver")
        self.reduce = try pipeline("fxPyramidReduce")
        self.frameCapture = try pipeline("fxFrameCapture")
        self.frameCopy = try pipeline("fxFrameCopy")
    }
}
