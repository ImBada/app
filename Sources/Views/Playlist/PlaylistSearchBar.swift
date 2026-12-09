import AppKit

/// The search field for playlist filtering and FastFind: icon, text, clear button.
/// Escape clears the text. While disabled it shows a lock and dims its contents.
final class PlaylistSearchBar: NSView, NSTextFieldDelegate {
    static let height: CGFloat = 34

    /// Called with the text after each edit and after clearing.
    var onTextChange: (String) -> Void = { _ in }
    /// Called when Return is pressed in the field.
    var onSubmit: () -> Void = {}

    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            updateEnabledState()
        }
    }

    let field = NSTextField()
    private let box = NSView()
    private let icon = NSImageView()
    private let clearButton = NSButton()

    var text: String {
        get { field.stringValue }
        set {
            guard field.stringValue != newValue else { return }
            field.stringValue = newValue
            clearButton.isHidden = newValue.isEmpty
            needsLayout = true
        }
    }

    /// Sets the text, also while the field is being typed in, with the insertion point at the end.
    func replaceText(_ newValue: String) {
        guard field.stringValue != newValue else { return }
        text = newValue
        if let editor = field.currentEditor() {
            editor.string = newValue
            editor.selectedRange = NSRange(location: (newValue as NSString).length, length: 0)
        }
    }

    /// True while the field is being typed in.
    var isEditing: Bool { field.currentEditor() != nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        box.wantsLayer = true
        box.layer?.cornerRadius = 5
        box.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        addSubview(box)

        icon.image = SymbolImageCache.image("magnifyingglass", pointSize: 11)
        icon.contentTintColor = .white.withAlphaComponent(0.3)
        box.addSubview(icon)

        field.font = .systemFont(ofSize: 11)
        field.controlSize = .small
        field.textColor = .white.withAlphaComponent(0.8)
        field.placeholderString = "Search"
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.delegate = self
        box.addSubview(field)

        clearButton.image = SymbolImageCache.image("xmark.circle.fill", pointSize: 11)
        clearButton.contentTintColor = .white.withAlphaComponent(0.3)
        clearButton.isBordered = false
        clearButton.imagePosition = .imageOnly
        clearButton.refusesFirstResponder = true
        clearButton.target = self
        clearButton.action = #selector(clear)
        clearButton.isHidden = true
        box.addSubview(clearButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        box.frame = NSRect(x: 8, y: 5, width: max(0, bounds.width - 16), height: 24)
        let inner = box.bounds
        let midY = inner.height / 2
        let iconSize = icon.intrinsicContentSize
        place(icon, x: 8, midY: midY, size: iconSize)
        let clearSize = clearButton.intrinsicContentSize
        place(clearButton, x: inner.width - 8 - clearSize.width, midY: midY, size: clearSize)
        let fieldX = 8 + iconSize.width + 6
        let fieldTrailing = clearButton.isHidden ? inner.width - 8 : inner.width - 8 - clearSize.width - 6
        let fieldSize = NSSize(width: max(0, fieldTrailing - fieldX), height: field.intrinsicContentSize.height)
        place(field, x: fieldX, midY: midY, size: fieldSize)
    }

    /// Places a view by its alignment rectangle, which for a symbol is the glyph without its margins.
    private func place(_ view: NSView, x: CGFloat, midY: CGFloat, size: NSSize) {
        view.frame = view.frame(forAlignmentRect: NSRect(
            x: x, y: (midY - size.height / 2).rounded(), width: size.width, height: size.height
        ))
    }

    private func updateEnabledState() {
        if !isEnabled, isEditing { window?.makeFirstResponder(nil) }
        field.isEnabled = isEnabled
        clearButton.isEnabled = isEnabled
        field.placeholderString = isEnabled ? "Search" : "Search unavailable"
        icon.image = SymbolImageCache.image(isEnabled ? "magnifyingglass" : "lock.fill", pointSize: 11)
        let alpha: CGFloat = isEnabled ? 1 : 0.4
        [icon, field, clearButton].forEach { $0.alphaValue = alpha }
        box.layer?.backgroundColor = NSColor.white.withAlphaComponent(isEnabled ? 0.06 : 0.025).cgColor
        box.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        box.layer?.borderWidth = isEnabled ? 0 : 1
        needsLayout = true
    }

    @objc private func clear() {
        text = ""
        needsLayout = true
        onTextChange("")
    }

    func controlTextDidChange(_ obj: Notification) {
        let wasHidden = clearButton.isHidden
        clearButton.isHidden = field.stringValue.isEmpty
        if wasHidden != clearButton.isHidden { needsLayout = true }
        onTextChange(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            clear()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            onSubmit()
            return false
        default:
            return false
        }
    }
}
