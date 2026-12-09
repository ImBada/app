import AppKit

/// How a sidebar row shows a drag over it.
enum PlaylistSidebarDropHighlight: Equatable {
    case none
    /// A playlist or folder will go before this row.
    case insertLine
    /// A playlist will go into this folder.
    case folder
    /// Entries or files will be added to this playlist.
    case playlist
}

/// What a sidebar cell shows, compared to skip redraws that would change nothing.
struct PlaylistSidebarCellState: Equatable {
    let row: PlaylistSidebarRow
    let isEditing: Bool
    let dropHighlight: PlaylistSidebarDropHighlight
}

/// One sidebar row. Only the folder's add button and the rename field take the mouse;
/// clicks, double clicks, drags and right clicks elsewhere reach the table.
final class PlaylistSidebarCell: NSTableCellView, NSTextFieldDelegate {
    static let rowHeight: CGFloat = 24
    static let folderRowHeight: CGFloat = 28

    private(set) var state: PlaylistSidebarCellState?
    /// How many times the cell redrew its content; tests use it to check that unchanged rows are skipped.
    private(set) var displayUpdateCount = 0
    var displayedName: String { nameLabel.stringValue }
    var editedName: String { renameField.stringValue }
    var isShowingRenameField: Bool { !renameBox.isHidden }

    var onAddPlaylist: (UUID) -> Void = { _ in }
    var onCommitEdit: (String) -> Void = { _ in }
    var onCancelEdit: () -> Void = {}
    /// An accessibility press: the same as a click on the row.
    var onPress: (UUID) -> Void = { _ in }

    private let highlight = NSView()
    private let insertLine = NSView()
    private let chevron = NSImageView()
    private let icon = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let renameBox = NSView()
    private let renameField = NSTextField()
    private let countLabel = NSTextField(labelWithString: "")
    private let addButton = NSButton()
    private let lockIcon = NSImageView()
    /// Where the row's content starts: playlists inside a folder are indented.
    private var leadingInset: CGFloat = 10

