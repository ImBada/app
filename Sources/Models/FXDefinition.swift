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
        case decimal, degrees, integer, percent, hertz
        /// One decimal, for fractions up to 10% such as radii.
        case finePercent
        /// One decimal, for small per-frame angles.
        case fineDegrees

        func text(_ value: Float) -> String {
            switch self {
            case .decimal: return String(format: "%.2f", value)
            case .degrees: return "\(Int(value.rounded()))°"
            case .integer: return "\(Int(value.rounded()))"
            case .percent: return "\(Int((value * 100).rounded()))%"
            case .finePercent: return String(format: "%.1f%%", value * 100)
            case .fineDegrees: return String(format: "%.1f°", value)
            case .hertz: return String(format: "%.1f Hz", value)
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
/// resolution, or on a pyramid (see `pyramidTexelWhen`). The final fragment
/// always writes at full resolution and owns wet/dry blending. E.g. Glow
/// extracts → blurs X → blurs Y → composites.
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
    /// The shader time of this effect counts seconds from the first frame drawn
    /// after the step appears (added, enabled, or Mix raised from 0), instead of
    /// the clock decks and Master share. A strobe can then flash on the frame a
    /// key goes down.
    var timeFromAppearance = false
    var producesAlpha = false
    /// Replaces `producesAlpha` when set. `FXChain.prepare()` calls it off the render
    /// thread with the resolved (defaulted, clamped) shader uniforms.
    var producesAlphaWhen: (@Sendable (FXUniforms) -> Bool)? = nil

    /// For effects that minify their input. When this returns true for the resolved
    /// uniforms, the processor generates the step input's mip levels that frame. Any
    /// effect that sets it makes the processor allocate mipmapped textures when the
    /// chain is set, so crossing the threshold on a slider only switches per-frame
    /// work. Shaders pick an explicit level that is 0 whenever this returns false.
    var mipmappedInputWhen: (@Sendable (FXUniforms) -> Bool)? = nil

    /// Settings whose wet output is the input itself. With Normal blend the
    /// chain then skips the step. Other blend modes still run it, because they
    /// combine the input with that copy.
    var identityWhen: (@Sendable (FXUniforms) -> Bool)? = nil

    /// Runs the scratch passes on a mip pyramid, for blurs whose cost would
    /// otherwise grow with the radius. Returns the smallest texel the passes can
    /// work with, as a fraction of the frame height. The first scratch pass writes
    /// level 0, half the frame size, and the processor reduces it level by level
    /// to the finest level whose texels are at least that tall (fxPyramidReduce).
    /// Every later scratch pass writes that level and reads the preceding pass at
    /// the same level, given in FXUniforms.level. The final pass reads it too.
    /// The divisor is ignored. Any effect that sets it makes the processor
    /// allocate the pyramid when the chain is set, so a slider never allocates,
    /// even across levels.
    var pyramidTexelWhen: (@Sendable (FXUniforms) -> Float)? = nil

    func producesAlpha(for uniforms: FXUniforms) -> Bool {
        producesAlphaWhen?(uniforms) ?? producesAlpha
    }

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

    static let transform = FXDefinition(
        id: "transform", displayName: "Transform", category: .geometry, parameters: [
            FXParameter(id: "position", kind: .point(default: SIMD2(0.5, 0.5)), label: "Position"),
            FXParameter(id: "scale", kind: .slider(range: 0.1...4, default: 1), label: "Scale"),
            FXParameter(id: "rotation", kind: .slider(range: -180...180, default: 0), label: "Rotation", format: .degrees)
        ], fragment: "fxTransform", producesAlphaWhen: { u in
            // Alpha appears only where the moved frame stops covering the output.
            // Without rotation that test is per axis and independent of aspect, so a
            // centered or panned zoom-in stays opaque. Any rotation counts as alpha.
            let position = u.parameters.0, half = u.parameters.1.x / 2
            return u.parameters.2.x != 0
                || position.x < 1 - half || position.x > half
                || position.y < 1 - half || position.y > half
        }, mipmappedInputWhen: { u in u.parameters.1.x < 1 }
    )

    static let mirror = FXDefinition(
        id: "mirror", displayName: "Mirror", category: .geometry, parameters: [
            FXParameter(id: "mode", kind: .dropdown(options: ["Left → Right", "Top → Bottom", "Quad"], default: "Left → Right"), label: "Mode")
        ], fragment: "fxMirror"
    )

    static let kaleidoscope = FXDefinition(
        id: "kaleidoscope", displayName: "Kaleidoscope", category: .geometry, parameters: [
            FXParameter(id: "segments", kind: .slider(range: 2...16, default: 6), label: "Segments", format: .integer),
            FXParameter(id: "angle", kind: .slider(range: -180...180, default: 0), label: "Angle", format: .degrees),
            FXParameter(id: "center", kind: .point(default: SIMD2(0.5, 0.5)), label: "Center")
        ], fragment: "fxKaleidoscope"
    )

    static let tile = FXDefinition(
        id: "tile", displayName: "Tile", category: .geometry, parameters: [
            FXParameter(id: "columns", kind: .slider(range: 1...16, default: 2), label: "Columns", format: .integer),
            FXParameter(id: "rows", kind: .slider(range: 1...16, default: 2), label: "Rows", format: .integer),
            FXParameter(id: "mirror", kind: .toggle(default: false), label: "Mirror")
        ], fragment: "fxTile",
        // The shader rounds columns and rows, so 1.5 is the first value that tiles.
        mipmappedInputWhen: { u in max(u.parameters.0.x, u.parameters.1.x) >= 1.5 }
    )

    static let waveWarp = FXDefinition(
        id: "wave-warp", displayName: "Wave Warp", category: .geometry, parameters: [
            FXParameter(id: "amount", kind: .slider(range: 0...0.25, default: 0.03), label: "Amount"),
            FXParameter(id: "frequency", kind: .slider(range: 0.5...20, default: 4), label: "Frequency"),
            FXParameter(id: "speed", kind: .slider(range: -5...5, default: 1), label: "Speed"),
            FXParameter(id: "direction", kind: .dropdown(options: ["Horizontal", "Vertical"], default: "Horizontal"), label: "Direction")
        ], fragment: "fxWaveWarp", animated: true
    )

    static let pixelate = FXDefinition(
        id: "pixelate", displayName: "Pixelate", category: .geometry, parameters: [
            FXParameter(id: "size", kind: .slider(range: 0...0.25, default: 0.02), label: "Block size")
        ], fragment: "fxPixelate"
    )

    /// Blur and Glow radii are Gaussian sigmas as fractions of the frame height.
    /// Their passes read ten texels each side, enough for a sigma of 3 texels,
    /// so the pyramid texel may be no smaller than a third of the sigma.
    static func blurTexel(_ sigma: Float) -> Float { sigma / 3 }

    static let blur = FXDefinition(
        id: "blur", displayName: "Blur", category: .blurLight, parameters: [
            FXParameter(id: "radius", kind: .slider(range: 0...0.1, default: 0.01), label: "Radius", format: .finePercent)
        ], scratchFragments: ["fxBlurDown", "fxBlurX", "fxBlurY"], fragment: "fxBlur",
        identityWhen: { u in u.parameters.0.x == 0 },
        pyramidTexelWhen: { u in blurTexel(u.parameters.0.x) }
    )

    static let glow = FXDefinition(
        id: "glow", displayName: "Glow", category: .blurLight, parameters: [
            FXParameter(id: "threshold", kind: .slider(range: 0...1, default: 0.7), label: "Threshold"),
            FXParameter(id: "intensity", kind: .slider(range: 0...5, default: 1.5), label: "Intensity"),
            FXParameter(id: "radius", kind: .slider(range: 0.002...0.1, default: 0.01), label: "Radius", format: .finePercent)
        ], scratchFragments: ["fxGlowExtract", "fxGlowX", "fxGlowY"], fragment: "fxGlow",
        identityWhen: { u in u.parameters.1.x == 0 },
        pyramidTexelWhen: { u in blurTexel(u.parameters.2.x) }
    )

    static let edgeDetect = FXDefinition(
        id: "edge-detect", displayName: "Edge Detect", category: .blurLight, parameters: [
            FXParameter(id: "strength", kind: .slider(range: 0...8, default: 3), label: "Strength"),
            FXParameter(id: "color", kind: .color(default: SIMD4(1, 1, 1, 1)), label: "Line color")
        ], fragment: "fxEdgeDetect"
    )

    static let rgbShift = FXDefinition(
        id: "rgb-shift", displayName: "RGB Shift", category: .glitchMotion, parameters: [
            FXParameter(id: "distance", kind: .slider(range: 0...0.05, default: 0.01), label: "Distance", format: .finePercent),
            FXParameter(id: "angle", kind: .slider(range: -180...180, default: 0), label: "Angle", format: .degrees)
        ], fragment: "fxRGBShift", identityWhen: { u in u.parameters.0.x == 0 }
    )

    static let glitch = FXDefinition(
        id: "glitch", displayName: "Glitch", category: .glitchMotion, parameters: [
            FXParameter(id: "amount", kind: .slider(range: 0...1, default: 0.3), label: "Amount"),
            FXParameter(id: "block", kind: .slider(range: 0.01...0.25, default: 0.05), label: "Block size", format: .percent),
            FXParameter(id: "speed", kind: .slider(range: 0...30, default: 8), label: "Speed", format: .hertz)
        ], fragment: "fxGlitch", animated: true, identityWhen: { u in u.parameters.0.x == 0 }
    )

    static let vhs = FXDefinition(
        id: "vhs", displayName: "VHS", category: .glitchMotion, parameters: [
            FXParameter(id: "scanlines", kind: .slider(range: 0...1, default: 0.5), label: "Scanlines"),
            FXParameter(id: "noise", kind: .slider(range: 0...1, default: 0.2), label: "Noise"),
            FXParameter(id: "wobble", kind: .slider(range: 0...1, default: 0.3), label: "Wobble"),
            FXParameter(id: "bleed", kind: .slider(range: 0...1, default: 0.5), label: "Color bleed")
        ], fragment: "fxVHS", animated: true, identityWhen: { u in
            u.parameters.0.x == 0 && u.parameters.1.x == 0 && u.parameters.2.x == 0 && u.parameters.3.x == 0
        }
    )

    /// Amount, zoom and rotation apply per 1/60 s. The shader scales them by
    /// the time since its last frame, so trails look the same at any refresh rate.
    static let feedback = FXDefinition(
        id: "feedback", displayName: "Feedback", category: .glitchMotion, parameters: [
            FXParameter(id: "amount", kind: .slider(range: 0...1, default: 0.85), label: "Amount"),
            FXParameter(id: "zoom", kind: .slider(range: -0.1...0.1, default: 0.01), label: "Zoom", format: .finePercent),
            FXParameter(id: "rotation", kind: .slider(range: -10...10, default: 0), label: "Rotation", format: .fineDegrees)
        ], fragment: "fxFeedback", needsPreviousFrame: true, identityWhen: { u in u.parameters.0.x == 0 }
    )

    static let strobe = FXDefinition(
        id: "strobe", displayName: "Strobe", category: .glitchMotion, parameters: [
            FXParameter(id: "speed", kind: .slider(range: 0...30, default: 8), label: "Speed", format: .hertz),
            FXParameter(id: "color", kind: .color(default: SIMD4(1, 1, 1, 1)), label: "Color")
        ], fragment: "fxStrobe", animated: true, timeFromAppearance: true
    )

    private static let colorEffects: [FXDefinition] = [.colorAdjust, .duotone, .invert, .posterize, .lumaKey]
    private static let geometryEffects: [FXDefinition] = [.transform, .mirror, .kaleidoscope, .tile, .waveWarp, .pixelate]
    private static let blurLightEffects: [FXDefinition] = [.blur, .glow, .edgeDetect]
    private static let glitchMotionEffects: [FXDefinition] = [.rgbShift, .glitch, .vhs, .feedback, .strobe]

    static let all = colorEffects + geometryEffects + blurLightEffects + glitchMotionEffects
    static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
}
