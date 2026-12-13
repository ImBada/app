import Foundation
import Metal

/// One processor per deck or Master. Call serially on one render thread at a
/// time with an immutable chain snapshot and an external BGRA input. The caller
/// commits in order and must order any cross-queue reads before the next reuse
/// of the returned texture. The processor never submits or waits for GPU work.
final class FXProcessor {
    private struct Pair {
        var first: MTLTexture
        var second: MTLTexture

        subscript(pass: Int) -> MTLTexture {
            get { pass.isMultiple(of: 2) ? first : second }
            set {
                if pass.isMultiple(of: 2) { first = newValue } else { second = newValue }
            }
        }
    }

    private let pipelines: FXPipelines
    private let pass = MTLRenderPassDescriptor()
    private var full: Pair?
    private var scratch: [Int: Pair] = [:]
    private var history: MTLTexture?
    private var hasHistory = false

    #if VJDECK_TESTING
    private(set) var encoderCount = 0
    private(set) var textureCount = 0
    #endif

    convenience init(device: MTLDevice) throws {
        self.init(pipelines: try FXPipelines.shared(device: device))
    }

    init(pipelines: FXPipelines) {
        self.pipelines = pipelines
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
    }

    /// targetTimestamp is CADisplayLink.targetTimestamp in seconds. On resource
    /// failure return the original input. A gap in Feedback starts fresh.
    func process(input: MTLTexture, chain: FXChain, targetTimestamp: TimeInterval,
                 commandBuffer: MTLCommandBuffer) -> MTLTexture {
        let hadHistory = hasHistory
        hasHistory = false
        guard !chain.steps.isEmpty else { return input }

        let width = input.width
        let height = input.height
        if full?.first.width != width || full?.first.height != height {
            full = makePair(width: width, height: height)
            scratch.removeAll()
            history = nil
        }
        guard var targets = full else { return input }
        let previous = hadHistory ? history : nil
        if chain.needsPreviousFrame && history == nil {
            history = makeTexture(width: width, height: height)
            guard history != nil else { return input }
        }

        let resolution = SIMD2(Float(width), Float(height))
        let aspect = resolution.x / resolution.y
        let time = Float(targetTimestamp)
        let residual = Float(targetTimestamp - Double(time))
        var source = input
        for (index, step) in chain.steps.enumerated() {
            guard let program = pipelines.programs[step.kindID] else { return input }
            var uniforms = step.uniforms
            uniforms.time = time
            uniforms.timeResidual = residual
            uniforms.resolution = resolution
            uniforms.aspect = aspect

            // Keep the effect input alive throughout all scratch passes for
            // blending and for effects that composite against the original.
            var current = source
            let feedback = program.needsPreviousFrame ? (previous ?? source) : nil
            if !program.scratch.isEmpty {
                guard let pair = scratchPair(width: width, height: height, divisor: program.divisor) else {
                    return input
                }
                for (passIndex, state) in program.scratch.enumerated() {
                    let target = pair[passIndex]
                    guard encode(state, from: current, to: target, original: source, previous: feedback,
                                 uniforms: &uniforms, commandBuffer: commandBuffer) else { return input }
                    current = target
                }
            }

            let target = targets[index]
            guard encode(program.final, from: current, to: target,
                         original: program.scratch.isEmpty ? nil : source, previous: feedback,
                         uniforms: &uniforms, commandBuffer: commandBuffer) else { return input }
            source = target
        }

        // Rotate the final chain output out of the writable pair. No history blit.
        if chain.needsPreviousFrame, let spare = history {
            targets[chain.steps.count - 1] = spare
            full = targets
            history = source
            hasHistory = true
        }
        return source
    }

    private func encode(_ state: MTLRenderPipelineState, from input: MTLTexture, to output: MTLTexture,
                        original: MTLTexture?, previous: MTLTexture?, uniforms: inout FXUniforms,
                        commandBuffer: MTLCommandBuffer) -> Bool {
        pass.colorAttachments[0].texture = output
        #if VJDECK_TESTING
        encoderCount += 1
        #endif
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.setRenderPipelineState(state)
        encoder.setFragmentTexture(input, index: 0)
        if let original { encoder.setFragmentTexture(original, index: 1) }
        if let previous { encoder.setFragmentTexture(previous, index: 2) }
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<FXUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    private func scratchPair(width: Int, height: Int, divisor: Int) -> Pair? {
        if let pair = scratch[divisor] { return pair }
        let pair = makePair(width: max(1, width / divisor), height: max(1, height / divisor))
        scratch[divisor] = pair
        return pair
    }

    private func makePair(width: Int, height: Int) -> Pair? {
        guard let first = makeTexture(width: width, height: height),
              let second = makeTexture(width: width, height: height) else { return nil }
        return Pair(first: first, second: second)
    }

    private func makeTexture(width: Int, height: Int) -> MTLTexture? {
        #if VJDECK_TESTING
        textureCount += 1
        #endif
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        return pipelines.device.makeTexture(descriptor: descriptor)
    }
}
