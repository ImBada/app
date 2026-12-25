import AppKit
import SwiftUI

// MARK: - Row Model

/// What one playlist row shows, plus the actions it offers.
/// Actions are left out of `hasSameDisplay`: they act on the same item and playlist.
struct PlaylistItemRow {
    let item: PlaylistItem
    let index: Int
    /// Its file was not there at the last look, or never was (`item.isMissing`).
    let isMissing: Bool
    let deckNumbers: [Int]
    let loadedDeckNumbers: Set<Int>
    let canRemove: Bool
    let canRename: Bool
    let isRenaming: Bool
    let renameText: Binding<String>
    let onLoadToDeck: (Int) -> Void
    let onRemove: () -> Void
    let onBeginRename: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void

    func hasSameDisplay(as other: PlaylistItemRow) -> Bool {
        item.hasSameDisplay(as: other.item) && item.fileExtension == other.item.fileExtension
            && index == other.index && isMissing == other.isMissing && deckNumbers == other.deckNumbers
            && loadedDeckNumbers == other.loadedDeckNumbers && isRenaming == other.isRenaming
    }

    /// The row's context menu: load to a deck, Show in Finder, Rename, Remove.
    func contextMenuItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let isLocalFile = !item.isMissing && item.webSourceURL == nil
        if !item.isMissing && !deckNumbers.isEmpty {
            for number in deckNumbers {
                items.append(PlaylistMenuItem("Load to Deck \(number)") { onLoadToDeck(number) })
            }
            if isLocalFile || canRename || canRemove { items.append(.separator()) }
        }
        if isLocalFile {
            let item = self.item
            items.append(PlaylistMenuItem("Show in Finder") {
                if let url = item.resolveURL() {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            })
            if canRename || canRemove { items.append(.separator()) }
        }
        if canRename {
            let rename = PlaylistMenuItem("Rename", action: onBeginRename)
            rename.isEnabled = !isRenaming
            items.append(rename)
        }
        if canRemove {
            items.append(PlaylistMenuItem("Remove from Playlist", action: onRemove))
        }
        return items
    }
}

extension NSEvent {
    /// A right click, or a Control-click, which macOS treats as one.
    var opensContextMenu: Bool {
        switch type {
        case .rightMouseDown, .rightMouseUp: return true
        case .leftMouseDown, .leftMouseUp: return modifierFlags.contains(.control)
        default: return false
        }
    }
}

/// A menu item that runs a closure.
final class PlaylistMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func run() { handler() }
}

// MARK: - Cell

