extension FXDefinition {
    static let mirror = FXDefinition(
        id: "mirror", displayName: "Mirror", category: .geometry, parameters: [
            FXParameter(id: "mode", kind: .dropdown(options: ["Left → Right", "Top → Bottom", "Quad"], default: "Left → Right"), label: "Mode")
        ], fragment: "fxMirror"
    )
}
