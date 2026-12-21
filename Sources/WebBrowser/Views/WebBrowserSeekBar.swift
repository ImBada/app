import SwiftUI

struct WebBrowserSeekBar: View {
    @ObservedObject var tab: WebBrowserTab
    let video: WebBrowserDetectedMedia?
    /// `video.currentTime` lags here: the tab does not redraw for time alone. Only the AppKit
    /// track and time labels observe it, so playback does not update this view.
    let time: WebBrowserMediaTime

    @State private var dragFraction: Double?
    @State private var hoverFraction: Double?
    @State private var showRemainingTime = false

    /// Room for both time labels and a usable timeline.
    static let minimumWidth: CGFloat = 200

    private var isSeekable: Bool { video?.isSeekable == true }
    private var duration: Double { video?.duration ?? 0 }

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

    private var elapsedText: WebBrowserTimeTextView.Text {
        guard isSeekable else { return .fixed(TimeFormatter.format(seconds: 0)) }
        if let dragFraction { return .fixed(TimeFormatter.format(seconds: dragFraction * duration)) }
        return .elapsed
    }

    private var trailingText: WebBrowserTimeTextView.Text {
        guard isSeekable else { return .fixed("00:00") }
        guard showRemainingTime else { return .fixed(TimeFormatter.format(seconds: duration)) }
        if let dragFraction {
            return .fixed("-" + TimeFormatter.format(seconds: max(0, duration - dragFraction * duration)))
        }
        return .remaining(duration: duration)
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
                    time: time,
                    text: elapsedText,
                    template: timeTemplate,
                    alignsTrailing: true,
                    weight: .semibold,
                    color: dragFraction != nil ? .systemCyan : .white.withAlphaComponent(0.85)
                )

                timelineTrack

                Button {
                    showRemainingTime.toggle()
                } label: {
                    TimeLabel(
                        time: time,
                        text: trailingText,
                        template: showRemainingTime ? "-" + timeTemplate : timeTemplate,
                        alignsTrailing: false,
                        weight: .medium,
                        color: .white.withAlphaComponent(0.5)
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
                WebBrowserSeekTrack(time: time, content: .init(
                    isSeekable: isSeekable,
                    duration: duration,
                    dragFraction: dragFraction,
                    hoverFraction: hoverFraction,
                    cueFraction: cueFraction
                ))
                .allowsHitTesting(false)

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
}

/// A monospaced time as wide as `template`, which reserves the label's width.
private struct TimeLabel: View {
    let time: WebBrowserMediaTime
    let text: WebBrowserTimeTextView.Text
    let template: String
    let alignsTrailing: Bool
    let weight: NSFont.Weight
    let color: NSColor

    var body: some View {
        Text(template)
            .font(.system(size: 10, weight: weight == .semibold ? .semibold : .medium, design: .monospaced))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .hidden()
            .overlay {
                WebBrowserTimeText(time: time, text: text, weight: weight, color: color, alignsTrailing: alignsTrailing)
                    .allowsHitTesting(false)
            }
            // The text is an AppKit view SwiftUI does not hit-test, so the label of the duration
            // button needs a shape to take clicks.
            .contentShape(Rectangle())
    }
}
