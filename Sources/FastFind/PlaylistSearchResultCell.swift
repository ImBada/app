import AppKit

/// What one FastFind result row shows, plus its load action.
struct PlaylistSearchResultRow {
    let entry: PlaylistSearchEntry
    let index: Int
    let tokens: [String]
    let convertFullWidth: Bool
    let deckNumbers: [Int]
    let loadedDeckNumbers: Set<Int>
    let onLoadToDeck: (Int) -> Void

    func hasSameDisplay(as other: PlaylistSearchResultRow) -> Bool {
        entry == other.entry && index == other.index && tokens == other.tokens
            && convertFullWidth == other.convertFullWidth && deckNumbers == other.deckNumbers
            && loadedDeckNumbers == other.loadedDeckNumbers
    }

    /// Whether the row shows load buttons at its trailing edge.
    var showsDeckButtons: Bool { !entry.isDirectory }
}

/// One FastFind result drawn with AppKit: index, title with its extension and size,
/// up to two lines of folder tags, and the load-to-deck buttons. Frames are computed
/// by hand so the row's height can be measured for any width without laying out views.
final class PlaylistSearchResultCell: NSTableCellView {
    static let estimatedHeight: CGFloat = 42
    static let minimumHeight: CGFloat = 30
    private static let insets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
    private static let spacing: CGFloat = 8
    private static let titleFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let badgeFont = NSFont.monospacedSystemFont(ofSize: 8, weight: .bold)
    private static let sizeFont = NSFont.systemFont(ofSize: 9)
    private static let indexFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)

    private(set) var row: PlaylistSearchResultRow?
    /// How many times the cell redrew its content; tests check that unchanged rows are skipped.
    private(set) var displayUpdateCount = 0
    private var rowData: PlaylistSearchRowData?

    private let indexLabel = NSTextField(labelWithString: "")
    private let folderIcon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let badge = PlaylistSearchBadgeView()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let tagsView = PlaylistSearchTagsView()
    let deckButtons = PlaylistDeckButtonsView()

    var displayedTitle: String { titleLabel.stringValue }
    var badgeFrame: NSRect { badge.frame }
    var titleFrame: NSRect { titleLabel.frame }
    var sizeFrame: NSRect { sizeLabel.frame }
    var tags: PlaylistSearchTagsView { tagsView }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)
        indexLabel.font = Self.indexFont
        indexLabel.textColor = .white.withAlphaComponent(0.3)
        indexLabel.alignment = .center
        folderIcon.image = SymbolImageCache.image("folder", pointSize: 11)
        folderIcon.contentTintColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        sizeLabel.font = Self.sizeFont
        sizeLabel.textColor = .secondaryLabelColor
        deckButtons.onLoadToDeck = { [weak self] number in self?.row?.onLoadToDeck(number) }
        [indexLabel, folderIcon, titleLabel, badge, sizeLabel, tagsView, deckButtons].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// Stores the row for its actions, and redraws only when what it shows changed.
    func apply(_ newRow: PlaylistSearchResultRow) {
        let old = row
        row = newRow
        if let old, old.hasSameDisplay(as: newRow) { return }
        displayUpdateCount += 1
        let entry = newRow.entry
        let data = PlaylistSearchRowData.cached(url: entry.url, isDirectory: entry.isDirectory,
                                                convertFullWidth: newRow.convertFullWidth)
        rowData = data
        indexLabel.stringValue = String(format: "%02d", newRow.index)
        folderIcon.isHidden = !entry.isDirectory
        titleLabel.attributedStringValue = Self.title(data, row: newRow)
        if let badgeText = Self.badgeText(newRow) {
            badge.isHidden = false
            badge.text = badgeText
        } else {
            badge.isHidden = true
        }
        sizeLabel.isHidden = entry.isDirectory
        if !entry.isDirectory {
            sizeLabel.stringValue = ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
        }
        tagsView.isHidden = data.tags.isEmpty
        tagsView.update(tags: data.tags, row: newRow)
        deckButtons.isHidden = !newRow.showsDeckButtons
        if newRow.showsDeckButtons {
            // The buttons' constraints need room for them before they arrive; `layout()` places it.
            deckButtons.setFrameSize(PlaylistDeckButtonsView.size(deckCount: newRow.deckNumbers.count))
            deckButtons.update(deckNumbers: newRow.deckNumbers, loaded: newRow.loadedDeckNumbers)
        }
        toolTip = entry.id
        needsLayout = true
    }

    // MARK: Layout

    /// The row's height in a table column of `width`.
    static func height(of row: PlaylistSearchResultRow, width: CGFloat) -> CGFloat {
        let data = PlaylistSearchRowData.cached(url: row.entry.url, isDirectory: row.entry.isDirectory,
                                                convertFullWidth: row.convertFullWidth)
        return frames(for: row, data: data, width: width).height
    }

    private struct Frames {
        var index = NSRect.zero
        var folder = NSRect.zero
        var title = NSRect.zero
        var badge = NSRect.zero
        var size = NSRect.zero
        var tags = NSRect.zero
        var tagArrangement: PlaylistSearchTagLayout.Arrangement?
        var decks = NSRect.zero
        var height: CGFloat = minimumHeight
    }

    private static func frames(for row: PlaylistSearchResultRow, data: PlaylistSearchRowData,
                               width: CGFloat) -> Frames {
        var frames = Frames()
        let entry = row.entry
        let left = insets.left
        let right = width - insets.right

        // As the SwiftUI row's HStacks laid it out: a Spacer between two views adds a second
        // 8-point gap, and labels sit 2 points outside their text on either side.
        let labelInset: CGFloat = 2
        var trailing = right - spacing
        var decksSize = NSSize.zero
        if row.showsDeckButtons {
            decksSize = PlaylistDeckButtonsView.size(deckCount: row.deckNumbers.count)
            trailing -= decksSize.width + spacing
        }
        var x = left + 20 + spacing
        var folderSize = NSSize.zero
        if entry.isDirectory {
            folderSize = SymbolImageCache.image("folder", pointSize: 11)?.size ?? .zero
            x += folderSize.width + spacing
        }
        let textWidth = max(0, trailing - x)

        // First line: title, extension badge, then the size at the far end.
        let titleHeight = lineHeight(titleFont)
        var lineEnd = x + textWidth
        if !entry.isDirectory {
            let sizeWidth = ceil(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
                .size(withAttributes: [.font: sizeFont]).width)
            frames.size = NSRect(x: lineEnd - sizeWidth - labelInset, y: 0, width: sizeWidth + 2 * labelInset,
                                 height: lineHeight(sizeFont))
            lineEnd -= sizeWidth + spacing
        }
        lineEnd -= spacing
        var badgeSize = NSSize.zero
        if let text = badgeText(row) {
            badgeSize = PlaylistSearchBadgeView.size(for: text)
        }
        let titleIdeal = ceil(title(data, row: row).size().width)
        let available = max(0, lineEnd - x)
        if badgeSize.width > 0 {
            // A long extension gives way before the title shrinks below half the line.
            let titleReserve = min(titleIdeal, (available / 2).rounded(.down))
            badgeSize.width = max(0, min(badgeSize.width, available - titleReserve - spacing))
        }
        let titleWidth = max(0, min(titleIdeal, available - (badgeSize.width > 0 ? badgeSize.width + spacing : 0)))
        frames.title = NSRect(x: x - labelInset, y: 0, width: titleWidth + 2 * labelInset, height: titleHeight)
        if badgeSize.width > 0 {
            // A long extension truncates rather than running into the size label.
            let badgeX = x + titleWidth + spacing
            frames.badge = NSRect(x: badgeX, y: ((titleHeight - badgeSize.height) / 2).rounded(),
                                  width: max(0, min(badgeSize.width, lineEnd - badgeX)), height: badgeSize.height)
        }
        let firstLineHeight = max(titleHeight, badgeSize.height, frames.size.height)
        frames.size.origin.y = ((firstLineHeight - frames.size.height) / 2).rounded()

        var textHeight = firstLineHeight
        if !data.tags.isEmpty {
            let arrangement = PlaylistSearchTagsView.arrange(data.tags, row: row, width: textWidth)
            frames.tagArrangement = arrangement
            frames.tags = NSRect(x: x, y: firstLineHeight + 4, width: textWidth, height: arrangement.size.height)
            textHeight = frames.tags.maxY
        }

        let contentHeight = max(textHeight, lineHeight(indexFont), row.showsDeckButtons ? decksSize.height : 0)
        // As the SwiftUI row: 3 points above and below, at least 26 tall, inside 2-point cell insets.
        let rowContent = max(26, contentHeight + 6)
        frames.height = max(minimumHeight, ceil(rowContent) + 4)

        // Center the content block vertically, like an HStack.
        let top = (frames.height - contentHeight) / 2
        func centered(_ height: CGFloat) -> CGFloat { (frames.height - height) / 2 }
        frames.index = NSRect(x: left, y: centered(lineHeight(indexFont)), width: 20, height: lineHeight(indexFont))
        if entry.isDirectory {
            frames.folder = NSRect(x: left + 20 + spacing, y: centered(folderSize.height),
                                   width: folderSize.width, height: folderSize.height)
        }
        let textTop = top + (contentHeight - textHeight) / 2
        frames.title.origin.y += textTop
        frames.badge.origin.y += textTop
        frames.size.origin.y += textTop
        frames.tags.origin.y += textTop
        if row.showsDeckButtons {
            frames.decks = NSRect(x: right - decksSize.width, y: centered(decksSize.height),
                                  width: decksSize.width, height: decksSize.height)
        }
        return frames
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let row, let rowData else { return }
        let frames = Self.frames(for: row, data: rowData, width: bounds.width)
        func align(_ rect: NSRect) -> NSRect { backingAlignedRect(rect, options: .alignAllEdgesNearest) }
        indexLabel.frame = align(frames.index)
        folderIcon.frame = align(frames.folder)
        titleLabel.frame = align(frames.title)
        badge.frame = align(frames.badge)
        sizeLabel.frame = align(frames.size)
        tagsView.frame = align(frames.tags)
        tagsView.arrangement = frames.tagArrangement
        deckButtons.frame = align(frames.decks)
    }

    // MARK: Text

    static func lineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    private static let middleTruncation: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        return style
    }()

    private static func title(_ data: PlaylistSearchRowData, row: PlaylistSearchResultRow) -> NSAttributedString {
        PlaylistSearchHighlight.text(data.title, tokens: row.tokens, convertFullWidth: row.convertFullWidth,
            alreadyNormalized: true, style: "title", attributes: [
                .font: titleFont,
                .foregroundColor: NSColor.white.withAlphaComponent(0.85),
                .paragraphStyle: middleTruncation,
            ])
    }

    private static func badgeText(_ row: PlaylistSearchResultRow) -> NSAttributedString? {
        let entry = row.entry
        let ext = entry.url.pathExtension
        guard !entry.isDirectory, !ext.isEmpty else { return nil }
        let filename = entry.url.lastPathComponent
        return PlaylistSearchHighlight.text(filename, tokens: row.tokens, convertFullWidth: row.convertFullWidth,
            displayRange: NSRange(location: filename.utf16.count - ext.utf16.count, length: ext.utf16.count),
            uppercase: true, style: "badge", attributes: [
                .font: badgeFont,
                .foregroundColor: NSColor.white.withAlphaComponent(0.4),
            ])
    }

    // MARK: Mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        // Context clicks go to NSTableView, which shows the row's menu; a Control-click
        // on a deck button must not load the row into that deck.
        guard NSApp?.currentEvent?.opensContextMenu != true else { return nil }
        return hit.isDescendant(of: deckButtons) ? hit : nil
    }
}

