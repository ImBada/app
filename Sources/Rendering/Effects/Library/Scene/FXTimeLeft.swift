extension FXDefinition {
    /// The time left until a time of day, in Clock's digits. It stays at zero for an hour after,
    /// then counts to the next day's.
    static let timeLeft = FXDefinition(
        id: "time-left", displayName: "Time Left", category: .scene, parameters: [
            FXParameter(id: "until", kind: .time(default: 0), label: "Until"),
            FXParameter(id: "font", kind: .font(default: FXFont.expandedBlack), label: "Font"),
            FXParameter(id: "center", kind: .point(default: SIMD2(0.5, 0.5)), label: "Center"),
            FXParameter(id: "size", kind: .slider(range: 0.03...0.8, default: 0.16), label: "Size", format: .percent),
            FXParameter(id: "minus", kind: .toggle(default: false), label: "Minus sign"),
            // The shader reads the option's index as the number of digits.
            FXParameter(id: "milliseconds", kind: .dropdown(options: ["Off", "1 digit", "2 digits", "3 digits"],
                                                            default: "Off"), label: "Milliseconds"),
            FXParameter(id: "color", kind: .color(default: SIMD4(1, 1, 1, 1)), label: "Color", takesAlpha: true),
            FXParameter(id: "glow", kind: .slider(range: 0...1, default: 0.5), label: "Glow", format: .percent),
            FXParameter(id: "dim", kind: .slider(range: 0...1, default: 0), label: "Background dim", format: .percent)
        ], fragment: "fxTimeLeft", drawsAlone: true, animated: true, timeOfDay: true,
        // A frame a second, from an hour and a second left (FXPreviewsTests).
        previewLoop: FXPreviewLoop(frames: 4, duration: 4),
        glyphLookup: FXGlyphLookup(characters: FXClockShapes.characters, font: "font") {
            try FXCountdownShapes.texture(of: FXClockShapes.sheet($0), device: $1)
        }
    )
}
