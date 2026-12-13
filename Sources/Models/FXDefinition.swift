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

    enum ValueFormat: Sendable {
        case decimal, degrees, integer, percent

        func text(_ value: Float) -> String {
            switch self {
            case .decimal: return String(format: "%.2f", value)
            case .degrees: return "\(Int(value.rounded()))°"
            case .integer: return "\(Int(value.rounded()))"
            case .percent: return "\(Int((value * 100).rounded()))%"
            }
        }
    }

    let id: String
    let kind: Kind
    var label: String? = nil
    var format: ValueFormat = .decimal
    var displayName: String { label ?? id.capitalized }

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
    enum Category: String, CaseIterable, Sendable {
        case color = "Color"
        case geometry = "Geometry"
        case blurLight = "Blur · Light"
        case glitchMotion = "Glitch · Motion"
    }

    let id: String
    var displayName: String = ""
    var category: Category = .color
    var parameters: [FXParameter] = []
    var scratchFragments: [String] = []
    var divisor = 2
    let fragment: String
    var needsPreviousFrame = false
    var animated = false
    var producesAlpha = false

    static let colorAdjust = FXDefinition(
        id: "color-adjust", displayName: "Color Adjust", parameters: [
            FXParameter(id: "brightness", kind: .slider(range: -1...1, default: 0), label: "Brightness"),
            FXParameter(id: "contrast", kind: .slider(range: 0...2, default: 1), label: "Contrast"),
            FXParameter(id: "saturation", kind: .slider(range: 0...2, default: 1), label: "Saturation"),
            FXParameter(id: "gamma", kind: .slider(range: 0.1...4, default: 1), label: "Gamma"),
            FXParameter(id: "hue", kind: .slider(range: -180...180, default: 0), label: "Hue rotation", format: .degrees)
        ], fragment: "fxColorAdjust"
    )

    static let duotone = FXDefinition(
        id: "duotone", displayName: "Duotone", parameters: [
            FXParameter(id: "shadows", kind: .color(default: SIMD4(0.06, 0.09, 0.32, 1)), label: "Shadows"),
            FXParameter(id: "highlights", kind: .color(default: SIMD4(1, 0.66, 0.22, 1)), label: "Highlights")
        ], fragment: "fxDuotone"
    )

    static let invert = FXDefinition(
        id: "invert", displayName: "Invert", parameters: [
            FXParameter(id: "channel", kind: .dropdown(options: ["RGB", "Luma only"], default: "RGB"), label: "Channel")
        ], fragment: "fxInvert"
    )

    static let posterize = FXDefinition(
        id: "posterize", displayName: "Posterize", parameters: [
            FXParameter(id: "levels", kind: .slider(range: 2...16, default: 6), label: "Levels", format: .integer)
        ], fragment: "fxPosterize"
    )

    static let lumaKey = FXDefinition(
        id: "luma-key", displayName: "Luma Key", parameters: [
            FXParameter(id: "threshold", kind: .slider(range: 0...1, default: 0.5), label: "Threshold"),
            FXParameter(id: "softness", kind: .slider(range: 0...1, default: 0.1), label: "Softness"),
            FXParameter(id: "invert", kind: .toggle(default: false), label: "Invert")
        ], fragment: "fxLumaKey", producesAlpha: true
    )

    private static let colorEffects: [FXDefinition] = [.colorAdjust, .duotone, .invert, .posterize, .lumaKey]

    #if DEBUG
    // A live fixture for exercising all five parameter controls before the
    // production effects arrive. Its shader is also compiled only in Debug.
    static let controlTest = FXDefinition(
        id: "debug-spot", displayName: "Color Spot (Debug)", category: .geometry,
        parameters: [
            FXParameter(id: "radius", kind: .slider(range: 0...1, default: 0.35)),
            FXParameter(id: "reverse", kind: .toggle(default: false)),
            FXParameter(id: "shape", kind: .dropdown(options: ["Circle", "Square", "Diamond"], default: "Circle")),
            FXParameter(id: "tint", kind: .color(default: SIMD4(0.16, 0.76, 0.95, 1))),
            FXParameter(id: "center", kind: .point(default: SIMD2(0.5, 0.5)))
        ], fragment: "fxDebugSpot"
    )
    static let all = colorEffects + [.controlTest]
    #else
    static let all = colorEffects
    #endif
}
