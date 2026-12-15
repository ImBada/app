extension FXDefinition {
    static let colorAdjust = FXDefinition(
        id: "color-adjust", displayName: "Color Adjust", parameters: [
            FXParameter(id: "brightness", kind: .slider(range: -1...1, default: 0), label: "Brightness"),
            FXParameter(id: "contrast", kind: .slider(range: 0...2, default: 1), label: "Contrast"),
            FXParameter(id: "saturation", kind: .slider(range: 0...2, default: 1), label: "Saturation"),
            FXParameter(id: "gamma", kind: .slider(range: 0.1...4, default: 1), label: "Gamma"),
            FXParameter(id: "hue", kind: .slider(range: -180...180, default: 0), label: "Hue rotation", format: .degrees)
        ], fragment: "fxColorAdjust"
    )
}
