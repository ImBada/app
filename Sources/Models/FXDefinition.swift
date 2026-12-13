import Foundation

/// Distances and positions are fractions of the full image dimensions, including
/// when a shader runs at reduced resolution. Parameter order defines shader slots.
struct FXParameter: Sendable {
    enum Kind: Sendable {
        case slider(range: ClosedRange<Float>, default: Float)
        case toggle(default: Bool)
        case dropdown(options: [String], default: String)
        case color(default: SIMD4<Float>)
        case point(default: SIMD2<Float>)
    }

    let id: String
    let kind: Kind

    // Resolve missing or incompatible preset values on edit, off the render thread.
    func uniform(_ value: FXValue?) -> SIMD4<Float> {
        switch kind {
        case let .slider(range, fallback):
            var x = fallback
            if case let .slider(v) = value { x = min(max(v, range.lowerBound), range.upperBound) }
            return SIMD4(x, 0, 0, 0)
        case let .toggle(fallback):
            var on = fallback
            if case let .toggle(v) = value { on = v }
            return SIMD4(on ? 1 : 0, 0, 0, 0)
        case let .dropdown(options, fallback):
            var index: Int?
            if case let .dropdown(v) = value { index = options.firstIndex(of: v) }
            return SIMD4(Float(index ?? options.firstIndex(of: fallback) ?? 0), 0, 0, 0)
        case let .color(fallback):
            if case let .color(v) = value { return v }
            return fallback
        case let .point(fallback):
            var point = fallback
            if case let .point(v) = value { point = v }
            return SIMD4(point.x, point.y, 0, 0)
        }
    }
}

enum FXValue: Codable, Equatable, Sendable {
    case slider(Float)
    case toggle(Bool)
    case dropdown(String)
    case color(SIMD4<Float>)
    case point(SIMD2<Float>)
}

/// Each scratch fragment reads the preceding result and writes at 1/divisor
/// resolution. The final fragment always writes at full resolution and owns
/// wet/dry blending. E.g. Glow can extract → blur X → blur Y → composite.
struct FXDefinition: Sendable {
    let id: String
    var parameters: [FXParameter] = []
    var scratchFragments: [String] = []
    var divisor = 2
    let fragment: String
    var needsPreviousFrame = false
    var animated = false

    static let invert = FXDefinition(id: "invert", fragment: "fxInvert")
    static let all: [FXDefinition] = [.invert]
}
