import SwiftUI

struct WebBrowserRateControl: View {
    @ObservedObject var tab: WebBrowserTab
    let midi: MIDIViewModel
    let isEnabled: Bool

    /// While the fader is dragged, MIDI/OSC Rate Fader values wait (as on a Deck).
    @State private var isDraggingFader = false

    @ObservedObject private var settings = AppSettings.shared

    private static let presets: [Double] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    private var baseRate: Double { tab.playbackRate }
    private var liveRate: Double { tab.effectivePlaybackRate }
    private var isNudging: Bool { tab.isSpeedNudging }
    private var isModified: Bool { abs(liveRate - 1.0) > 0.01 }

    private var slowRate: Double { Double(settings.slowRate) }
    private var fastRate: Double { Double(settings.fastRate) }

    private var normalizedBaseRate: Double {
        WebBrowserTab.normalizedFader(forRate: baseRate)
    }

    private var unityNormalized: Double { 0.5 }

    private var badgeAccentColor: Color {
        if let nudge = tab.activeNudgeRate {
            return nudge < 1.0 ? .cyan : .orange
        }
        return .orange
    }

    var body: some View {
        // Both nudge buttons drop their rate together when the bar is too narrow for it.
        ViewThatFits(in: .horizontal) {
            controls(isCompact: false)
            controls(isCompact: true)
        }
    }

