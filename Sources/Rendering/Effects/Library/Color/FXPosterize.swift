extension FXDefinition {
    static let posterize = FXDefinition(
        id: "posterize", displayName: "Posterize", parameters: [
            FXParameter(id: "levels", kind: .slider(range: 2...16, default: 6), label: "Levels", format: .integer)
        ], fragment: "fxPosterize"
    )
}
