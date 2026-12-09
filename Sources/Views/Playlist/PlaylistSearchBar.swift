import AppKit

/// The playlist filter field in AppKit, laid out like the SwiftUI `PlaylistSearchField`
/// FastFind still uses: icon, text, clear button. Escape clears the text.
final class PlaylistSearchBar: NSView, NSTextFieldDelegate {
    static let height: CGFloat = 34

    /// Called with the text after each edit and after clearing.
    var onTextChange: (String) -> Void = { _ in }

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
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        clear()
        return true
    }
}
