import AppKit

/// An effect's text, on one line. A click edits all of it, and each change goes out as it is
/// typed. Return, Tab or a click elsewhere in the window ends that, and Esc brings back the text
/// from before. Outside of editing it never holds the keyboard, which the mapped keys need.
@MainActor
final class FXTextField: NSView, NSTextFieldDelegate {
    let textField = NSTextField()
    private(set) var isEditing = false
    /// The effect's text, as last sent or shown.
    private(set) var text: String
    /// The text when editing began.
    private var initialText = ""
    /// Set for a text that has to be read, such as a time: how it is written out, or nil for one
    /// that is not valid. It then goes out only when the editing ends, and one that is not valid
    /// brings back the text from before.
    var accept: ((String) -> String?)?
    /// Set for a text that shows in a shorter form, which `accept` makes whole again.
    var display: ((String) -> String)? {
        didSet { textField.stringValue = shown(text) }
    }
    /// The fields that Tab and Shift-Tab go on to.
    weak var next: FXTextField?
    weak var previous: FXTextField?
    /// How much of a typed text counts.
    var maxLength = FXParameter.maxTextLength
    /// Option-Return starts a new line, which the field shows as a sign to stay on one line.
    private let takesLineBreaks: Bool
    static let lineBreak = "⏎"
    private let willEdit: () -> Void
    private let changed: (String) -> Void
    /// Sees clicks on the window's other controls, which leave the focus where it is.
    private var clicks: Any?
    /// Sees every change of the typed text, also letters an input method is still composing,
    /// which the text field does not report.
    private var edits: NSObjectProtocol?
    /// Sees another window being clicked, or this one closing.
    private var resigns: NSObjectProtocol?
    private var willSend = false

    /// `willEdit` runs before the field takes the keyboard.
    init(text: String, takesLineBreaks: Bool = false, willEdit: @escaping () -> Void = {}, changed: @escaping (String) -> Void) {
        self.text = text
        self.takesLineBreaks = takesLineBreaks
        self.willEdit = willEdit
        self.changed = changed
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.5).cgColor
        toolTip = "Click to type a text" + (takesLineBreaks ? ". Option-Return starts a new line." : "")
        textField.stringValue = shown(text)
        textField.font = .systemFont(ofSize: 11, weight: .medium)
        textField.textColor = .white.withAlphaComponent(0.88)
        textField.placeholderString = "No text"
        textField.isBezeled = false
        textField.isBordered = false
        textField.drawsBackground = false
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byTruncatingTail
        textField.cell?.isScrollable = true
        textField.focusRingType = .none
        // Or the window would select it on opening.
        textField.refusesFirstResponder = true
        textField.delegate = self
        addSubview(textField)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let height = ceil(textField.intrinsicContentSize.height)
        textField.frame = NSRect(x: 4, y: ((bounds.height - height) / 2).rounded(), width: bounds.width - 8, height: height)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .iBeam) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return isEditing ? hit : self
    }

    /// Shows a text set elsewhere, such as by a preset, without sending it back.
    func show(_ text: String) {
        guard text != self.text else { return }
        self.text = text
        initialText = text
        // Also what is being typed.
        textField.stringValue = shown(text)
    }

    private func shown(_ text: String) -> String {
        if let display { return display(text) }
        guard takesLineBreaks else { return text }
        return text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: Self.lineBreak)
    }

    // MARK: Editing

    override func mouseDown(with event: NSEvent) {
        if !isEditing { beginEditing() }
    }

    func beginEditing() {
        guard !isEditing, let window else { return }
        willEdit()
        isEditing = true
        initialText = text
        layer?.borderWidth = 1
        textField.refusesFirstResponder = false
        window.makeFirstResponder(textField)
        if let editor = textField.currentEditor() as? NSTextView {
            editor.selectAll(nil)
            // Words the system suggests would show on the output.
            editor.inlinePredictionType = .no
            edits = NotificationCenter.default.addObserver(
                forName: NSTextStorage.didProcessEditingNotification, object: editor.textStorage, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.sendAfterThisEvent() }
            }
        }
        if accept != nil {
            // What was typed counts, as it does after a click in this window.
            resigns = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.endEditing() }
            }
        }
        clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] event in
            if let self, event.window === self.window,
               !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) { self.endEditing() }
            return event
        }
    }

    func endEditing() {
        guard isEditing else { return }
        // First, as the text field ends its own editing when it loses focus.
        isEditing = false
        if let clicks { NSEvent.removeMonitor(clicks) }
        clicks = nil
        if let edits { NotificationCenter.default.removeObserver(edits) }
        edits = nil
        if let resigns { NotificationCenter.default.removeObserver(resigns) }
        resigns = nil
        layer?.borderWidth = 0
        if let editor = textField.currentEditor() {
            // Read first: losing focus empties the window's shared editor.
            send(editor.string)
            window?.makeFirstResponder(nil)
        }
        textField.refusesFirstResponder = true
        textField.stringValue = shown(text)
    }

    /// Not at once: composed letters are settled by deleting them and typing them again. Sending
    /// both would show no text in between, and undo a reset that ends the editing.
    private func sendAfterThisEvent() {
        guard !willSend else { return }
        willSend = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            willSend = false
            if accept == nil, isEditing, let editor = textField.currentEditor() { send(editor.string) }
        }
    }

    private func send(_ typed: String) {
        var text = String(typed.prefix(maxLength))
        if takesLineBreaks { text = text.replacingOccurrences(of: Self.lineBreak, with: "\n") }
        if let accept {
            guard let accepted = accept(text) else { return }
            text = accepted
        }
        guard text != self.text else { return }
        self.text = text
        changed(text)
    }

    /// A row can go while its text is edited, as when a mapped button loads a preset.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { loseFocus() }
    }

    /// Focus went elsewhere, also when the row goes: that comes before its window does.
    func controlTextDidEndEditing(_ obj: Notification) {
        loseFocus()
    }

    private func loseFocus() {
        guard isEditing else { return }
        // Not sent yet, it would undo the reset that took the row away.
        if accept != nil { textField.currentEditor()?.string = shown(text) }
        endEditing()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            endEditing()
            return true
        case #selector(NSResponder.insertTab(_:)):
            endEditing()
            next?.beginEditing()
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            endEditing()
            previous?.beginEditing()
            return true
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), #selector(NSResponder.insertLineBreak(_:)):
            guard takesLineBreaks else { return false }
            textView.insertText(Self.lineBreak, replacementRange: textView.selectedRange())
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            textView.string = shown(initialText)
            endEditing()
            return true
        default:
            return false
        }
    }
}
