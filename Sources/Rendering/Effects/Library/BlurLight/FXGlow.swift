extension FXDefinition {
    static let glow = FXDefinition(
        id: "glow", displayName: "Glow", category: .blurLight, parameters: [
            FXParameter(id: "threshold", kind: .slider(range: 0...1, default: 0.7), label: "Threshold"),
            FXParameter(id: "intensity", kind: .slider(range: 0...5, default: 1.5), label: "Intensity"),
            FXParameter(id: "radius", kind: .slider(range: 0.002...0.1, default: 0.01), label: "Radius", format: .finePercent)
        ], scratchFragments: ["fxGlowExtract", "fxGlowX", "fxGlowY"], fragment: "fxGlow",
        identityWhen: { values in values.float("intensity") == 0 },
        pyramidTexelWhen: { values in blurTexel(values.float("radius")) }
    )
}
