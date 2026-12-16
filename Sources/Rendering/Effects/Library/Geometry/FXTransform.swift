extension FXDefinition {
    static let transform = FXDefinition(
        id: "transform", displayName: "Transform", category: .geometry, parameters: [
            FXParameter(id: "position", kind: .point(default: SIMD2(0.5, 0.5)), label: "Position"),
            FXParameter(id: "scale", kind: .slider(range: 0.1...4, default: 1), label: "Scale"),
            FXParameter(id: "rotation", kind: .slider(range: -180...180, default: 0), label: "Rotation", format: .degrees)
        ], fragment: "fxTransform", producesAlphaWhen: { values in
            // Alpha appears only where the moved frame stops covering the output.
            // Without rotation that test is per axis and independent of aspect, so a
            // centered or panned zoom-in stays opaque. Any rotation counts as alpha.
            let position = values.point("position"), half = values.float("scale") / 2
            return values.float("rotation") != 0
                || position.x < 1 - half || position.x > half
                || position.y < 1 - half || position.y > half
        }, mipmappedInputWhen: { values in values.float("scale") < 1 }, magnifies: true
    )
}
