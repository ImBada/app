import AppKit
import CoreText

/// Where the beat is, for one frame: bar : beat : 16th, the lit cell of four bars, and how far
/// through the beat.
struct BeatClockBeatState: Equatable {
    let position: String
    /// 0..<16: the beat within four bars.
    let cell: Int
    /// 0..<1.
    let fraction: Double

    init(beats: Double) {
        // Far past any track or session, still a whole number of beats an Int holds.
        let beats = beats.isFinite ? min(max(beats, -1e12), 1e12) : 0
        let whole = beats.rounded(.down)
        let beat = Int(whole)
        fraction = beats - whole
        let bar = Int((whole / 4).rounded(.down)) + 1
        let beatInBar = ((beat % 4) + 4) % 4 + 1
        let sixteenth = min(4, Int(fraction * 4) + 1)
        position = "\(bar) : \(beatInBar) : \(sixteenth)"
        cell = ((beat % 16) + 16) % 16
    }

    /// Whether a frame showing `drawn` already shows this: the pie moves in steps of about two
    /// degrees, as finer ones would redraw it on every frame for nothing.
    func looksLike(_ drawn: BeatClockBeatState) -> Bool {
        position == drawn.position && cell == drawn.cell
            && fraction >= drawn.fraction && fraction - drawn.fraction <= 0.005
    }
}

/// The BPM Clock's beat: the position over four bars of cells, and the beat's phase beside them,
/// drawn for when each frame reaches the screen, so a beat lights when it is heard
/// (`TimedLayerView`).
@MainActor
final class BeatClockBeatView: TimedLayerView<BeatClockBeatDrawing>, NSViewToolTipOwner {
    typealias Layout = BeatClockBeatDrawing.Layout

    static let positionFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    override var parts: Layout {
        didSet {
            guard parts != oldValue else { return }
            removeAllToolTips()
            for rect in [parts.position, parts.cells, parts.pie] { addToolTip(rect, owner: self, userData: nil) }
        }
    }

    init(clock: BeatClock) {
        super.init(drawing: BeatClockBeatDrawing(clock: clock, font: Self.positionFont), parts: Layout())
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    nonisolated func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                          userData data: UnsafeMutableRawPointer?) -> String {
        MainActor.assumeIsolated {
            if parts.pie.contains(point) { return "Beat phase" }
            if parts.cells.contains(point) { return "Four bars: the current beat" }
            return "Bar : Beat : 16th"
        }
    }
}

final class BeatClockBeatDrawing: TimedLayerDrawing, @unchecked Sendable {
    /// Where the parts go, in the view's flipped points.
    struct Layout: Equatable, Sendable {
        /// The position's text: right-aligned in it, on `positionBaseline`.
        var position: CGRect = .zero
        var positionBaseline: CGFloat = 0
        var cells: CGRect = .zero
        var pie: CGRect = .zero
    }

    let name = "BPM Clock"
    let queueLabel = "com.bada.VJDeck.beat-clock-display-link"
    private let clock: BeatClock
    private let font: CTFont
    private let colors: Colors

    private struct Colors {
        let position: CGColor
        let current: CGColor
        let currentDownbeat: CGColor
        let passed: CGColor
        let coming: CGColor
        let comingDownbeat: CGColor
        let pieFill: CGColor
        let pieEdge: CGColor
        let wedge: CGColor
    }

    @MainActor
    init(clock: BeatClock, font: NSFont) {
        self.clock = clock
        self.font = font as CTFont
        let white = { (alpha: CGFloat) in NSColor.white.withAlphaComponent(alpha).cgColor }
        colors = Colors(
            position: white(0.85),
            current: BeatClockLook.cyan.cgColor,
            currentDownbeat: BeatClockLook.paleCyan.cgColor,
            passed: BeatClockLook.cyan.withAlphaComponent(0.22).cgColor,
            coming: white(0.07),
            comingDownbeat: white(0.15),
            pieFill: white(0.07),
            pieEdge: white(0.14),
            wedge: BeatClockLook.cyan.withAlphaComponent(0.9).cgColor)
    }

    /// The beat heard when the frame shows.
    func content(at target: CFTimeInterval, lead: Double) -> BeatClockBeatState {
        BeatClockBeatState(beats: clock.reading(at: target, ahead: lead).beats)
    }

    func content(_ content: BeatClockBeatState, looksLike drawn: BeatClockBeatState) -> Bool {
        content.looksLike(drawn)
    }

    func draw(_ state: BeatClockBeatState, layout: Layout, in context: CGContext) {
        // The position, right-aligned on its baseline.
        let text = NSAttributedString(string: state.position, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: colors.position,
        ])
        let line = CTLineCreateWithAttributedString(text)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        context.drawFlipped(line, at: CGPoint(x: layout.position.maxX - width, y: layout.positionBaseline))

        // Four bars of four beats: the current one lit, the ones before it in its four bars dimmer.
        let cells = layout.cells
        let barGap: CGFloat = 4, cellGap: CGFloat = 1.5
        let barWidth = (cells.width - barGap * 3) / 4
        let cellWidth = (barWidth - cellGap * 3) / 4
        if cellWidth > 0, cells.height > 0 {
            let radius = min(1.5, cellWidth / 2, cells.height / 2)
            for index in 0..<16 {
                let bar = CGFloat(index / 4), cell = CGFloat(index % 4)
                let rect = CGRect(x: cells.minX + bar * (barWidth + barGap) + cell * (cellWidth + cellGap),
                                  y: cells.minY, width: cellWidth, height: cells.height)
                let isDownbeat = index % 4 == 0
                let color: CGColor
                if index == state.cell {
                    color = isDownbeat ? colors.currentDownbeat : colors.current
                } else if index < state.cell {
                    color = colors.passed
                } else {
                    color = isDownbeat ? colors.comingDownbeat : colors.coming
                }
                context.setFillColor(color)
                context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.fillPath()
            }
        }

        // The beat's phase as a filling circle, from the top, clockwise.
        let pie = layout.pie
        let radius = min(pie.width, pie.height) / 2 - 1
        guard radius > 0 else { return }
        let center = CGPoint(x: pie.midX, y: pie.midY)
        let circle = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.setFillColor(colors.pieFill)
        context.fillEllipse(in: circle)
        context.setStrokeColor(colors.pieEdge)
        context.setLineWidth(0.9)
        context.strokeEllipse(in: circle)
        let fraction = min(max(state.fraction, 0), 1)
        guard fraction > 0.001 else { return }
        // Flipped: -90° is the top, and angles grow clockwise.
        context.move(to: center)
        context.addArc(center: center, radius: radius, startAngle: -.pi / 2,
                       endAngle: -.pi / 2 + 2 * .pi * CGFloat(fraction), clockwise: false)
        context.closePath()
        context.setFillColor(colors.wedge)
        context.fillPath()
    }
}
