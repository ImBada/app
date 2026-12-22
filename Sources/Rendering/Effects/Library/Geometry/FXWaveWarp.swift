extension FXDefinition {
    static let waveWarp = FXDefinition(
        id: "wave-warp", displayName: "Wave Warp", category: .geometry, parameters: [
            FXParameter(id: "amount", kind: .slider(range: 0...0.25, default: 0.03), label: "Amount"),
            FXParameter(id: "frequency", kind: .slider(range: 0.5...20, default: 4), label: "Frequency"),
            FXParameter(id: "speed", kind: .slider(range: -5...5, default: 1), label: "Speed",
                        automatable: false, beats: FXBeatChoices(use: .rate, periods: [0.5, 1, 2, 4, 16])),
            FXParameter(id: "direction", kind: .dropdown(options: ["Horizontal", "Vertical"], default: "Horizontal"), label: "Direction")
        ], fragment: "fxWaveWarp", animated: true,
        // Speed 1 is one cycle a second.
        previewLoop: FXPreviewLoop(frames: 24, duration: 1)
    )
}
