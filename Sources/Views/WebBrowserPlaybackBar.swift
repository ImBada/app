import SwiftUI

/// Shared dark hardware icon button with consistent hover and active states for Web Browser controls.
struct WebBrowserIconButton: View {
    let icon: String
    var isActive: Bool = false
    var activeColor: Color = .cyan
    var disabled: Bool = false
    var width: CGFloat = 26
    var height: CGFloat = 24
    let help: String
    let action: () -> Void

    @State private var isHovering = false

    private var fillColor: Color {
        if isActive && !disabled {
            return activeColor.opacity(isHovering ? 0.24 : 0.16)
        }
        if isHovering && !disabled {
            return Color.white.opacity(0.12)
        }
        return Color.white.opacity(0.06)
    }

    private var strokeColor: Color {
        if isActive && !disabled {
            return activeColor.opacity(isHovering ? 0.65 : 0.45)
        }
        if isHovering && !disabled {
            return Color.white.opacity(0.16)
        }
        return Color.white.opacity(0.08)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(
                    disabled ? .white.opacity(0.22)
                        : isActive ? activeColor : .white.opacity(isHovering ? 0.95 : 0.82)
                )
                .frame(width: width, height: height)
                .background(RoundedRectangle(cornerRadius: 5).fill(fillColor))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(strokeColor, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

// MARK: - Input Mapping

extension View {
    /// Lets a playback-bar control be assigned to MIDI, OSC or a key, like the Deck's controls.
    func webBrowserMappable(_ action: MIDIAction, midi: MIDIViewModel, cornerRadius: CGFloat = 5) -> some View {
        modifier(WebBrowserMappableControl(action: action, midi: midi, cornerRadius: cornerRadius))
    }
}

/// In mapping mode, covers the control so a click picks its action for assignment instead of
/// operating it (disabled controls included), colored like the Deck's mappable buttons.
private struct WebBrowserMappableControl: ViewModifier {
    let action: MIDIAction
    @ObservedObject var midi: MIDIViewModel
    let cornerRadius: CGFloat

    @State private var isHovering = false

    private var isPending: Bool { midi.pendingAction == action }
    private var hasMapping: Bool { midi.store.hasMapping(for: action) }

    func body(content: Content) -> some View {
        content.overlay {
            if midi.isMappingMode {
                let shape = RoundedRectangle(cornerRadius: cornerRadius)
                shape
                    .fill(fillColor)
                    .overlay(shape.stroke(borderColor, lineWidth: isPending ? 2 : 1))
                    .contentShape(shape)
                    .onTapGesture { midi.selectActionForMapping(action) }
                    .onHover { isHovering = $0 }
                    .help(helpText)
            }
        }
    }

    private var fillColor: Color {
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
        let inputs = action.requiresMIDICC ? "MIDI CC/OSC" : "MIDI/OSC/Key"
        if isPending {
            return action.requiresMIDICC
                ? "Move a MIDI CC or OSC control to assign..."
                : "Press a MIDI button, OSC control, or keyboard key to assign..."
        }
        if let displayString = midi.store.displayString(for: action) {
            return "\(action.rawValue) — \(displayString). Click to assign another \(inputs)"
        }
        return "Click to assign \(inputs) → \(action.rawValue)"
    }
}

// MARK: - Bottom Dock: Deck-Style Playback Control Bar

struct WebBrowserPlaybackBar: View {
    @ObservedObject var tab: WebBrowserTab
    /// The browser's own mappings; in mapping mode a click on a control picks its action.
    let midi: MIDIViewModel

    private var video: WebBrowserDetectedMedia? {
        guard let media = tab.detectedMedia, media.sourceMode == .video else { return nil }
        return media
    }

    private var hasVideo: Bool { video != nil }
    private var isSeekable: Bool { video?.isSeekable == true }
    private var isPlaying: Bool { video?.isPlaying == true }
    private var isLoopPausedForAd: Bool { tab.isLooping && video?.isAdPlaying == true }

    var body: some View {
        HStack(spacing: 8) {
            transportCluster
            Divider().frame(height: 16).overlay(Color.white.opacity(0.12))
            WebBrowserSeekBar(tab: tab, video: video)
            Divider().frame(height: 16).overlay(Color.white.opacity(0.12))
            // Sized before the seek bar, so the timeline narrows to its minimum before the speed
            // buttons give up their labels.
            WebBrowserRateControl(tab: tab, midi: midi, isEnabled: hasVideo)
                .layoutPriority(1)
            Divider().frame(height: 16).overlay(Color.white.opacity(0.12))
            WebBrowserVolumeControl(tab: tab, midi: midi)
        }
        // The same 8 pt inset as the browser's top area.
        .padding(8)
        .background(Color(red: 0.068, green: 0.068, blue: 0.086))
    }

    private var transportCluster: some View {
        HStack(spacing: 4) {
            WebBrowserIconButton(
                icon: isPlaying ? "pause.fill" : "play.fill",
                isActive: isPlaying,
                disabled: !hasVideo,
                help: isPlaying ? "Pause" : "Play"
            ) {
                tab.togglePlayPause()
            }
            .webBrowserMappable(.playPause, midi: midi)

            WebBrowserCueButton(
                tabID: tab.id,
                isActive: tab.isCueHeld,
                isEnabled: isSeekable,
                cuePointFormatted: TimeFormatter.format(seconds: tab.cuePointSeconds),
                onPress: { tab.cuePress() },
                onRelease: { tab.cueRelease() },
                onSetCueHere: { tab.setCuePointHere() }
            )
            .webBrowserMappable(.cue, midi: midi)

            WebBrowserIconButton(
                icon: "repeat",
                isActive: tab.isLooping,
                activeColor: isLoopPausedForAd ? .yellow : .cyan,
                disabled: !isSeekable,
                help: isLoopPausedForAd
                    ? "Loop temporarily paused during ad — resumes automatically for main video (Click to disable)"
                    : (tab.isLooping ? "Loop ON (Click to disable)" : "Loop OFF (Click to enable)")
            ) {
                tab.toggleLoop()
            }
            .webBrowserMappable(.loopToggle, midi: midi)

            WebBrowserIconButton(
                icon: "gobackward.5",
                disabled: !isSeekable,
                help: "Back 5s"
            ) {
                tab.seekBy(-WebBrowserMIDIController.seekStep)
            }
            .webBrowserMappable(.seekBackward, midi: midi)

            WebBrowserIconButton(
                icon: "goforward.5",
                disabled: !isSeekable,
                help: "Forward 5s"
            ) {
                tab.seekBy(WebBrowserMIDIController.seekStep)
            }
            .webBrowserMappable(.seekForward, midi: midi)
        }
    }
}

/// A monospaced time as wide as `template`, which reserves the label's width.
private struct TimeLabel: View {
    let text: String
    let template: String
    let alignment: Alignment
    let weight: Font.Weight
    let color: Color

    var body: some View {
        ZStack(alignment: alignment) {
            Text(template).hidden()
            Text(text).foregroundColor(color)
        }
        .font(.system(size: 10, weight: weight, design: .monospaced))
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
    }
}

// MARK: - DJ CUE Button

private struct WebBrowserCueButton: View {
    let tabID: UUID
    let isActive: Bool
    let isEnabled: Bool
    let cuePointFormatted: String
    let onPress: () -> Void
    let onRelease: () -> Void
    let onSetCueHere: () -> Void

    @State private var isPressed = false
    @State private var isHovering = false

    private var highlight: Bool { (isPressed || isActive) && isEnabled }

    var body: some View {
        Text("CUE")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundColor(
                !isEnabled ? .white.opacity(0.22)
                    : highlight ? .orange : .white.opacity(0.85)
            )
            .frame(width: 34, height: 24)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        highlight
                            ? Color.orange.opacity(0.18)
                            : (isHovering && isEnabled ? Color.white.opacity(0.12) : Color.white.opacity(0.06))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(highlight ? Color.orange.opacity(0.6) : Color.white.opacity(0.08), lineWidth: 1)
            )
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
            .contextMenu {
                Button("Set CUE Point Here") {
                    onSetCueHere()
                }
                .disabled(!isEnabled)
            }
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
            .help("CUE (\(cuePointFormatted)) — Hold while paused to preview, press while playing to jump back. Right-click to set CUE here.")
    }
}

// MARK: - Hardware Timeline Seek Bar

private struct WebBrowserSeekBar: View {
    @ObservedObject var tab: WebBrowserTab
    let video: WebBrowserDetectedMedia?

    @State private var dragFraction: Double?
    @State private var hoverFraction: Double?
    @State private var showRemainingTime = false

    /// Room for both time labels and a usable timeline.
    static let minimumWidth: CGFloat = 200

    private var isSeekable: Bool { video?.isSeekable == true }
    private var duration: Double { video?.duration ?? 0 }

    private var displayedSeconds: Double {
        guard let video, isSeekable else { return 0 }
        if let dragFraction {
            return dragFraction * video.duration
        }
        return video.currentTime
    }

    private var progressFraction: Double {
        guard isSeekable, duration > 0 else { return 0 }
        if let dragFraction { return max(0, min(1, dragFraction)) }
        return max(0, min(1, (video?.currentTime ?? 0) / duration))
    }

    private var cueFraction: Double? {
        guard isSeekable, duration > 0, tab.cuePointSeconds > 0 else { return nil }
        return max(0, min(1, tab.cuePointSeconds / duration))
    }

    /// The duration with its digits as zeros ("00:00", or "000:00" past 100 minutes). Both time
    /// labels reserve exactly this width, so the timeline sits next to them without empty space
    /// and does not shift while the time counts.
    private var timeTemplate: String {
        String(TimeFormatter.format(seconds: duration).map { $0.isNumber ? "0" : $0 })
    }

    private var trailingTimeLabel: String {
        guard isSeekable else { return "00:00" }
        if showRemainingTime {
            let remaining = max(0, duration - displayedSeconds)
            return "-\(TimeFormatter.format(seconds: remaining))"
        }
        return TimeFormatter.format(seconds: duration)
    }

    var body: some View {
        HStack(spacing: 6) {
            if tab.sourceMode == .canvas {
                canvasModeTimeline
            } else if let video, video.isLiveStream {
                liveStreamTimeline
            } else if video == nil {
                noVideoTimeline
            } else {
                TimeLabel(
                    text: TimeFormatter.format(seconds: displayedSeconds),
                    template: timeTemplate,
                    alignment: .trailing,
                    weight: .semibold,
                    color: dragFraction != nil ? .cyan : .white.opacity(0.85)
                )

                timelineTrack

                Button {
                    showRemainingTime.toggle()
                } label: {
                    TimeLabel(
                        text: trailingTimeLabel,
                        template: showRemainingTime ? "-" + timeTemplate : timeTemplate,
                        alignment: .leading,
                        weight: .medium,
                        color: .white.opacity(0.5)
                    )
                }
                .buttonStyle(.plain)
                .help(showRemainingTime ? "Remaining time (click for total duration)" : "Total duration (click for remaining time)")
            }
        }
        .frame(minWidth: Self.minimumWidth, maxWidth: .infinity)
        .onChange(of: tab.id) { _, _ in
            dragFraction = nil
            hoverFraction = nil
        }
    }

    private var canvasModeTimeline: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                    .font(.system(size: 8.5, weight: .bold))
                Text("CANVAS")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
            }
            .foregroundColor(.cyan)
            .padding(.horizontal, 7)
            .frame(height: 16)
            .background(Color.cyan.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(Color.cyan.opacity(0.38), lineWidth: 1)
            )

            Text("REAL-TIME GPU FEED")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.45))
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(
                    LinearGradient(
                        colors: [Color.cyan.opacity(0.10), Color(red: 0.042, green: 0.044, blue: 0.062)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.cyan.opacity(0.24), lineWidth: 1)
        )
    }

    private var noVideoTimeline: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(red: 0.042, green: 0.044, blue: 0.062))
            Text("NO VIDEO DETECTED")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.26))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 24)
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.white.opacity(0.07), lineWidth: 1)
        )
    }

    private var liveStreamTimeline: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 6, height: 6)
                    .shadow(color: .red.opacity(0.7), radius: 3)
                Text("LIVE")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.red.opacity(0.95))
            }
            .padding(.horizontal, 7)
            .frame(height: 16)
            .background(Color.red.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(Color.red.opacity(0.4), lineWidth: 1)
            )

            Text("REAL-TIME STREAM")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.45))
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(
                    LinearGradient(
                        colors: [Color.red.opacity(0.11), Color(red: 0.045, green: 0.045, blue: 0.065)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.red.opacity(0.28), lineWidth: 1)
        )
    }

    private var timelineTrack: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let activePreviewFraction = dragFraction ?? hoverFraction

            ZStack(alignment: .leading) {
                Canvas { context, size in
                    drawTimeline(context: &context, size: size)
                }

                // Inline hover / scrub timestamp badge positioned cleanly inside the track
                if isSeekable, let preview = activePreviewFraction, width >= 110 {
                    let previewText = TimeFormatter.format(seconds: preview * duration)
                    let badgeWidth: CGFloat = max(40, CGFloat(previewText.count) * 6.2 + 10)
                    let previewX = width * CGFloat(preview)
                    let placeOnLeft = previewX > width - badgeWidth - 10
                    let rawOffset = placeOnLeft ? (previewX - badgeWidth - 6) : (previewX + 6)
                    let clampedOffset = max(3, min(width - badgeWidth - 3, rawOffset))

                    Text(previewText)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundColor(dragFraction != nil ? .white : .white.opacity(0.9))
                        .frame(width: badgeWidth, height: 15)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.black.opacity(0.84))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(
                                    dragFraction != nil ? Color.red.opacity(0.65) : Color.white.opacity(0.22),
                                    lineWidth: 0.75
                                )
                        )
                        .offset(x: clampedOffset)
                        .allowsHitTesting(false)
                }

                // Right-click anywhere on the timeline to set the CUE point there
                if isSeekable {
                    RightClickOverlay { point in
                        let f = max(0, min(1, Double(point.x / width)))
                        tab.setCuePoint(atNormalized: f)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(
                        dragFraction != nil ? Color.cyan.opacity(0.45)
                            : (hoverFraction != nil && isSeekable ? Color.white.opacity(0.2) : Color.white.opacity(0.09)),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard isSeekable else {
                    hoverFraction = nil
                    return
                }
                switch phase {
                case .active(let location):
                    hoverFraction = max(0, min(1, Double(location.x / width)))
                case .ended:
                    hoverFraction = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard isSeekable else { return }
                        let f = max(0, min(1, Double(drag.location.x / width)))
                        dragFraction = f
                    }
                    .onEnded { drag in
                        guard isSeekable else {
                            dragFraction = nil
                            return
                        }
                        let f = max(0, min(1, Double(drag.location.x / width)))
                        dragFraction = nil
                        tab.seek(toNormalized: f)
                    }
            )
        }
        .frame(height: 24)
        .frame(minWidth: 90, maxWidth: .infinity)
        .help("Click or drag to seek · Right-click to set CUE point")
    }

    private func drawTimeline(context: inout GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let fullRect = CGRect(origin: .zero, size: size)

        // Recessed hardware well background (matches VJDeck ScrollingWaveformView / TrackOverviewBar)
        context.fill(Path(fullRect), with: .color(Color(red: 0.042, green: 0.044, blue: 0.062)))

        // Subtle center groove hairline
        let midY = floor(h * 0.5) + 0.5
        var centerLine = Path()
        centerLine.move(to: CGPoint(x: 0, y: midY))
        centerLine.addLine(to: CGPoint(x: w, y: midY))
        context.stroke(centerLine, with: .color(.white.opacity(0.045)), lineWidth: 1)

        // Subtle time-ruler ticks along the bottom edge (20 intervals: major at 25/50/75%)
        let tickCount = 20
        for idx in 1..<tickCount {
            let x = floor(w * CGFloat(idx) / CGFloat(tickCount)) + 0.5
            let isMajor = idx % 5 == 0
            let isMedium = idx % 2 == 0
            let tickHeight: CGFloat = isMajor ? 7 : (isMedium ? 4.5 : 2.5)
            let tickOpacity: Double = isMajor ? 0.22 : (isMedium ? 0.12 : 0.07)
            let tickRect = CGRect(x: x - 0.5, y: h - tickHeight, width: 1, height: tickHeight)
            context.fill(Path(tickRect), with: .color(.white.opacity(tickOpacity)))
        }

        guard isSeekable else { return }

        let clampedProgress = max(0, min(1, progressFraction))
        let playheadX = w * CGFloat(clampedProgress)

        // Played region translucent cyan wash (matches TrackOverviewBar)
        if playheadX > 0.5 {
            let playedRect = CGRect(x: 0, y: 0, width: playheadX, height: h)
            context.fill(
                Path(playedRect),
                with: .linearGradient(
                    Gradient(colors: [Color.cyan.opacity(0.22), Color.cyan.opacity(0.12)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: h)
                )
            )
        }

        // Hover ghost cursor hairline
        if let hover = hoverFraction, dragFraction == nil {
            let hx = max(1, min(w - 1, w * CGFloat(hover)))
            let ghostRect = CGRect(x: hx - 0.5, y: 0, width: 1, height: h)
            context.fill(Path(ghostRect), with: .color(.white.opacity(0.38)))
        }

        // White CUE marker (matches TrackOverviewBar's white CUE bar + top pointer)
        if let cue = cueFraction {
            let cx = max(1.5, min(w - 1.5, w * CGFloat(cue)))
            let cueBar = CGRect(x: cx - 1, y: 0, width: 2, height: h)
            context.fill(Path(cueBar), with: .color(.white.opacity(0.92)))

            var cueCap = Path()
            cueCap.move(to: CGPoint(x: cx - 3.5, y: 0))
            cueCap.addLine(to: CGPoint(x: cx + 3.5, y: 0))
            cueCap.addLine(to: CGPoint(x: cx, y: 4.5))
            cueCap.closeSubpath()
            context.fill(cueCap, with: .color(.orange))
        }

        // Sharp vertical red playhead needle with subtle red glow (matches VJDeck Deck playhead)
        let px = max(1.5, min(w - 1.5, playheadX))
        let glowRect = CGRect(x: px - 3, y: 0, width: 6, height: h)
        context.fill(Path(glowRect), with: .color(Color.red.opacity(0.22)))

        let needleRect = CGRect(x: px - 1.25, y: 0, width: 2.5, height: h)
        context.fill(Path(roundedRect: needleRect, cornerRadius: 0.75), with: .color(Color.red))
    }
}

// MARK: - Playback Rate & Momentary Hold Nudge Controls

private struct WebBrowserRateControl: View {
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
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(
                        highlight
                            ? accentColor.opacity(0.22)
                            : (isHovering && isEnabled ? Color.white.opacity(0.11) : Color.white.opacity(0.055))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(
                        highlight ? accentColor.opacity(0.75) : Color.white.opacity(0.08),
                        lineWidth: 1
                    )
            )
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

// MARK: - Mute & Volume Control

private struct WebBrowserVolumeControl: View {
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
