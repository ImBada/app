extension FXDefinition {
    static let invert = FXDefinition(
        id: "invert", displayName: "Invert", parameters: [
            FXParameter(id: "channel", kind: .dropdown(options: ["RGB", "Luma only"], default: "RGB"), label: "Channel")
        ], fragment: "fxInvert"
    )
}
