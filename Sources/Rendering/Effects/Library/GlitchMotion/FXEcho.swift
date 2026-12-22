extension FXDefinition {
    /// Echoes are stored frames, `interval` apart by time, so they keep the
    /// same spacing at any refresh rate. Eight echoes need nine frames: the
    /// newest is up to one interval old.
    static let echo = FXDefinition(
        id: "echo", displayName: "Echo", category: .glitchMotion, parameters: [
            FXParameter(id: "interval", kind: .slider(range: 0.02...0.5, default: 0.1), label: "Interval",
                        format: .milliseconds, automatable: false,
                        beats: FXBeatChoices(use: .frameInterval, periods: [0.125, 0.25, 0.5, 1], initial: 0.25)),
            FXParameter(id: "count", kind: .slider(range: 1...8, default: 4), label: "Echoes", format: .integer),
            FXParameter(id: "decay", kind: .slider(range: 0...1, default: 0.3), label: "Decay"),
            FXParameter(id: "mode", kind: .dropdown(options: ["Average", "Lighten"], default: "Average"), label: "Mode")
        ], fragment: "fxEcho",
        frames: FXFrameHistory(capacity: 9, interval: { values in Double(values.float("interval")) },
                               taps: { values in (1...8).map { Double($0) * Double(values.float("interval")) } }),
        identityWhen: { values in values.float("decay") == 1 }
    )
}
