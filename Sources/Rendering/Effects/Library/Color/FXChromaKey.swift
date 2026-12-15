extension FXDefinition {
    /// Keys out pixels whose color is near the key color, judged at the key's
    /// brightness so an unevenly lit screen goes as a whole, down to a quarter
    /// of the key's brightness. Grays, whites and blacks are as far from the
    /// key as Tolerance + Softness can reach, so they stay while that sum is
    /// under 1.
    static let chromaKey = FXDefinition(
        id: "chroma-key", displayName: "Chroma Key", parameters: [
            FXParameter(id: "keyColor", kind: .color(default: SIMD4(0, 1, 0, 1)), label: "Key Color"),
            FXParameter(id: "tolerance", kind: .slider(range: 0...1, default: 0.4), label: "Tolerance"),
            FXParameter(id: "softness", kind: .slider(range: 0...1, default: 0.2), label: "Softness"),
            FXParameter(id: "spill", kind: .slider(range: 0...1, default: 0), label: "Spill", format: .percent),
            FXParameter(id: "invert", kind: .toggle(default: false), label: "Invert"),
            FXParameter(id: "matte", kind: .toggle(default: false), label: "Show Matte")
        ], fragment: "fxChromaKey",
        // The matte is opaque: what stays is white, what goes is black. With
        // no tolerance and no softness, nothing goes unless inverted.
        producesAlphaWhen: { values in
            values.float("matte") == 0
                && (values.float("tolerance") + values.float("softness") > 0 || values.float("invert") != 0)
        },
        // With no tolerance and no softness, every pixel is beyond the edge and stays.
        identityWhen: { values in
            ["tolerance", "softness", "spill", "invert", "matte"].allSatisfy { values.float($0) == 0 }
        }
    )
}
