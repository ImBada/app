extension FXDefinition {
    /// Amount, zoom and rotation apply per 1/60 s. The shader scales them by
    /// the time since its last frame, so trails look the same at any refresh rate.
    static let feedback = FXDefinition(
        id: "feedback", displayName: "Feedback", category: .glitchMotion, parameters: [
            FXParameter(id: "amount", kind: .slider(range: 0...1, default: 0.85), label: "Amount"),
            FXParameter(id: "zoom", kind: .slider(range: -0.1...0.1, default: 0.01), label: "Zoom", format: .finePercent),
            FXParameter(id: "rotation", kind: .slider(range: -10...10, default: 0), label: "Rotation", format: .fineDegrees)
        ], fragment: "fxFeedback", needsPreviousFrame: true, identityWhen: { values in values.float("amount") == 0 }
    )
}
