extension FXDefinition {
    /// Keeps 16 frames over the delay, so a 0.25 s delay stores every frame
    /// at 60 Hz and longer ones step more coarsely.
    static let timeGlitch = FXDefinition(
        id: "time-glitch", displayName: "Time Glitch", category: .glitchMotion, parameters: [
            FXParameter(id: "mode", kind: .dropdown(options: ["RGB", "Block"], default: "RGB"), label: "Mode"),
            FXParameter(id: "delay", kind: .slider(range: 0.05...1, default: 0.3), label: "Max delay",
                        format: .milliseconds, automatable: false),
            FXParameter(id: "block", kind: .slider(range: 0.02...0.5, default: 0.1), label: "Block size",
                        format: .percent),
            FXParameter(id: "speed", kind: .slider(range: 0...30, default: 2), label: "Speed", format: .hertz,
                        automatable: false, beats: .rate)
        ], fragment: "fxTimeGlitch",
        frames: FXFrameHistory(capacity: 16, interval: { values in Double(values.float("delay")) / 15 },
                               // RGB mode's half and full delay.
                               taps: { values in [0.5, 1].map { $0 * Double(values.float("delay")) } }),
        animated: true,
        // Its delays change twice a second, so a cut cannot show.
        previewLoop: FXPreviewLoop(frames: 24, duration: 1)
    )
}
