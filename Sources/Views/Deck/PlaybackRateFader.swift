import SwiftUI

struct PlaybackRateFader: View {
    @ObservedObject var playerViewModel: PlayerViewModel
    @ObservedObject var midi: MIDIViewModel
    @ObservedObject private var settings = AppSettings.shared

    @State private var isHovering = false
    @State private var showTutorialHint = false

    private static let tutorialShownKey = DeckTutorialState.shownKey

    private var pitchPercent: Float {
        (playerViewModel.basePlaybackRate - DeckPlaybackRate.defaultRate) * 100
    }

    var body: some View {
        VStack(spacing: 2) {
            if midi.isMappingMode {
                PlaybackRateResetMappingTarget(midi: midi)
            } else {
                Text(String(format: "%+.1f%%", pitchPercent))
                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                    .foregroundColor(abs(pitchPercent) < 0.05 ? .white.opacity(0.7) : .orange)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity)
            }

            MappableFader(action: .playbackRate, midi: midi) {
                PlaybackRateTrack(
                    rate: playerViewModel.basePlaybackRate,
                    range: settings.playbackRateRange,
                    isHovering: isHovering,
                    onRateChange: playerViewModel.setBasePlaybackRate,
                    onEditingChanged: {
                        midi.setLocalEditing(.playbackRate, isEditing: $0)
                    }
                )
            }
            .frame(minHeight: 44)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 5)
        .frame(width: 38)
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.black.opacity(0.22))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.white.opacity(0.07), lineWidth: 1)
        )
        .overlay {
            RightClickOverlay { _ in
                playerViewModel.setBasePlaybackRate(DeckPlaybackRate.defaultRate)
            }
        }
        .overlay {
            if showTutorialHint && !midi.isMappingMode {
                ZStack {
                    VStack(spacing: 1) {
                        Text("RATE")
                        Text("FADER")

                        Rectangle()
                            .fill(Color.white.opacity(0.25))
                            .frame(width: 18, height: 1)
                            .padding(.vertical, 2)

                        Text("RIGHT")
                        Text("CLICK")
                        Text("RESET")
                            .foregroundColor(.orange)
                    }
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.opacity(0.88))

                    RightClickOverlay { _ in
                        playerViewModel.setBasePlaybackRate(DeckPlaybackRate.defaultRate)
                        dismissTutorialHint()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    dismissTutorialHint()
                }
                .transition(.opacity)
            }
        }
        .onHover { isHovering = $0 }
        .onAppear {
            if !UserDefaults.standard.bool(forKey: Self.tutorialShownKey) {
                withAnimation(.easeIn(duration: 0.3)) {
                    showTutorialHint = true
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showWaveformHint)) { _ in
            withAnimation(.easeIn(duration: 0.3)) {
                showTutorialHint = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dismissWaveformHint)) { _ in
            withAnimation(.easeOut(duration: 0.35)) {
                showTutorialHint = false
            }
        }
        .help(helpText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback rate")
        .accessibilityValue(String(format: "%+.1f percent", pitchPercent))
        .accessibilityAdjustableAction { direction in
            adjustRate(direction)
        }
    }

    private var helpText: String {
        let reach = DeckPlaybackRate.reachLabel(for: settings.playbackRateRange)
        return "Playback rate \(reach) · Right-click to reset to 0%"
    }

    private func adjustRate(_ direction: AccessibilityAdjustmentDirection) {
        let step: Float
        switch direction {
        case .increment: step = 0.01
        case .decrement: step = -0.01
        @unknown default: return
        }
        let adjustedRate: Float = playerViewModel.basePlaybackRate + step
        playerViewModel.setBasePlaybackRate(adjustedRate)
    }

    private func dismissTutorialHint() {
        withAnimation(.easeOut(duration: 0.35)) {
            showTutorialHint = false
        }
        UserDefaults.standard.set(true, forKey: Self.tutorialShownKey)
        NotificationCenter.default.post(name: .dismissWaveformHint, object: nil)
    }
}

private struct PlaybackRateResetMappingTarget: View {
    @ObservedObject var midi: MIDIViewModel

    @State private var isHovering = false

    private var isPending: Bool {
        midi.pendingAction == .playbackRateReset
    }

    private var hasMapping: Bool {
        midi.store.hasMapping(for: .playbackRateReset)
    }

