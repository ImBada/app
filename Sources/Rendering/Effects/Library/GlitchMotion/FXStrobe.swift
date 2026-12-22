extension FXDefinition {
    static let strobe = FXDefinition(
        id: "strobe", displayName: "Strobe", category: .glitchMotion, parameters: [
            FXParameter(id: "speed", kind: .slider(range: 0...30, default: 8), label: "Speed", format: .hertz,
                        automatable: false, beats: .rate),
            FXParameter(id: "color", kind: .color(default: SIMD4(1, 1, 1, 1)), label: "Color")
        ], fragment: "fxStrobe", animated: true, timeFromAppearance: true,
        // A flash and a gap: 2 Hz at its preview speed, within the three
        // flashes a second that photosensitivity guidelines allow.
        previewLoop: FXPreviewLoop(frames: 2, duration: 0.5)
    )
}
