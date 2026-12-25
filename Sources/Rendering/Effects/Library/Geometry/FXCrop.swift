extension FXDefinition {
    /// Cuts the picture off at each side and leaves the rest where it is. Each
    /// value is the share of the frame cut away there.
    static let crop = FXDefinition(
        id: "crop", displayName: "Crop", category: .geometry, parameters: [
            FXParameter(id: "left", kind: .slider(range: 0...1, default: 0), label: "Left", format: .percent),
            FXParameter(id: "right", kind: .slider(range: 0...1, default: 0), label: "Right", format: .percent),
            FXParameter(id: "top", kind: .slider(range: 0...1, default: 0), label: "Top", format: .percent),
            FXParameter(id: "bottom", kind: .slider(range: 0...1, default: 0), label: "Bottom", format: .percent)
        ], fragment: "fxCrop",
        producesAlphaWhen: { values in cropped(values) },
        identityWhen: { values in !cropped(values) }
    )

    private static func cropped(_ values: FXParameterValues) -> Bool {
        ["left", "right", "top", "bottom"].contains { values.float($0) > 0 }
    }
}