/// One playlist row drawn with AppKit views. Only the deck buttons and the rename
/// field take the mouse; everything else reaches NSTableView, which owns selection,
/// the context menu and the native drag.
final class PlaylistItemCell: NSTableCellView, NSTextFieldDelegate {
    private(set) var row: PlaylistItemRow?
    private static let middleTruncation: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        return style
    }()
    /// How many times the cell redrew its content; tests use it to check that unchanged rows are skipped.
    private(set) var displayUpdateCount = 0
    var displayedTitle: String { titleLabel.stringValue }
    var displayedBadge: String { badge.text }
    var showsMissing: Bool { !missingLabel.isHidden }
    var showsDeckButtons: Bool { !deckButtons.isHidden }

    private let stack = NSStackView()
    private let indexLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let renameBox = NSView()
    private let renameField = NSTextField()
    private let badge = PlaylistBadgeView()
    private let missingLabel = NSTextField(labelWithString: "Missing")
    private let deckButtons = PlaylistDeckButtonsView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)

        indexLabel.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        indexLabel.textColor = .white.withAlphaComponent(0.3)
        indexLabel.alignment = .center
        indexLabel.widthAnchor.constraint(equalToConstant: 20).isActive = true

        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)

        configureRenameField()

        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)

        missingLabel.font = .systemFont(ofSize: 9, weight: .medium)
        missingLabel.textColor = .systemRed.withAlphaComponent(0.5)
        missingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        deckButtons.onLoadToDeck = { [weak self] number in self?.row?.onLoadToDeck(number) }
        deckButtons.setContentHuggingPriority(.required, for: .horizontal)
        deckButtons.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        // The rename box (hugging 1) takes the free width before the spacer does.
        spacer.setContentHuggingPriority(.init(2), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        for view in [indexLabel, titleLabel, renameBox, badge, spacer, missingLabel, deckButtons] {
            stack.addArrangedSubview(view)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configureRenameField() {
        renameField.font = .systemFont(ofSize: 12, weight: .medium)
        renameField.textColor = .white
        renameField.isBezeled = false
        renameField.isBordered = false
        renameField.drawsBackground = false
        renameField.usesSingleLineMode = true
        renameField.focusRingType = .none
        renameField.lineBreakMode = .byClipping
        renameField.cell?.isScrollable = true
        renameField.delegate = self
        renameField.translatesAutoresizingMaskIntoConstraints = false

        renameBox.wantsLayer = true
        renameBox.layer?.cornerRadius = 3
        renameBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.1).cgColor
        renameBox.layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.4).cgColor
        renameBox.layer?.borderWidth = 1
        renameBox.addSubview(renameField)
        renameBox.setContentHuggingPriority(.init(1), for: .horizontal)
        renameBox.isHidden = true
        NSLayoutConstraint.activate([
            renameField.leadingAnchor.constraint(equalTo: renameBox.leadingAnchor, constant: 4),
            renameField.trailingAnchor.constraint(equalTo: renameBox.trailingAnchor, constant: -4),
            renameField.topAnchor.constraint(equalTo: renameBox.topAnchor, constant: 2),
            renameField.bottomAnchor.constraint(equalTo: renameBox.bottomAnchor, constant: -2)
        ])
    }

    /// Stores the row for its actions, and redraws only when what it shows changed.
    func apply(_ newRow: PlaylistItemRow) {
        let old = row
        row = newRow
        if let old, old.hasSameDisplay(as: newRow) { return }
        displayUpdateCount += 1
        let item = newRow.item

        indexLabel.stringValue = String(format: "%02d", newRow.index)

        var titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .paragraphStyle: Self.middleTruncation,
            .foregroundColor: NSColor.white.withAlphaComponent(0.85)
        ]
        if newRow.isMissing {
            titleAttributes[.foregroundColor] = NSColor.systemRed.withAlphaComponent(0.6)
            titleAttributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            titleAttributes[.strikethroughColor] = NSColor.systemRed.withAlphaComponent(0.5)
        }
        titleLabel.attributedStringValue = NSAttributedString(string: item.displayTitle, attributes: titleAttributes)

        badge.update(text: item.badgeText, isMissing: newRow.isMissing)
        missingLabel.isHidden = !newRow.isMissing
        // A file that went away may be back with its disk, so its deck buttons stay.
        deckButtons.isHidden = item.isMissing
        if !item.isMissing {
            deckButtons.update(deckNumbers: newRow.deckNumbers, loaded: newRow.loadedDeckNumbers)
        }

        let wasRenaming = old?.isRenaming == true && old?.item.id == item.id
        if newRow.isRenaming && !wasRenaming {
            beginRenaming(newRow)
        } else if !newRow.isRenaming {
            endRenaming()
        }
    }

    private func beginRenaming(_ row: PlaylistItemRow) {
        renameField.stringValue = row.renameText.wrappedValue
        titleLabel.isHidden = true
        renameBox.isHidden = false
        // Like the SwiftUI field before it: focus once the row is on screen.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.row?.isRenaming == true else { return }
            self.window?.makeFirstResponder(self.renameField)
        }
    }

    private func endRenaming() {
        guard !renameBox.isHidden else { return }
        let wasEditing = renameField.currentEditor() != nil
        renameBox.isHidden = true
        titleLabel.isHidden = false
        if wasEditing, let table = enclosingTableView {
            window?.makeFirstResponder(table)
        }
    }

    private var enclosingTableView: NSTableView? {
        var view = superview
        while let current = view {
            if let table = current as? NSTableView { return table }
            view = current.superview
        }
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        // The rename field keeps every click, including its own text menu on a right click.
        if hit.isDescendant(of: renameBox) { return hit }
        // Other context clicks go to NSTableView, which shows the row's context menu.
        // A Control-click on a deck button must not load the row into that deck.
        guard NSApp.currentEvent?.opensContextMenu != true else { return nil }
        return hit.isDescendant(of: deckButtons) ? hit : nil
    }

    // MARK: Rename field

    func controlTextDidChange(_ obj: Notification) {
        row?.renameText.wrappedValue = renameField.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let row, row.isRenaming else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            row.onCommitRename()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            row.onCancelRename()
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // Clicking elsewhere commits, as the SwiftUI field did when it lost focus.
        guard let row, row.isRenaming else { return }
        row.onCommitRename()
    }
}

