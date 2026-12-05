import SwiftUI

struct WebBrowserSeekBar: View {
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
                    previewBadge(fraction: preview, trackWidth: width)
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
                    .stroke(trackStrokeColor, lineWidth: 1)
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

    private var trackStrokeColor: Color {
        if dragFraction != nil { return Color.cyan.opacity(0.45) }
        return hoverFraction != nil && isSeekable ? Color.white.opacity(0.2) : Color.white.opacity(0.09)
    }

    /// The hover / scrub timestamp, kept inside the track and flipped left near its right edge.
    private func previewBadge(fraction: Double, trackWidth width: CGFloat) -> some View {
        let isDragging = dragFraction != nil
        let previewText = TimeFormatter.format(seconds: fraction * duration)
        let badgeWidth: CGFloat = max(40, CGFloat(previewText.count) * 6.2 + 10)
        let previewX = width * CGFloat(fraction)
        let placeOnLeft = previewX > width - badgeWidth - 10
        let rawOffset: CGFloat = placeOnLeft ? (previewX - badgeWidth - 6) : (previewX + 6)
        let clampedOffset: CGFloat = max(3, min(width - badgeWidth - 3, rawOffset))
        let textColor: Color = isDragging ? .white : .white.opacity(0.9)
        let strokeColor: Color = isDragging ? Color.red.opacity(0.65) : Color.white.opacity(0.22)

        return Text(previewText)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .lineLimit(1)
            .foregroundColor(textColor)
            .frame(width: badgeWidth, height: 15)
            .background(RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.84)))
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(strokeColor, lineWidth: 0.75))
            .offset(x: clampedOffset)
            .allowsHitTesting(false)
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
