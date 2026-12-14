extension FXDefinition {
    static let strobe = FXDefinition(
        id: "strobe", displayName: "Strobe", category: .glitchMotion, parameters: [
            FXParameter(id: "speed", kind: .slider(range: 0...30, default: 8), label: "Speed", format: .hertz),
            FXParameter(id: "color", kind: .color(default: SIMD4(1, 1, 1, 1)), label: "Color")
        ], fragment: "fxStrobe", animated: true, timeFromAppearance: true
    )
}
