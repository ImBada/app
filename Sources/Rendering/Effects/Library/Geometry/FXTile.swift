extension FXDefinition {
    static let tile = FXDefinition(
        id: "tile", displayName: "Tile", category: .geometry, parameters: [
            FXParameter(id: "columns", kind: .slider(range: 1...16, default: 2), label: "Columns", format: .integer),
            FXParameter(id: "rows", kind: .slider(range: 1...16, default: 2), label: "Rows", format: .integer),
            FXParameter(id: "mirror", kind: .toggle(default: false), label: "Mirror")
        ], fragment: "fxTile",
        // The shader rounds columns and rows, so 1.5 is the first value that tiles.
        mipmappedInputWhen: { values in max(values.float("columns"), values.float("rows")) >= 1.5 }
    )
}
