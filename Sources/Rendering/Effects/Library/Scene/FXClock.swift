extension FXDefinition {
    /// The Mac's local time, in digits that light the picture around them.
    static let clock = FXDefinition(
        id: "clock", displayName: "Clock", category: .scene, parameters: [
            FXParameter(id: "font", kind: .font(default: FXFont.expandedBlack), label: "Font"),
            FXParameter(id: "center", kind: .point(default: SIMD2(0.5, 0.5)), label: "Center"),
            FXParameter(id: "size", kind: .slider(range: 0.03...0.8, default: 0.16), label: "Size", format: .percent),
            FXParameter(id: "format", kind: .dropdown(options: ["24-hour", "12-hour"], default: "24-hour"), label: "Format"),
            FXParameter(id: "seconds", kind: .toggle(default: true), label: "Seconds"),
            // Only after the seconds. The shader reads the option's index as the number of digits.
            FXParameter(id: "milliseconds", kind: .dropdown(options: ["Off", "1 digit", "2 digits", "3 digits"],
                                                            default: "Off"), label: "Milliseconds"),
            FXParameter(id: "color", kind: .color(default: SIMD4(1, 1, 1, 1)), label: "Color", takesAlpha: true),
            FXParameter(id: "glow", kind: .slider(range: 0...1, default: 0.5), label: "Glow", format: .percent),
            FXParameter(id: "dim", kind: .slider(range: 0...1, default: 0), label: "Background dim", format: .percent)
        ], fragment: "fxClock", drawsAlone: true, animated: true, timeOfDay: true,
        // A frame a second, from 10:09:58 (FXPreviewsTests).
        previewLoop: FXPreviewLoop(frames: 4, duration: 4),
        glyphLookup: FXGlyphLookup(characters: FXClockShapes.characters, font: "font") {
            try FXCountdownShapes.texture(of: FXClockShapes.sheet($0), device: $1)
        }
    )
}

enum FXClockShapes {
    /// The digits and the letters of AM and PM (FXClock.metal finds them by place). Every digit
    /// takes the widest one's advance, and so do A and P, so the time does not shift as it runs.
    static let characters = "0123456789APM"

    static func sheet(_ text: FXText, cell: Int = 320) -> FXDistanceField {
        var sheet = FXCountdownShapes.glyphs(text, cell: cell, widest: 1.5)
        let row = sheet.height - 1
        for alike in [0..<10, 10..<12] {
            let widest = alike.map { sheet.values[row * sheet.width + $0] }.max()!
            for index in alike { sheet.set(widest, x: index, y: row) }
        }
        return sheet
    }
}
