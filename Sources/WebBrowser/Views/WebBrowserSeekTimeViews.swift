import AppKit
import Combine
import SwiftUI

// The parts of the seek bar that follow playback. They observe `WebBrowserMediaTime` themselves,
// so a time report redraws only them: SwiftUI does not update and lay out the browser window.

/// The seek bar's track: the timeline, the played region, the hover line, the cue and the playhead.
final class WebBrowserSeekTrackView: NSView {
    /// What the track shows apart from playback time.
    struct Content: Equatable {
        var isSeekable = false
        var duration: Double = 0
        var dragFraction: Double?
        var hoverFraction: Double?
        var cueFraction: Double?
    }

    var content = Content() {
        didSet { if content != oldValue { needsDisplay = true } }
    }

    private weak var time: WebBrowserMediaTime?
    private var timeSubscription: AnyCancellable?
    private var seconds: Double = 0
    /// The playhead's device pixel when last drawn; time that does not move it draws nothing.
    private(set) var drawnPlayheadPixel: Int?
    /// Redraws asked for by playback time.
    private(set) var timeRedraws = 0

    override var isFlipped: Bool { true }
    /// SwiftUI's gestures over the track take the mouse.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func observe(_ time: WebBrowserMediaTime) {
        guard time !== self.time else { return }
        self.time = time
        seconds = time.seconds
        needsDisplay = true
        // `@Published` sends the new value before storing it.
        timeSubscription = time.$seconds.dropFirst().sink { [weak self] in self?.timeChanged($0) }
    }

    private func timeChanged(_ seconds: Double) {
        self.seconds = seconds
        guard content.dragFraction == nil, content.isSeekable else { return }
        guard playheadPixel != drawnPlayheadPixel else { return }
        timeRedraws += 1
        needsDisplay = true
    }

    var progressFraction: Double {
        guard content.isSeekable, content.duration > 0 else { return 0 }
        if let drag = content.dragFraction { return max(0, min(1, drag)) }
        return max(0, min(1, seconds / content.duration))
    }

    private var playheadPixel: Int {
        let scale = window?.backingScaleFactor ?? 2
        return Int((bounds.width * progressFraction * scale).rounded())
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawnPlayheadPixel = playheadPixel
        let w = bounds.width
        let h = bounds.height
        context.addPath(CGPath(roundedRect: bounds, cornerWidth: 4, cornerHeight: 4, transform: nil))
        context.clip()

        // Recessed hardware well background (matches the deck waveform strip and overview bar)
        fill(bounds, NSColor(srgbRed: 0.042, green: 0.044, blue: 0.062, alpha: 1))

        // Subtle center groove hairline
        fill(NSRect(x: 0, y: floor(h * 0.5), width: w, height: 1), .white.withAlphaComponent(0.045))

        // Subtle time-ruler ticks along the bottom edge (20 intervals: major at 25/50/75%)
        let tickCount = 20
        for idx in 1..<tickCount {
            let x = floor(w * CGFloat(idx) / CGFloat(tickCount)) + 0.5
            let isMajor = idx % 5 == 0
            let isMedium = idx % 2 == 0
            let tickHeight: CGFloat = isMajor ? 7 : (isMedium ? 4.5 : 2.5)
            let tickOpacity: CGFloat = isMajor ? 0.22 : (isMedium ? 0.12 : 0.07)
            fill(NSRect(x: x - 0.5, y: h - tickHeight, width: 1, height: tickHeight), .white.withAlphaComponent(tickOpacity))
        }

        guard content.isSeekable else { return }
        let playheadX = w * CGFloat(progressFraction)

        // Played region translucent cyan wash (matches TrackOverviewBar)
        if playheadX > 0.5, let gradient = NSGradient(
            starting: .systemCyan.withAlphaComponent(0.22), ending: .systemCyan.withAlphaComponent(0.12)
        ) {
            // Flipped: 90° runs from the top edge down.
            gradient.draw(in: NSRect(x: 0, y: 0, width: playheadX, height: h), angle: 90)
        }

        // Hover ghost cursor hairline
        if let hover = content.hoverFraction, content.dragFraction == nil {
            let hx = max(1, min(w - 1, w * CGFloat(hover)))
            fill(NSRect(x: hx - 0.5, y: 0, width: 1, height: h), .white.withAlphaComponent(0.38))
        }

        // White CUE marker (matches TrackOverviewBar's white CUE bar + top pointer)
        if let cue = content.cueFraction {
            let cx = max(1.5, min(w - 1.5, w * CGFloat(cue)))
            fill(NSRect(x: cx - 1, y: 0, width: 2, height: h), .white.withAlphaComponent(0.92))
            let cap = NSBezierPath()
            cap.move(to: NSPoint(x: cx - 3.5, y: 0))
            cap.line(to: NSPoint(x: cx + 3.5, y: 0))
            cap.line(to: NSPoint(x: cx, y: 4.5))
            cap.close()
            NSColor.systemOrange.setFill()
            cap.fill()
        }

        // Sharp vertical red playhead needle with subtle red glow (matches VJDeck Deck playhead)
        let px = max(1.5, min(w - 1.5, playheadX))
        fill(NSRect(x: px - 3, y: 0, width: 6, height: h), .systemRed.withAlphaComponent(0.22))
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: NSRect(x: px - 1.25, y: 0, width: 2.5, height: h), xRadius: 0.75, yRadius: 0.75).fill()
    }

    private func fill(_ rect: NSRect, _ color: NSColor) {
        color.setFill()
        NSBezierPath(rect: rect).fill()
    }
}

