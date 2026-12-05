import SwiftUI

struct WebBrowserVolumeControl: View {
    @ObservedObject var tab: WebBrowserTab
    let midi: MIDIViewModel

    /// While the slider is dragged, MIDI/OSC Volume values wait (as on a Deck).
    @State private var isDragging = false

    private func setDragging(_ dragging: Bool) {
        guard isDragging != dragging else { return }
        isDragging = dragging
        midi.setLocalEditing(.volume, isEditing: dragging)
    }

    private var effectivelyMuted: Bool {
        tab.isPageMuted || tab.volume <= 0.001
    }

    private var displayedVolume: Double {
        tab.isPageMuted ? 0 : tab.volume
    }

    var body: some View {
        HStack(spacing: 5) {
            WebBrowserIconButton(
                icon: effectivelyMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                isActive: effectivelyMuted,
                activeColor: .orange,
                width: 24,
                height: 24,
                help: effectivelyMuted ? "Unmute Tab Audio" : "Mute Tab Audio"
            ) {
                tab.toggleMute()
            }
            .webBrowserMappable(.muteToggle, midi: midi)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let level = max(0, min(1, displayedVolume))

                Canvas { context, size in
                    let barH: CGFloat = 8
                    let y = (size.height - barH) / 2
                    let trackRect = CGRect(x: 0, y: y, width: size.width, height: barH)
                    context.fill(Path(roundedRect: trackRect, cornerRadius: 2), with: .color(Color(red: 0.04, green: 0.04, blue: 0.06)))
                    context.stroke(Path(roundedRect: trackRect, cornerRadius: 2), with: .color(.white.opacity(0.10)), lineWidth: 1)

                    let fillW = size.width * CGFloat(level)
                    if fillW > 0.5 {
                        let fillRect = CGRect(x: 1, y: y + 1, width: max(0, fillW - 2), height: barH - 2)
                        context.fill(
                            Path(roundedRect: fillRect, cornerRadius: 1.5),
                            with: .color(effectivelyMuted ? .orange.opacity(0.5) : .cyan.opacity(0.7))
                        )
                    }

                    let handleX = max(1, min(size.width - 3, fillW - 1))
                    let handleRect = CGRect(x: handleX, y: y - 2, width: 2.5, height: barH + 4)
                    context.fill(Path(roundedRect: handleRect, cornerRadius: 1), with: .color(.white.opacity(0.9)))
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            setDragging(true)
                            let raw = max(0, min(1, Double(drag.location.x / width)))
                            let stepped = (raw * 100).rounded() / 100.0
                            tab.setVolume(stepped)
                        }
                        .onEnded { _ in
                            setDragging(false)
                        }
                )
            }
            .onDisappear { setDragging(false) }
            .frame(width: 60, height: 24)
            .help("Tab audio volume (\(Int((displayedVolume * 100).rounded()))%)")
            .webBrowserMappable(.volume, midi: midi, cornerRadius: 4)
        }
    }
}
