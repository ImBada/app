extension FXDefinition {
    static let duotone = FXDefinition(
        id: "duotone", displayName: "Duotone", parameters: [
            FXParameter(id: "shadows", kind: .color(default: SIMD4(0.06, 0.09, 0.32, 1)), label: "Shadows"),
            FXParameter(id: "highlights", kind: .color(default: SIMD4(1, 0.66, 0.22, 1)), label: "Highlights")
        ], fragment: "fxDuotone"
    )
}