    private func controls(isCompact: Bool) -> some View {
        HStack(spacing: 4) {
            // Momentary hold SLOW nudge (matches Deck's AppSettings.shared.slowRate)
            WebBrowserHoldSpeedButton(
                tabID: tab.id,
                label: isCompact ? "◀" : "◀ \(Self.formatCompactRate(slowRate))",
                isCompact: isCompact,
                accentColor: .cyan,
                isEnabled: isEnabled,
                helpText: "Hold to temporarily slow to \(String(format: "%.2f×", slowRate)) (matches Deck Speed Control setting)",
                onPress: { tab.beginSpeedNudge(slowRate) },
                onRelease: { tab.endSpeedNudge() }
            )
            .webBrowserMappable(.nudgeSlow, midi: midi, cornerRadius: 4)

            // Live speed readout (click to reset base speed, right-click for presets)
            Button {
                tab.resetPlaybackRate()
            } label: {
                Text(String(format: "%.2f×", liveRate))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(
                        !isEnabled ? .white.opacity(0.25)
                            : isModified ? badgeAccentColor : .white.opacity(0.8)
                    )
                    .monospacedDigit()
                    .frame(width: 42, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(isNudging && isEnabled ? badgeAccentColor.opacity(0.16) : Color.white.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(
                                (isModified || isNudging) && isEnabled
                                    ? badgeAccentColor.opacity(isNudging ? 0.7 : 0.45)
                                    : Color.white.opacity(0.08),
                                lineWidth: 1
                            )
                    )
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .contextMenu {
                ForEach(Self.presets, id: \.self) { preset in
                    Button(Self.formatCompactRate(preset)) {
                        tab.setPlaybackRate(preset)
                    }
                }
            }
            .help("Playback speed — click to reset to 1.00×, right-click for presets")
            .webBrowserMappable(.playbackRateReset, midi: midi, cornerRadius: 4)

            // Momentary hold FAST nudge (matches Deck's AppSettings.shared.fastRate)
            WebBrowserHoldSpeedButton(
                tabID: tab.id,
                label: isCompact ? "▶" : "\(Self.formatCompactRate(fastRate)) ▶",
                isCompact: isCompact,
                accentColor: .orange,
                isEnabled: isEnabled,
                helpText: "Hold to temporarily speed up to \(String(format: "%.2f×", fastRate)) (matches Deck Speed Control setting)",
                onPress: { tab.beginSpeedNudge(fastRate) },
                onRelease: { tab.endSpeedNudge() }
            )
            .webBrowserMappable(.nudgeFast, midi: midi, cornerRadius: 4)

            // Precision hardware horizontal rate fader (1.00x dead-center)
            GeometryReader { geo in
                let width = max(1, geo.size.width)

                Canvas { context, size in
                    drawRateFader(context: &context, size: size)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            guard isEnabled else { return }
                            setFaderDragging(true)
                            let f = max(0, min(1, Double(drag.location.x / width)))
                            let next = WebBrowserTab.snappedRate(forNormalizedFader: f)
                            if abs(next - tab.playbackRate) >= 0.001 {
                                tab.setPlaybackRate(next)
                            }
                        }
                        .onEnded { _ in
                            setFaderDragging(false)
                        }
                )
            }
            // A fader removed mid-drag (e.g. the compact layout swapping in) never sees its
            // drag end.
            .onDisappear { setFaderDragging(false) }
            .frame(width: 74, height: 24)
            .help("Drag to adjust sustained playback speed (0.25× – 2.00×)")
            .webBrowserMappable(.playbackRate, midi: midi, cornerRadius: 4)
        }
    }

    private func setFaderDragging(_ dragging: Bool) {
        guard isDraggingFader != dragging else { return }
        isDraggingFader = dragging
        midi.setLocalEditing(.playbackRate, isEditing: dragging)
    }

    private func drawRateFader(context: inout GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let slotHeight: CGFloat = 6
        let slotRect = CGRect(x: 3, y: (h - slotHeight) / 2, width: max(1, w - 6), height: slotHeight)

        context.fill(Path(roundedRect: slotRect, cornerRadius: 3), with: .color(.black.opacity(0.55)))
        context.stroke(Path(roundedRect: slotRect, cornerRadius: 3), with: .color(.white.opacity(0.12)), lineWidth: 1)

        // 1.00x unity detent tick
        let unityX = slotRect.minX + slotRect.width * CGFloat(unityNormalized)
        let detentRect = CGRect(x: floor(unityX) + 0.5, y: 3, width: 1, height: h - 6)
        context.fill(Path(detentRect), with: .color(.white.opacity(0.32)))

        // Precision rectangular fader cap with center hairline
        let capWidth: CGFloat = 9
        let capHeight: CGFloat = 15
        let knobCenterX = slotRect.minX + slotRect.width * CGFloat(normalizedBaseRate)
        let capX = max(0, min(w - capWidth, knobCenterX - capWidth / 2))
        let capRect = CGRect(x: capX, y: (h - capHeight) / 2, width: capWidth, height: capHeight)

        let capFill: Color = !isEnabled
            ? .white.opacity(0.18)
            : (abs(baseRate - 1.0) > 0.01 ? .orange : Color(white: 0.78))
        context.fill(Path(roundedRect: capRect, cornerRadius: 2), with: .color(capFill))

        let capLine = CGRect(x: capRect.midX - 0.5, y: capRect.minY + 3, width: 1, height: capRect.height - 6)
        context.fill(Path(capLine), with: .color(.black.opacity(0.55)))
    }

    private static func formatCompactRate(_ rate: Double) -> String {
        let formatted = String(format: "%.2f", rate)
            .replacingOccurrences(of: "0$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)
        return "\(formatted)×"
    }
}

private struct WebBrowserHoldSpeedButton: View {
    let tabID: UUID
    let label: String
    /// Shows only the arrow in a square button; the rate stays in the tooltip.
    let isCompact: Bool
    let accentColor: Color
    let isEnabled: Bool
    let helpText: String
    let onPress: () -> Void
    let onRelease: () -> Void

    @State private var isPressed = false
    @State private var isHovering = false

    private var highlight: Bool { isPressed && isEnabled }

    private var foregroundColor: Color {
        !isEnabled ? .white.opacity(0.22) : highlight ? accentColor : .white.opacity(0.8)
    }

    private var fillColor: Color {
        if highlight { return accentColor.opacity(0.22) }
        return isHovering && isEnabled ? Color.white.opacity(0.11) : Color.white.opacity(0.055)
    }

    private var strokeColor: Color {
        highlight ? accentColor.opacity(0.75) : Color.white.opacity(0.08)
    }

    private var labelText: some View {
        Text(label)
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .foregroundColor(foregroundColor)
    }

    var body: some View {
        labelText
            .padding(.horizontal, isCompact ? 0 : 6)
            .frame(width: isCompact ? 24 : nil, height: 24)
            .background(RoundedRectangle(cornerRadius: 4).fill(fillColor))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(strokeColor, lineWidth: 1))
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard isEnabled, !isPressed else { return }
                        isPressed = true
                        onPress()
                    }
                    .onEnded { _ in
                        guard isPressed else { return }
                        isPressed = false
                        onRelease()
                    }
            )
            .onDisappear {
                if isPressed {
                    isPressed = false
                    onRelease()
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled, isPressed {
                    isPressed = false
                    onRelease()
                }
            }
            .onChange(of: tabID) { _, _ in
                isPressed = false
            }
            .help(helpText)
    }
}
