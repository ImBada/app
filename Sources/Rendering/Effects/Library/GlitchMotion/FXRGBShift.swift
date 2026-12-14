extension FXDefinition {
    static let rgbShift = FXDefinition(
        id: "rgb-shift", displayName: "RGB Shift", category: .glitchMotion, parameters: [
            FXParameter(id: "distance", kind: .slider(range: 0...0.05, default: 0.01), label: "Distance", format: .finePercent),
            FXParameter(id: "angle", kind: .slider(range: -180...180, default: 0), label: "Angle", format: .degrees)
        ], fragment: "fxRGBShift", identityWhen: { values in values.float("distance") == 0 }
    )
}
