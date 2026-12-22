import AppKit
import CoreText

/// The timecode on a dark ground. While it can be edited, a click turns it into a text field with
/// the time clicked on: Return or a click elsewhere goes to the typed time, Esc doesn't.
@MainActor
final class TimecodeField: NSView, NSTextFieldDelegate {
    var rate = TimecodeRate.standard
    var isEditable = true {
        didSet {
            guard isEditable != oldValue else { return }
            if !isEditable { cancelEditing() }
            toolTip = isEditable ? Self.editHelp : nil
            window?.invalidateCursorRects(for: self)
        }
    }
    var onCommit: (Timecode) -> Void = { _ in }

    let display: TimecodeDisplayView
    let textField = NSTextField()
    private(set) var isEditing = false
    /// The text field on the same ground, over the timecode. That goes on drawing underneath: a
    /// hidden view's display link stops, and would show its old last frame when it came back.
    let editor = NSView()
    /// Takes the editor off once the timecode under it shows the typed time.
    private var uncovering: DispatchWorkItem?
    /// The time shown when editing began.
    private var initialText = ""
    private let clock: TimecodeClock

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 21, weight: .medium)
    /// The window's ground, 35% darker. Opaque, so the editor hides the timecode under it.
    private static let ground: NSColor = {
        let ground = FXLook.background
        return NSColor(srgbRed: ground.redComponent * 0.65, green: ground.greenComponent * 0.65,
                       blue: ground.blueComponent * 0.65, alpha: 1)
    }()
    /// Longer than a frame drawn now takes to reach the screen.
    static let uncoverDelay: TimeInterval = 0.1
    private static let editHelp = "Hours : Minutes : Seconds : Frames. Click to type a time"

    init(clock: TimecodeClock) {
        self.clock = clock
        display = TimecodeDisplayView(clock: clock, font: Self.font)
        super.init(frame: .zero)
        toolTip = Self.editHelp
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.backgroundColor = Self.ground.cgColor
        layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.5).cgColor

        textField.font = Self.font
        textField.textColor = .white.withAlphaComponent(0.92)
        textField.alignment = .center
        textField.isBezeled = false
        textField.isBordered = false
        textField.drawsBackground = false
        textField.usesSingleLineMode = true
        textField.focusRingType = .none
        textField.cell?.isScrollable = true
        textField.delegate = self
        editor.wantsLayer = true
        editor.layer?.cornerRadius = 5
        editor.layer?.backgroundColor = Self.ground.cgColor
        editor.isHidden = true
        editor.addSubview(textField)
        addSubview(display)
        addSubview(editor)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        display.frame = bounds
        editor.frame = bounds
        let height = ceil(textField.intrinsicContentSize.height)
        // Up a point (`editor` isn't flipped): a text field sets its digits lower than they are drawn.
        textField.frame = NSRect(x: 4, y: ((bounds.height - height) / 2).rounded() + 1,
                                 width: bounds.width - 8, height: height)
        display.parts = TimecodeDrawing.Layout(width: bounds.width, midY: bounds.height / 2)
    }

    override func resetCursorRects() {
        if isEditable { addCursorRect(bounds, cursor: .iBeam) }
    }

    /// Clicks on the timecode are the field's; while it is edited they are the text field's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return isEditing ? hit : self
    }

    // MARK: Editing

    override func mouseDown(with event: NSEvent) {
        guard isEditable, !isEditing else { return super.mouseDown(with: event) }
        beginEditing(at: event.timestamp)
    }

    func beginEditing(at time: CFTimeInterval) {
        isEditing = true
        initialText = clock.timecode(at: time).text
        textField.stringValue = initialText
        cover()
        window?.makeFirstResponder(textField)
        textField.currentEditor()?.selectAll(nil)
    }

    /// Goes to the typed time. One left as it was, or that is no time, changes nothing: a running
    /// timecode has moved on since the click.
    func commitEditing() {
        guard isEditing else { return }
        let text = textField.currentEditor()?.string ?? textField.stringValue
        endEditing()
        guard text != initialText, let timecode = Timecode(text: text, rate: rate) else { return uncover() }
        onCommit(timecode)
        // Frames from before are still on their way to the screen.
        textField.stringValue = timecode.text
        let uncovering = DispatchWorkItem { [weak self] in self?.uncover() }
        self.uncovering = uncovering
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.uncoverDelay, execute: uncovering)
    }

    func cancelEditing() {
        guard isEditing else { return }
        endEditing()
        uncover()
    }

    private func endEditing() {
        // First, as the text field ends its own editing when it loses focus.
        isEditing = false
        if textField.currentEditor() != nil { window?.makeFirstResponder(nil) }
        layer?.borderWidth = 0
    }

    private func cover() {
        uncovering?.cancel()
        uncovering = nil
        editor.isHidden = false
        layer?.borderWidth = 1
    }

    private func uncover() {
        uncovering?.cancel()
        uncovering = nil
        editor.isHidden = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            guard Timecode(text: textView.string, rate: rate) != nil else {
                NSSound.beep()
                textView.selectAll(nil)
                return true
            }
            commitEditing()
            return true
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            // With nowhere else to go, AppKit's Tab would select this field again, hidden by then.
            commitEditing()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancelEditing()
            return true
        default:
            return false
        }
    }

    /// Focus went elsewhere.
    func controlTextDidEndEditing(_ obj: Notification) {
        commitEditing()
    }
}

/// The timecode, drawn off the main thread for when each frame reaches the screen.
@MainActor
final class TimecodeDisplayView: TimedLayerView<TimecodeDrawing> {
    init(clock: TimecodeClock, font: NSFont) {
        super.init(drawing: TimecodeDrawing(clock: clock, font: font), parts: .init())
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class TimecodeDrawing: TimedLayerDrawing, @unchecked Sendable {
    /// The view's width and middle, which the text is centered on.
    struct Layout: Equatable, Sendable {
        var width: CGFloat = 0
        var midY: CGFloat = 0
    }

    let name = "Timecode"
    let queueLabel = "com.bada.VJDeck.timecode-display-link"
    private let clock: TimecodeClock
    private let font: CTFont
    private let color = NSColor.white.withAlphaComponent(0.92).cgColor
    /// The frames go by too fast to read: dimmer, so the seconds stand out.
    private let framesColor = NSColor.white.withAlphaComponent(0.5).cgColor

    init(clock: TimecodeClock, font: NSFont) {
        self.clock = clock
        self.font = font as CTFont
    }

    func content(at target: CFTimeInterval, lead: Double) -> Timecode {
        clock.timecodeToDraw(at: target + lead)
    }

    func content(_ content: Timecode, looksLike drawn: Timecode) -> Bool { content == drawn }

    func draw(_ timecode: Timecode, layout: Layout, in context: CGContext) {
        let string = timecode.text
        let text = NSMutableAttributedString(string: string, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: color,
        ])
        // ":FF"
        text.addAttribute(kCTForegroundColorAttributeName as NSAttributedString.Key, value: framesColor,
                          range: NSRange(location: string.count - 3, length: 3))
        let line = CTLineCreateWithAttributedString(text)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        // The digits stand in the middle: they have no descenders.
        context.drawFlipped(line, at: CGPoint(x: (layout.width - width) / 2,
                                              y: (layout.midY + CTFontGetCapHeight(font) / 2).rounded()))
    }
}