// MARK: - Extension Badge

private final class PlaylistBadgeView: NSView {
    private let label = NSTextField(labelWithString: "")
    var text: String { label.stringValue }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 3
        label.font = .monospacedSystemFont(ofSize: 8, weight: .bold)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(text: String, isMissing: Bool) {
        label.stringValue = text
        label.textColor = isMissing ? .systemRed.withAlphaComponent(0.3) : .white.withAlphaComponent(0.4)
        layer?.backgroundColor = (isMissing ? NSColor.systemRed : NSColor.white).withAlphaComponent(0.08).cgColor
    }
}

// MARK: - Deck Buttons

/// Load-to-deck buttons, or "No decks" when no deck window is open.
final class PlaylistDeckButtonsView: NSView {
    var onLoadToDeck: ((Int) -> Void)?
    private let stack = NSStackView()
    private let noDecksLabel = NSTextField(labelWithString: "No decks")
    private var buttons: [PlaylistDeckButton] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        noDecksLabel.font = .systemFont(ofSize: 9)
        noDecksLabel.textColor = .white.withAlphaComponent(0.2)
        stack.orientation = .horizontal
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(greaterThanOrEqualTo: stack.heightAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static let noDecksSize: NSSize = {
        let size = ("No decks" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 9)])
        return NSSize(width: ceil(size.width) + 4, height: ceil(size.height))
    }()

    /// The view's size for `deckCount` buttons, for callers that lay it out by hand.
    static func size(deckCount: Int) -> NSSize {
        guard deckCount > 0 else { return noDecksSize }
        return NSSize(width: CGFloat(deckCount) * 22 + CGFloat(deckCount - 1) * 3, height: 20)
    }

    func update(deckNumbers: [Int], loaded: Set<Int>) {
        if buttons.map(\.deckNumber) != deckNumbers || (deckNumbers.isEmpty && stack.arrangedSubviews.isEmpty) {
            stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            buttons = deckNumbers.map { number in
                let button = PlaylistDeckButton(deckNumber: number)
                button.target = self
                button.action = #selector(load(_:))
                return button
            }
            if buttons.isEmpty {
                stack.addArrangedSubview(noDecksLabel)
            } else {
                buttons.forEach { stack.addArrangedSubview($0) }
            }
        }
        for button in buttons {
            button.isLoaded = loaded.contains(button.deckNumber)
        }
    }

    @objc private func load(_ sender: PlaylistDeckButton) {
        onLoadToDeck?(sender.deckNumber)
    }
}

final class PlaylistDeckButton: NSButton {
    let deckNumber: Int
    var isLoaded = false {
        didSet { if isLoaded != oldValue { needsDisplay = true } }
    }

    init(deckNumber: Int) {
        self.deckNumber = deckNumber
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 20))
        title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        toolTip = "Load to Deck \(deckNumber)"
        setAccessibilityLabel("\(deckNumber)")
        setAccessibilityHelp("Load to Deck \(deckNumber)")
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let cyan = NSColor.systemCyan
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        (isLoaded ? cyan : cyan.withAlphaComponent(0.1)).setFill()
        path.fill()
        (isLoaded ? cyan : cyan.withAlphaComponent(0.3)).setStroke()
        path.lineWidth = 1
        path.stroke()
        if isHighlighted {
            NSColor.white.withAlphaComponent(0.15).setFill()
            path.fill()
        }

        let text = NSAttributedString(string: "\(deckNumber)", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .bold),
            .foregroundColor: isLoaded ? NSColor.black : cyan
        ])
        let size = text.size()
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}