/// The file extension on a faint rounded background.
final class PlaylistSearchBadgeView: NSView {
    var text = NSAttributedString() {
        didSet { needsDisplay = true }
    }

    static func size(for text: NSAttributedString) -> NSSize {
        let size = text.size()
        return NSSize(width: ceil(size.width) + 8, height: ceil(size.height) + 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
        let size = text.size()
        let rect = NSRect(x: 4, y: (bounds.height - size.height) / 2, width: bounds.width - 8, height: size.height)
        guard rect.width > 0 else { return }
        if size.width <= rect.width {
            text.draw(at: rect.origin)
        } else {
            text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}

/// Folder tags in up to two lines, with an ellipsis when some do not fit.
final class PlaylistSearchTagsView: NSView, NSViewToolTipOwner {
    private static let font = NSFont.systemFont(ofSize: 9, weight: .medium)
    private static let spacing: CGFloat = 4
    private static let tailTruncation: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()
    private static let marker = NSAttributedString(string: "…", attributes: [
        .font: font, .foregroundColor: NSColor.secondaryLabelColor,
    ])

    private var texts: [NSAttributedString] = []
    private var kinds: [PlaylistSearchRowData.Tag.Kind] = []
    private var plainTexts: [String] = []
    var arrangement: PlaylistSearchTagLayout.Arrangement? {
        didSet {
            guard arrangement != oldValue else { return }
            needsDisplay = true
            updateToolTips()
        }
    }

    override var isFlipped: Bool { true }

    func update(tags: [PlaylistSearchRowData.Tag], row: PlaylistSearchResultRow) {
        texts = tags.map { Self.text($0, row: row) }
        kinds = tags.map(\.kind)
        plainTexts = tags.map(\.text)
        needsDisplay = true
        updateToolTips()
    }

    static func arrange(_ tags: [PlaylistSearchRowData.Tag], row: PlaylistSearchResultRow,
                        width: CGFloat) -> PlaylistSearchTagLayout.Arrangement {
        let sizes = tags.map { tagSize(text($0, row: row)) }
        return PlaylistSearchTagLayout.arrange(sizes: sizes, marker: tagSize(marker), width: width, spacing: spacing)
    }

    private static func tagSize(_ text: NSAttributedString) -> CGSize {
        let size = text.size()
        return CGSize(width: size.width + 10, height: PlaylistSearchResultCell.lineHeight(font) + 4)
    }

    private static func text(_ tag: PlaylistSearchRowData.Tag, row: PlaylistSearchResultRow) -> NSAttributedString {
        let isType = tag.kind == .type
        return PlaylistSearchHighlight.text(tag.text, tokens: row.tokens,
            convertFullWidth: isType && row.convertFullWidth, alreadyNormalized: true,
            style: isType ? "typeTag" : "folderTag", attributes: [
                .font: font,
                .foregroundColor: isType ? NSColor.black : NSColor.white.withAlphaComponent(0.9),
                .paragraphStyle: tailTruncation,
            ])
    }

    private static func color(_ kind: PlaylistSearchRowData.Tag.Kind) -> NSColor {
        switch kind {
        case .type: return .systemMint.withAlphaComponent(0.8)
        case .parent: return .systemIndigo.withAlphaComponent(0.65)
        case .grandparent: return .systemRed.withAlphaComponent(0.55)
        }
    }

    /// Each tag shows its own text, and the space around them all of the tags, as the SwiftUI
    /// row's `.help` did. The view owns every rectangle (AppKit does not retain the owner) and
    /// answers by point, so whichever overlapping rectangle AppKit picks, the text matches.
    private func updateToolTips() {
        removeAllToolTips()
        guard !plainTexts.isEmpty else { return }
        addToolTip(bounds, owner: self, userData: nil)
        guard let arrangement else { return }
        for frame in arrangement.tags {
            guard let frame else { continue }
            addToolTip(frame, owner: self, userData: nil)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { updateToolTips() }
    }

    func toolTipText(at point: NSPoint) -> String {
        if let arrangement {
            for (index, frame) in arrangement.tags.enumerated() {
                guard let frame, frame.contains(point), plainTexts.indices.contains(index) else { continue }
                return plainTexts[index]
            }
        }
        return plainTexts.joined(separator: " · ")
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        toolTipText(at: point)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let arrangement else { return }
        for (index, frame) in arrangement.tags.enumerated() {
            guard let frame, texts.indices.contains(index) else { continue }
            Self.color(kinds[index]).setFill()
            NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).fill()
            Self.draw(texts[index], in: frame)
        }
        if let marker = arrangement.marker {
            Self.draw(Self.marker, in: marker)
        }
    }

    private static func draw(_ text: NSAttributedString, in frame: CGRect) {
        let rect = frame.insetBy(dx: 5, dy: 2)
        guard rect.width > 0 else { return }
        text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}
