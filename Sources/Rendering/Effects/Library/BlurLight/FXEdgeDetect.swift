extension FXDefinition {
    static let edgeDetect = FXDefinition(
        id: "edge-detect", displayName: "Edge Detect", category: .blurLight, parameters: [
            FXParameter(id: "strength", kind: .slider(range: 0...8, default: 3), label: "Strength"),
            FXParameter(id: "color", kind: .color(default: SIMD4(1, 1, 1, 1)), label: "Line color")
        ], fragment: "fxEdgeDetect"
    )
}
