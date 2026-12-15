extension FXDefinition {
    static let kaleidoscope = FXDefinition(
        id: "kaleidoscope", displayName: "Kaleidoscope", category: .geometry, parameters: [
            FXParameter(id: "segments", kind: .slider(range: 2...16, default: 6), label: "Segments", format: .integer),
            FXParameter(id: "angle", kind: .slider(range: -180...180, default: 0), label: "Angle", format: .degrees),
            FXParameter(id: "center", kind: .point(default: SIMD2(0.5, 0.5)), label: "Center")
        ], fragment: "fxKaleidoscope"
    )
}
