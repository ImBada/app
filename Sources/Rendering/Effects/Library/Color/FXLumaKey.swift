extension FXDefinition {
    static let lumaKey = FXDefinition(
        id: "luma-key", displayName: "Luma Key", parameters: [
            FXParameter(id: "threshold", kind: .slider(range: 0...1, default: 0.5), label: "Threshold"),
            FXParameter(id: "softness", kind: .slider(range: 0...1, default: 0.1), label: "Softness"),
            FXParameter(id: "invert", kind: .toggle(default: false), label: "Invert")
        ], fragment: "fxLumaKey", producesAlpha: true
    )
}
