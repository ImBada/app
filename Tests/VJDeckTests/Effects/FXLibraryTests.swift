import Metal
import XCTest

/// The contract between each effect's definition and its shaders (FXLibrary.swift).
final class FXLibraryTests: XCTestCase {
    /// Each fragment that reads parameters takes its effect's struct at buffer 1: one field
    /// per parameter, in definition order, named by its ID, in its own 16-byte slot, of
    /// the type its kind fills. An effect with parameters reads them in some fragment.
    func testShadersReadEachParameterByItsIDInItsSlot() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = try device.makeDefaultLibrary(bundle: Bundle(for: FXPipelines.self))
        let vertex = try XCTUnwrap(library.makeFunction(name: "fxVertex"))
        for definition in FXDefinition.all {
            var reads = false
            for name in definition.scratchFragments + [definition.fragment] {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = vertex
                descriptor.fragmentFunction = try XCTUnwrap(library.makeFunction(name: name), name)
                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                var reflection: MTLAutoreleasedRenderPipelineReflection?
                _ = try device.makeRenderPipelineState(descriptor: descriptor, options: [.bindingInfo, .bufferTypeInfo],
                                                       reflection: &reflection)
                let bindings = reflection?.fragmentBindings.compactMap { $0 as? MTLBufferBinding } ?? []
                guard let binding = bindings.first(where: { $0.index == 1 }) else { continue }
                reads = true
                let fields = binding.bufferStructType?.members ?? []
                XCTAssertEqual(fields.map(\.name), definition.parameters.map(\.id), "\(definition.id): \(name)")
                for (index, (field, parameter)) in zip(fields, definition.parameters).enumerated() {
                    XCTAssertEqual(field.offset, index * MemoryLayout<SIMD4<Float>>.stride,
                                   "\(definition.id): \(name).\(field.name) needs FX_SLOT")
                    XCTAssertEqual(field.dataType, Self.dataType(parameter.kind), "\(definition.id): \(name).\(field.name)")
                }
            }
            XCTAssertEqual(reads, !definition.parameters.isEmpty, "\(definition.id) reads its parameters")
        }
    }

    /// The conditions name only parameters their definition has (an unknown ID stops the
    /// test at its assertion), at the defaults and at each slider's ends.
    func testConditionsReadParametersTheDefinitionHas() {
        for definition in FXDefinition.all {
            var settings: [[String: FXValue]] = [[:]]
            for parameter in definition.parameters {
                guard case let .slider(range, _) = parameter.kind else { continue }
                settings += [[parameter.id: .slider(range.lowerBound)], [parameter.id: .slider(range.upperBound)]]
            }
            for values in settings {
                for blend in [FXBlendMode.normal, .add] {
                    _ = FXChain([FXInstance(definition, blendMode: blend, parameters: values)])
                }
            }
        }
    }

    /// Each text parameter has a texture, and one effect draws one text.
    func testTextLookupsReadATextParameter() {
        for definition in FXDefinition.all {
            let texts = definition.parameters.filter { $0.text(nil) != nil }.map(\.id)
            XCTAssertEqual(texts, definition.textLookup.map { [$0.parameter] } ?? [], definition.id)
            let fonts = definition.parameters.filter { $0.font(nil) != nil }.map(\.id)
            XCTAssertEqual(fonts, (definition.textLookup?.font ?? definition.glyphLookup?.font).map { [$0] } ?? [], definition.id)
            if let text = definition.textLookup, let glyphs = definition.glyphLookup { XCTAssertEqual(text.font, glyphs.font, definition.id) }
        }
    }

    func testIDsAreUniqueAndEveryEffectIsListed() {
        XCTAssertEqual(Set(FXDefinition.all.map(\.id)).count, FXDefinition.all.count)
        XCTAssertEqual(FXDefinition.byID.count, FXDefinition.all.count)
        for category in FXDefinition.Category.allCases {
            XCTAssertTrue(FXDefinition.all.contains { $0.category == category }, category.rawValue)
        }
    }

    /// The picker plays a loop for every animated effect, and only for them.
    func testAnimatedEffectsAndOnlyThemHavePreviewLoops() {
        for definition in FXDefinition.all {
            XCTAssertEqual(definition.previewLoop != nil, definition.animated,
                           "\(definition.id): an animated effect sets previewLoop, then redraws its previews (FXLibrary.swift)")
            if let loop = definition.previewLoop {
                XCTAssertGreaterThan(loop.frames, 1, definition.id)
                XCTAssertGreaterThan(loop.duration, 0, definition.id)
            }
        }
    }

    private static func dataType(_ kind: FXParameter.Kind) -> MTLDataType {
        switch kind {
        // A text leaves its slot unused.
        case .slider, .toggle, .dropdown, .text, .time, .font, .page, .css: return .float
        case .point, .pageSize: return .float2
        case .color: return .float4
        }
    }
}