/// A seek bar time label. Following playback, its text changes at most once a second.
final class WebBrowserTimeTextView: NSView {
    enum Text: Equatable {
        case fixed(String)
        case elapsed
        case remaining(duration: Double)
    }

    let label = NSTextField(labelWithString: "")
    var text: Text = .fixed("") {
        didSet { if text != oldValue { updateText() } }
    }
    var alignsTrailing = false {
        didSet { if alignsTrailing != oldValue { needsLayout = true } }
    }

    private weak var time: WebBrowserMediaTime?
    private var timeSubscription: AnyCancellable?
    private var seconds: Double = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.maximumNumberOfLines = 1
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    /// Clicks reach the SwiftUI button around the label.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setStyle(weight: NSFont.Weight, color: NSColor) {
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: weight)
        if label.font != font {
            label.font = font
            needsLayout = true
        }
        if label.textColor != color { label.textColor = color }
    }

    func observe(_ time: WebBrowserMediaTime) {
        guard time !== self.time else { return }
        self.time = time
        seconds = time.seconds
        updateText()
        // `@Published` sends the new value before storing it.
        timeSubscription = time.$seconds.dropFirst().sink { [weak self] seconds in
            self?.seconds = seconds
            self?.updateText()
        }
    }

    private func updateText() {
        let string = switch text {
        case .fixed(let string): string
        case .elapsed: TimeFormatter.format(seconds: seconds)
        case .remaining(let duration): "-" + TimeFormatter.format(seconds: max(0, duration - seconds))
        }
        guard label.stringValue != string else { return }
        label.stringValue = string
        needsLayout = true
    }

    /// The label sits on pixels, which a display of another scale moves.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // The text, not the label's frame, sits at the edge, on pixels like SwiftUI text.
        let textWidth = label.alignmentRect(forFrame: NSRect(origin: .zero, size: label.fittingSize)).width
        let x = alignsTrailing ? bounds.width - textWidth : 0
        let frame = label.frame(forAlignmentRect: NSRect(x: x, y: 0, width: textWidth, height: bounds.height))
        let scale = window?.backingScaleFactor ?? 2
        label.frame = NSRect(x: (frame.minX * scale).rounded() / scale, y: (frame.minY * scale).rounded() / scale,
                             width: (frame.width * scale).rounded(.up) / scale,
                             height: (frame.height * scale).rounded(.up) / scale)
    }
}

// MARK: - SwiftUI

struct WebBrowserSeekTrack: NSViewRepresentable {
    let time: WebBrowserMediaTime
    let content: WebBrowserSeekTrackView.Content

    func makeNSView(context: Context) -> WebBrowserSeekTrackView {
        let view = WebBrowserSeekTrackView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: WebBrowserSeekTrackView, context: Context) {
        view.observe(time)
        view.content = content
    }
}

struct WebBrowserTimeText: NSViewRepresentable {
    let time: WebBrowserMediaTime
    let text: WebBrowserTimeTextView.Text
    let weight: NSFont.Weight
    let color: NSColor
    let alignsTrailing: Bool

    func makeNSView(context: Context) -> WebBrowserTimeTextView {
        let view = WebBrowserTimeTextView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: WebBrowserTimeTextView, context: Context) {
        view.setStyle(weight: weight, color: color)
        view.alignsTrailing = alignsTrailing
        view.observe(time)
        view.text = text
    }
}
