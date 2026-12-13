import Foundation
import Metal

/// Construct during renderer setup. Only initialization touches the cache lock.
final class FXPipelines {
    struct Program {
        let scratch: [MTLRenderPipelineState]
        let divisor: Int
        let final: MTLRenderPipelineState
    }

    private static let lock = NSLock()
    private static var cache: [ObjectIdentifier: FXPipelines] = [:]

    static func shared(device: MTLDevice) throws -> FXPipelines {
        lock.lock()
        defer { lock.unlock() }
        let key = ObjectIdentifier(device)
        if let cached = cache[key] { return cached }
        let pipelines = try FXPipelines(device: device, definitions: FXDefinition.all)
        cache[key] = pipelines
        return pipelines
    }

    let device: MTLDevice
    let programs: [String: Program]
    /// Draws the external input into a mipmapped texture before mip generation.
    let copy: MTLRenderPipelineState
    /// Builds each pyramid level from the one above.
    let reduce: MTLRenderPipelineState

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
            precondition(programs[definition.id] == nil, "Duplicate FX kind: \(definition.id)")
            programs[definition.id] = try Program(
                scratch: definition.scratchFragments.map(pipeline),
                divisor: definition.divisor,
                final: pipeline(definition.fragment)
            )
        }
        self.programs = programs
        self.copy = try pipeline("fxCopy")
        self.reduce = try pipeline("fxPyramidReduce")
    }
}
