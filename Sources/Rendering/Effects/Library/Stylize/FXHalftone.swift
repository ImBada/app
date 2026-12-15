extension FXDefinition {
    /// Prints the picture as a screen of dots, each sized for its cell's mean.
    static let halftone = FXDefinition(
        id: "halftone", displayName: "Halftone", category: .stylize, parameters: [
            FXParameter(id: "size", kind: .slider(range: 0.005...0.1, default: 0.02), label: "Dot size",
                        format: .finePercent),
            FXParameter(id: "angle", kind: .slider(range: 0...180, default: 45), label: "Angle", format: .degrees),
            FXParameter(id: "shape", kind: .dropdown(options: ["Circle", "Line", "Square"], default: "Circle"),
                        label: "Shape"),
            FXParameter(id: "mode", kind: .dropdown(options: ["Mono", "CMYK", "RGB"], default: "Mono"), label: "Mode"),
            FXParameter(id: "softness", kind: .slider(range: 0...1, default: 0), label: "Softness")
        ], fragment: "fxHalftone",
        // Each cell reads its mean from the mip level its size spans.
        mipmappedInputWhen: { _ in true }
    )
}
