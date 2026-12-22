extension FXDefinition {
    static let glitch = FXDefinition(
        id: "glitch", displayName: "Glitch", category: .glitchMotion, parameters: [
            FXParameter(id: "amount", kind: .slider(range: 0...1, default: 0.3), label: "Amount"),
            FXParameter(id: "block", kind: .slider(range: 0.01...0.25, default: 0.05), label: "Block size", format: .percent),
            FXParameter(id: "speed", kind: .slider(range: 0...30, default: 8), label: "Speed", format: .hertz,
                        automatable: false, beats: .rate)
        ], fragment: "fxGlitch", animated: true, identityWhen: { values in values.float("amount") == 0 },
        // Its blocks change several times a second, so a cut cannot show.
        previewLoop: FXPreviewLoop(frames: 24, duration: 1)
    )
}
