extension FXDefinition {
    /// Bends the picture by another deck's. Where that deck is bright, the
    /// picture moves along Angle (0° right, 90° up), and where it is dark, the
    /// other way. Red/Green moves it right by red and up by green, turned by
    /// Angle. Mid gray and transparent areas move nothing. On its own deck it
    /// reads its own input.
    static let displace = FXDefinition(
        id: "displace", displayName: "Displace", category: .geometry, parameters: [
            FXParameter(id: "source", kind: .dropdown(options: ["Deck 1", "Deck 2", "Deck 3", "Deck 4"], default: "Deck 2"),
                        label: "Source"),
            // A fraction of the frame height, so that Angle is the angle on screen.
            FXParameter(id: "amount", kind: .slider(range: 0...0.5, default: 0.05), label: "Amount", format: .percent),
            FXParameter(id: "mode", kind: .dropdown(options: ["Luma", "Red/Green"], default: "Luma"), label: "Mode"),
            FXParameter(id: "angle", kind: .slider(range: -180...180, default: 0), label: "Angle", format: .degrees)
        ], fragment: "fxDisplace",
        identityWhen: { values in values.float("amount") == 0 },
        sourceDeckWhen: { values in Int(values.float("source")) + 1 }
    )
}
