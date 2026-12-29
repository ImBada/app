import AppKit

/// The field over the name of a clip or tab while that is changed, as in the Playlist: Return and a
/// click elsewhere keep what it says, Escape does not.
@MainActor
final class ClipNameField: NSView, NSTextFieldDelegate {
    let id: UUID
    let field: NSTextField
    /// What has the keyboard afterwards.
    private weak var next: NSView?
    /// Called once, with the new name unless there is none.
    private var onEnd: ((String?) -> Void)?

    init(id: UUID, name: String, font: NSFont, next: NSView?, onEnd: @escaping (String?) -> Void) {
        self.id = id
        self.next = next
        self.onEnd = onEnd
        field = NSTextField(string: name)
        super.init(frame: .zero)
        field.font = font
        field.textColor = .white
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.focusRingType = .none
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.delegate = self
        wantsLayer = true
        layer?.cornerRadius = 3
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.1).cgColor
        layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.4).cgColor
        layer?.borderWidth = 1
        addSubview(field)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func height(for font: NSFont) -> CGFloat { ceil(font.ascender - font.descender) + 5 }

    override func layout() {
        super.layout()
        // Not `insetBy`: a tile can be narrower than both margins.
        field.frame = NSRect(x: 4, y: 2, width: max(bounds.width - 8, 0), height: max(bounds.height - 4, 0))
    }

    func begin() {
        layoutSubtreeIfNeeded()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// Taking the field away ends its editing once more.
    func end(saving: Bool) {
        guard let onEnd else { return }
        self.onEnd = nil
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let (window, hadFocus) = (window, field.currentEditor() != nil)
        removeFromSuperview()
        if hadFocus { window?.makeFirstResponder(next) }
        onEnd(saving && !name.isEmpty ? name : nil)
    }

    func controlTextDidEndEditing(_ obj: Notification) { end(saving: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(insertNewline(_:)): end(saving: true)
        case #selector(cancelOperation(_:)): end(saving: false)
        default: return false
        }
        return true
    }
}
