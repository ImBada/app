extension FXDefinition {
    /// Blur and Glow radii are Gaussian sigmas as fractions of the frame height.
    /// Their passes read ten texels each side, enough for a sigma of 3 texels,
    /// so the pyramid texel may be no smaller than a third of the sigma.
    static func blurTexel(_ sigma: Float) -> Float { sigma / 3 }

    static let blur = FXDefinition(
        id: "blur", displayName: "Blur", category: .blurLight, parameters: [
            FXParameter(id: "radius", kind: .slider(range: 0...0.1, default: 0.01), label: "Radius", format: .finePercent)
        ], scratchFragments: ["fxPyramidDown", "fxBlurX", "fxBlurY"], fragment: "fxBlur",
        identityWhen: { values in values.float("radius") == 0 },
        pyramidTexelWhen: { values in blurTexel(values.float("radius")) }
    )
}
