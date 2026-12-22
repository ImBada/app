import AppKit
import CoreText

/// The time left to the next cues, and the bar that fills until then, drawn off the main thread
/// for when each frame reaches the screen.
@MainActor
final class CueCountdownView: TimedLayerView<CueCountdownDrawing> {
    init(clock: TimecodeClock) {
        super.init(drawing: CueCountdownDrawing(clock: clock), parts: .init())
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The text above and beside it takes the clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class CueCountdownDrawing: TimedLayerDrawing, @unchecked Sendable {
    static let barHeight: CGFloat = 3
    /// Room for "−00:00:00:00".
    static let textWidth: CGFloat = 116

    struct Layout: Equatable, Sendable {
        var width: CGFloat = 0
        var height: CGFloat = 0
        /// Where the list's day begins (`CueList.startOfDay`).
        var startOfDay: Double = 0
        /// Where in the day the next cues are; nil draws only the empty bar.
        var next: Double?
        /// Where the bar is empty.
        var barStart: Double = 0
        var isArmed = true
        var isPaused = false
    }

    let name = "Cue List"
    let queueLabel = "com.bada.VJDeck.cue-list-display-link"
    private let clock: TimecodeClock
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold) as CTFont

    init(clock: TimecodeClock) { self.clock = clock }

    func content(at target: CFTimeInterval, lead: Double) -> Timecode { clock.timecodeToDraw(at: target + lead) }

    func content(_ content: Timecode, looksLike drawn: Timecode) -> Bool { content == drawn }

    func draw(_ timecode: Timecode, layout: Layout, in context: CGContext) {
        let barY = layout.height - Self.barHeight
        func bar(_ width: CGFloat, _ color: NSColor) {
            guard width > 0 else { return }
            context.setFillColor(color.cgColor)
            context.addPath(CGPath(roundedRect: CGRect(x: 0, y: barY, width: width, height: Self.barHeight),
                                   cornerWidth: min(1.5, width / 2), cornerHeight: 1.5, transform: nil))
            context.fillPath()
        }
        bar(layout.width, .white.withAlphaComponent(0.09))
        guard let next = layout.next else { return }
        let left = max(0, next - CueList.offset(of: timecode.seconds, startOfDay: layout.startOfDay))
        let whole = next - layout.barStart
        bar(whole > 0 ? layout.width * min(max(1 - left / whole, 0), 1) : layout.width, BeatClockLook.cyan)

        let color: NSColor = layout.isPaused ? .white.withAlphaComponent(0.45)
            : layout.isArmed && left < 10 ? CueListLook.soon : .white.withAlphaComponent(0.88)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "−" + Timecode(seconds: left, rate: timecode.rate).text, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: color.cgColor,
        ]))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        context.drawFlipped(line, at: CGPoint(x: layout.width - width,
                                              y: ((barY - Self.barHeight) / 2 + CTFontGetCapHeight(font) / 2).rounded()))
    }
}

enum CueListLook {
    static let soon = NSColor(srgbRed: 1, green: 214 / 255, blue: 10 / 255, alpha: 1)
    static let position = NSColor(srgbRed: 1, green: 69 / 255, blue: 58 / 255, alpha: 1)
    static let problem = BeatClockLook.orange
}
