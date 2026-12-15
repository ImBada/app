extension FXDefinition {
    static let vhs = FXDefinition(
        id: "vhs", displayName: "VHS", category: .glitchMotion, parameters: [
            FXParameter(id: "scanlines", kind: .slider(range: 0...1, default: 0.5), label: "Scanlines"),
            FXParameter(id: "noise", kind: .slider(range: 0...1, default: 0.2), label: "Noise"),
            FXParameter(id: "wobble", kind: .slider(range: 0...1, default: 0.3), label: "Wobble"),
            FXParameter(id: "bleed", kind: .slider(range: 0...1, default: 0.5), label: "Color bleed")
        ], fragment: "fxVHS", animated: true, identityWhen: { values in
            ["scanlines", "noise", "wobble", "bleed"].allSatisfy { values.float($0) == 0 }
        },
        // Its noise changes every frame, so a cut cannot show.
        previewLoop: FXPreviewLoop(frames: 24, duration: 1)
    )
}