    // Frames are set in `layout()`. Auto Layout made adding and removing the rows of
    // a folder toggle cost several times more.
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)

        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 4

        chevron.contentTintColor = .white.withAlphaComponent(0.3)

        nameLabel.font = .systemFont(ofSize: 11)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1

        configureRenameField()

        countLabel.font = .monospacedSystemFont(ofSize: 9, weight: .medium)
        countLabel.textColor = .white.withAlphaComponent(0.25)

        addButton.image = Self.symbol("plus", size: 10, weight: .medium)
        addButton.contentTintColor = .white.withAlphaComponent(0.4 * 0.6)
        addButton.isBordered = false
        addButton.imagePosition = .imageOnly
        addButton.target = self
        addButton.action = #selector(addPlaylist)
        lockIcon.image = Self.symbol("lock.fill", size: 8, weight: .regular)
        lockIcon.contentTintColor = .white.withAlphaComponent(0.2)

        insertLine.wantsLayer = true
        insertLine.layer?.backgroundColor = NSColor.systemCyan.withAlphaComponent(0.8).cgColor
        insertLine.isHidden = true

        for view in [highlight, chevron, icon, nameLabel, renameBox, countLabel, addButton, lockIcon, insertLine] {
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let midY = bounds.midY
        // Positions are alignment rects, as NSStackView used, so symbols and text line up the same.
        func place(_ view: NSView, x: CGFloat, width: CGFloat, height: CGFloat) {
            view.frame = view.frame(forAlignmentRect: NSRect(
                x: x, y: (midY - height / 2).rounded(), width: width, height: height
            ))
        }
        highlight.frame = bounds.insetBy(dx: 4, dy: 0)
        let lineInset: CGFloat = leadingInset > 10 ? leadingInset : 8
        insertLine.frame = NSRect(x: lineInset, y: 0, width: max(0, width - lineInset * 2), height: 2)

        var x = leadingInset
        if !chevron.isHidden {
            place(chevron, x: x, width: 14, height: 14)
            x += 14 + 4
        }
        // Intrinsic sizes are in alignment-rect space, like `place`.
        let iconSize = icon.intrinsicContentSize
        place(icon, x: x, width: iconSize.width, height: iconSize.height)
        x += iconSize.width + 4

        var trailing = width - 10
        if !countLabel.isHidden {
            let size = countLabel.intrinsicContentSize
            trailing -= size.width
            place(countLabel, x: trailing, width: size.width, height: size.height)
        } else if !addButton.isHidden {
            trailing -= 18
            place(addButton, x: trailing, width: 18, height: 18)
        } else if !lockIcon.isHidden {
            trailing -= 18
            place(lockIcon, x: trailing, width: 18, height: 18)
        }
        let nameWidth = max(0, trailing - 4 - x)
        place(nameLabel, x: x, width: nameWidth, height: nameLabel.intrinsicContentSize.height)
        let fieldHeight = renameField.intrinsicContentSize.height
        place(renameBox, x: x, width: nameWidth, height: fieldHeight + 4)
        renameField.frame = renameBox.bounds.insetBy(dx: 4, dy: 2)
    }

    private static var symbols: [String: NSImage] = [:]

    /// Symbol images are shared: building one per cell was a visible part of a folder toggle.
    private static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let key = "\(name)|\(size)|\(weight.rawValue)"
        if let image = symbols[key] { return image }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
        symbols[key] = image
        return image
    }

    private func configureRenameField() {
        renameField.font = .systemFont(ofSize: 11, weight: .medium)
        renameField.textColor = .white
        renameField.isBezeled = false
        renameField.isBordered = false
        renameField.drawsBackground = false
        renameField.usesSingleLineMode = true
        renameField.focusRingType = .none
        renameField.lineBreakMode = .byClipping
        renameField.cell?.isScrollable = true
        renameField.delegate = self
        renameBox.wantsLayer = true
        renameBox.layer?.cornerRadius = 3
        renameBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.1).cgColor
        renameBox.layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.4).cgColor
        renameBox.layer?.borderWidth = 1
        renameBox.addSubview(renameField)
        renameBox.isHidden = true
    }

    /// Redraws only when what the row shows changed. `editName` fills the rename field
    /// when editing starts.
    func apply(_ newState: PlaylistSidebarCellState, editName: String = "") {
        let old = state
        state = newState
        if old == newState { return }
        displayUpdateCount += 1
        let row = newState.row

        if old?.row != row || old?.dropHighlight != newState.dropHighlight {
            draw(row, dropHighlight: newState.dropHighlight)
        }
        let wasEditing = old?.isEditing == true && old?.row.id == row.id
        if newState.isEditing && !wasEditing {
            beginEditing(editName)
        } else if !newState.isEditing {
            endEditing()
        }
    }

    private func draw(_ row: PlaylistSidebarRow, dropHighlight: PlaylistSidebarDropHighlight) {
        let white = NSColor.white
        var isPlaylist = false
        var isFolder = false
        switch row.kind {
        case .playlist(let groupID):
            isPlaylist = true
            leadingInset = groupID == nil ? 10 : 28
            icon.image = Self.symbol("music.note.list", size: 10, weight: .regular)
            icon.contentTintColor = row.isSelected ? .systemRed : white.withAlphaComponent(0.4)
            nameLabel.font = .systemFont(ofSize: 11, weight: row.isSelected ? .semibold : .regular)
            nameLabel.textColor = row.isSelected ? .systemRed : white.withAlphaComponent(0.7)
            countLabel.stringValue = "\(row.itemCount)"
        case .group(let isExpanded):
            isFolder = true
            leadingInset = 10
            icon.image = Self.symbol(isExpanded ? "folder.fill" : "folder", size: 10, weight: .regular)
            icon.contentTintColor = .systemOrange.withAlphaComponent(0.7)
            nameLabel.font = .systemFont(ofSize: 11, weight: .medium)
            nameLabel.textColor = white.withAlphaComponent(0.7)
            chevron.image = Self.symbol(isExpanded ? "chevron.down" : "chevron.right", size: 8, weight: .bold)
        case .fastFind:
            leadingInset = 10
            icon.image = Self.symbol("magnifyingglass", size: 10, weight: .regular)
            icon.contentTintColor = row.isSelected ? .systemRed : white.withAlphaComponent(0.7)
            nameLabel.font = .systemFont(ofSize: 11, weight: row.isSelected ? .semibold : .regular)
            nameLabel.textColor = row.isSelected ? .systemRed : white.withAlphaComponent(0.7)
        }
        nameLabel.stringValue = row.name
        chevron.isHidden = !isFolder
        countLabel.isHidden = !isPlaylist
        addButton.isHidden = !(isFolder && row.canEdit)
        lockIcon.isHidden = !(isFolder && !row.canEdit)

        let layer = highlight.layer
        layer?.backgroundColor = row.isSelected ? NSColor.systemRed.withAlphaComponent(0.12).cgColor : nil
        switch dropHighlight {
        case .folder:
            layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.6).cgColor
            layer?.borderWidth = 1.5
        case .playlist:
            layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.8).cgColor
            layer?.borderWidth = 1.5
        case .none, .insertLine:
            layer?.borderWidth = 0
        }
        insertLine.isHidden = dropHighlight != .insertLine
        needsLayout = true
    }

    // MARK: Rename field

    private func beginEditing(_ name: String) {
        renameField.stringValue = name
        nameLabel.isHidden = true
        renameBox.isHidden = false
        // Focus once the row is on screen, like the SwiftUI field before it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state?.isEditing == true else { return }
            self.window?.makeFirstResponder(self.renameField)
        }
    }

    private func endEditing() {
        guard !renameBox.isHidden else { return }
        let wasEditing = renameField.currentEditor() != nil
        renameBox.isHidden = true
        nameLabel.isHidden = false
        if wasEditing { window?.makeFirstResponder(enclosingTable) }
    }

    private var enclosingTable: NSTableView? {
        var view = superview
        while let current = view {
            if let table = current as? NSTableView { return table }
            view = current.superview
        }
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit.isDescendant(of: renameBox) { return hit }
        guard NSApp.currentEvent?.opensContextMenu != true else { return nil }
        return hit.isDescendant(of: addButton) && !addButton.isHidden ? hit : nil
    }

    // MARK: Accessibility

    // Each row is a button for VoiceOver and other assistive apps, like the SwiftUI
    // FastFind button was; the table itself rejects selection.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { state?.row.name }

    override func accessibilityPerformPress() -> Bool {
        guard let id = state?.row.id else { return false }
        onPress(id)
        return true
    }

    @objc private func addPlaylist() {
        guard let id = state?.row.id else { return }
        onAddPlaylist(id)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard state?.isEditing == true else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onCommitEdit(renameField.stringValue)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onCancelEdit()
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // Clicking elsewhere commits, as the SwiftUI field did when it lost focus.
        guard state?.isEditing == true else { return }
        onCommitEdit(renameField.stringValue)
    }
}
