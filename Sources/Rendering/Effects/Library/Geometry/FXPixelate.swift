extension FXDefinition {
    static let pixelate = FXDefinition(
        id: "pixelate", displayName: "Pixelate", category: .geometry, parameters: [
            FXParameter(id: "size", kind: .slider(range: 0...0.25, default: 0.02), label: "Block size")
        ], fragment: "fxPixelate"
    )
}