    var body: some View {
        Button {
            midi.selectActionForMapping(.playbackRateReset)
        } label: {
            Text("RESET")
                .font(.system(size: 7, weight: .bold, design: .rounded))
                .foregroundColor(.white.opacity(0.8))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: 14)
                .background(
                    RoundedRectangle(cornerRadius: 3)
                        .fill(backgroundColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(borderColor, lineWidth: isPending ? 2 : 1)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(helpText)
    }

    private var backgroundColor: Color {
        if isPending { return .orange.opacity(0.3) }
        if hasMapping { return .green.opacity(isHovering ? 0.25 : 0.12) }
        return .orange.opacity(isHovering ? 0.15 : 0.08)
    }

    private var borderColor: Color {
        if isPending { return .orange }
        if hasMapping { return .green.opacity(0.6) }
        return .orange.opacity(0.4)
    }

    private var helpText: String {
        if isPending { return "Press a MIDI button, OSC control, or keyboard key to assign..." }
        if let mapping = midi.store.displayString(for: .playbackRateReset) {
            return "Rate Reset — \(mapping)"
        }
        return "Click to assign MIDI/OSC/Key → Rate Reset"
    }
}

private struct PlaybackRateTrack: View {
    let rate: Float
    let range: DeckPlaybackRate.Range
    let isHovering: Bool
    let onRateChange: (Float) -> Void
    var onEditingChanged: (Bool) -> Void = { _ in }

    @State private var isEditing = false

    private var normalizedPosition: Float {
        DeckPlaybackRate.normalizedPosition(for: rate, in: range)
    }

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                drawTrack(context: &context, size: size)
            }
            .contentShape(Rectangle())
            .gesture(dragGesture(height: geometry.size.height))
        }
        .onDisappear {
            if isEditing {
                isEditing = false
                onEditingChanged(false)
            }
        }
    }

    private func dragGesture(height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !isEditing {
                    isEditing = true
                    onEditingChanged(true)
                }
                let usableHeight = max(height - 6, 1)
                let y = min(usableHeight, max(0, value.location.y - 3))
                let position = Float(y / usableHeight)
                onRateChange(DeckPlaybackRate.rate(forNormalizedPosition: position, in: range))
            }
            .onEnded { _ in
                isEditing = false
                onEditingChanged(false)
            }
    }

    private func drawTrack(context: inout GraphicsContext, size: CGSize) {
        let knobHeight: CGFloat = 6
        let normalized = CGFloat(normalizedPosition)
        let knobY = normalized * (size.height - knobHeight)
        let centerY = size.height / 2
        let trackRect = CGRect(
            x: size.width / 2 - 3,
            y: knobHeight / 2,
            width: 6,
            height: size.height - knobHeight
        )

        context.fill(
            Path(roundedRect: trackRect, cornerRadius: 3),
            with: .color(.black.opacity(0.5))
        )
        context.stroke(
            Path(roundedRect: trackRect, cornerRadius: 3),
            with: .color(.white.opacity(0.14)),
            lineWidth: 1
        )

        drawMark(in: &context, size: size, y: size.height * 0.25, opacity: 0.12)
        drawMark(in: &context, size: size, y: size.height * 0.75, opacity: 0.12)
        drawMark(in: &context, size: size, y: centerY, opacity: 0.3, fullWidth: true)

        if abs(normalizedPosition - 0.5) > 0.001 {
            let fillY = min(centerY, knobY + knobHeight / 2)
            let fillHeight = abs(centerY - (knobY + knobHeight / 2))
            let fillRect = CGRect(
                x: size.width / 2 - 2,
                y: fillY,
                width: 4,
                height: fillHeight
            )
            context.fill(
                Path(roundedRect: fillRect, cornerRadius: 2),
                with: .color(.orange.opacity(0.55))
            )
        }

        let knobRect = CGRect(x: 2, y: knobY, width: size.width - 4, height: knobHeight)
        context.fill(
            Path(roundedRect: knobRect, cornerRadius: 2),
            with: .color((isHovering || isEditing) ? .orange : .white.opacity(0.82))
        )
        context.stroke(
            Path(roundedRect: knobRect, cornerRadius: 2),
            with: .color(.black.opacity(0.65)),
            lineWidth: 1
        )
    }

    private func drawMark(
        in context: inout GraphicsContext,
        size: CGSize,
        y: CGFloat,
        opacity: Double,
        fullWidth: Bool = false
    ) {
        let inset: CGFloat = fullWidth ? 2 : size.width / 2 - 7
        var mark = Path()
        mark.move(to: CGPoint(x: inset, y: y))
        mark.addLine(to: CGPoint(x: size.width - inset, y: y))
        context.stroke(mark, with: .color(.white.opacity(opacity)), lineWidth: 1)
    }
}
