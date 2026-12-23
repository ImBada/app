import AppKit

/// An effect's font: its family, which opens the picker, and its style.
final class FXFontControl: NSView {
    private let family = FXFontFamilyButton()
    private let styles = NSPopUpButton.effects(pullsDown: false)
    private(set) var name: String
    /// Nil until they are read, and for a font this Mac lacks.
    private(set) var info: FXFontCatalog.Info?
    private let catalog = FXFontCatalog.shared
    private let sample: () -> String
    private let willOpen: () -> Void
    private let changed: (String) -> Void
    private(set) var popover: NSPopover?
    private static let styleWidth: CGFloat = 128
    private static let gap: CGFloat = 4

    /// `sample` is the text the picker shows in each font. `willOpen` runs before the picker takes
    /// the keyboard.
    init(name: String, sample: @escaping () -> String,
         willOpen: @escaping () -> Void = {}, changed: @escaping (String) -> Void) {
        self.name = name
        self.sample = sample
        self.willOpen = willOpen
        self.changed = changed
        super.init(frame: .zero)
        family.onPress = { [weak self] in self?.openPicker() }
        family.toolTip = "Choose a font"
        styles.toolTip = "Style"
        styles.target = self
        styles.action = #selector(pickStyle)
        addSubview(family)
        addSubview(styles)
        // The list is there by the time the picker opens.
        catalog.prepare()
        read()
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let familyWidth = max(0, bounds.width - Self.styleWidth - Self.gap)
        family.frame = NSRect(x: 0, y: 0, width: familyWidth, height: bounds.height)
        styles.frame = NSRect(x: familyWidth + Self.gap, y: 0, width: Self.styleWidth, height: bounds.height)
    }

    #if VJDECK_TESTING
    var familyText: String { family.effectsCell?.shownTitle ?? "" }
    var stylePopup: NSPopUpButton { styles }
    var sampleText: String { sample() }
    var picker: FXFontPicker? { popover?.contentViewController as? FXFontPicker }
    #endif

    /// Shows a font set elsewhere, such as by a preset, without sending it back.
    func show(_ name: String) {
        guard name != self.name else { return }
        self.name = name
        read()
    }

    private func read() {
        let name = self.name
        var isRead = false
        catalog.info(of: name) { [weak self] info in
            isRead = true
            guard let self, self.name == name else { return }
            self.info = info
            self.showInfo(missing: info == nil)
        }
        // What it showed stays until then, unless that was nothing.
        if !isRead, info == nil { family.effectsCell?.movingTitle = name }
    }

    private func showInfo(missing: Bool) {
        family.effectsCell?.movingTitle = info?.family.title ?? "\(name) (not on this Mac)"
        family.effectsCell?.titleColor = missing ? .systemOrange : .white.withAlphaComponent(0.88)
        family.toolTip = missing ? "This Mac does not have \(name). The system font stands in for it." : "Choose a font"
        // Not `addItems`, which drops a title that is there already.
        styles.removeAllItems()
        for style in info?.styles ?? [] {
            let item = NSMenuItem(title: style.title, action: nil, keyEquivalent: "")
            item.representedObject = style.name
            styles.menu?.addItem(item)
        }
        styles.selectItem(at: info?.styles.firstIndex { $0.name == name } ?? -1)
        styles.isEnabled = (info?.styles.count ?? 0) > 1
    }

    private func set(_ name: String) {
        guard name != self.name else { return }
        show(name)
        changed(name)
    }

    @objc private func pickStyle() {
        guard let name = styles.selectedItem?.representedObject as? String else { return }
        set(name)
    }

    // MARK: Picker

    func openPicker() {
        guard window != nil, popover?.isShown != true else { return }
        willOpen()
        let style = info?.styles.first { $0.name == name }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = FXFontPicker(
            catalog: catalog, family: info?.family, style: style, sample: sample(),
            scale: window?.backingScaleFactor ?? 2, choose: { [weak self] in self?.set($0.name) },
            dismiss: { [weak popover] in popover?.close() }
        )
        self.popover = popover
        popover.show(relativeTo: family.bounds, of: family, preferredEdge: .maxY)
    }

    /// A row can go while its picker is open, as when a cue loads a preset.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { popover?.close() }
    }
}

/// Looks like the window's popups, but opens the picker: a menu of a thousand fonts would hold up
/// the main thread each time it opens.
private final class FXFontFamilyButton: NSPopUpButton {
    var onPress: () -> Void = {}

    init() {
        super.init(frame: .zero, pullsDown: false)
        let cell = FXPopUpCell(textCell: "", pullsDown: false)
        cell.movingTitle = ""
        self.cell = cell
        focusRingType = .none
        refusesFirstResponder = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) { onPress() }
}

/// The fonts, each with the effect's text in it. A click or the arrows change the effect's font at
/// once and keep the list open; Return closes it, and Escape clears the search and then closes.
/// Focus stays in the search field. The table makes views only for the rows in sight, and their
/// samples come from a background queue (`FXFontSamples`), so the list opens and scrolls the same
/// with a thousand fonts.
final class FXFontPicker: NSViewController, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let size = NSSize(width: 400, height: 420)
    static let rowHeight: CGFloat = 28
    private static let margin: CGFloat = 12
    private static let listTop: CGFloat = 42

    private let search = NSSearchField()
    private let scroll = NSScrollView()
    let table = NSTableView()
    private let empty = NSTextField(labelWithString: "")
    private let catalog: FXFontCatalog
    private let style: FXFontStyle?
    private let sample: String
    private let scale: CGFloat
    private let choose: (FXFontStyle) -> Void
    private let dismiss: () -> Void
    private(set) lazy var samples = FXFontSamples(text: sample, style: style, size: FXFontCell.sampleSize, scale: scale) {
        [weak self] in self?.showSample(of: $0)
    }
    private var families: [FXFontFamily] = []
    /// In the order shown.
    private(set) var visible: [FXFontFamily] = []
    private(set) var selected: FXFontFamily?
    /// Counts the choices, so that a family that took longer to read never replaces a later one.
    private var choice = 0
    private var boundsObserver: NSObjectProtocol?
    /// Sees every change of the search, also letters an input method is still composing, which the
    /// field does not report.
    private var edits: NSObjectProtocol?

    /// `family` is the one chosen now, and `style` its style, which the other families' closest to
    /// it stand for as long as the list is open.
    init(catalog: FXFontCatalog, family: FXFontFamily?, style: FXFontStyle?, sample: String, scale: CGFloat,
         choose: @escaping (FXFontStyle) -> Void, dismiss: @escaping () -> Void) {
        self.catalog = catalog
        self.style = style
        self.sample = sample
        self.scale = scale
        self.choose = choose
        self.dismiss = dismiss
        selected = family
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        if let edits { NotificationCenter.default.removeObserver(edits) }
    }

    override func loadView() {
        let root = FXFontPickerRoot(frame: NSRect(origin: .zero, size: Self.size))
        view = root
        search.placeholderString = "Search fonts"
        search.controlSize = .small
        search.font = .systemFont(ofSize: 11)
        search.delegate = self
        search.frame = NSRect(x: Self.margin, y: 10, width: Self.size.width - 2 * Self.margin, height: 22)

        let column = NSTableColumn(identifier: FXFontCell.identifier)
        column.width = Self.size.width
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.refusesFirstResponder = true
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(click)

        scroll.frame = NSRect(x: 0, y: Self.listTop, width: Self.size.width, height: Self.size.height - Self.listTop)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = table
        scroll.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.wantSamples() }
        }

        empty.font = .systemFont(ofSize: 12, weight: .medium)
        empty.textColor = .white.withAlphaComponent(0.4)
        empty.alignment = .center
        empty.frame = NSRect(x: 0, y: Self.size.height / 2 - 10, width: Self.size.width, height: 20)
        [search, scroll, empty].forEach { root.addSubview($0) }
        preferredContentSize = Self.size

        families = catalog.families
        update()
        // A font may have been installed since.
        catalog.reload { [weak self] families in
            guard let self, families != self.families || self.visible.isEmpty else { return }
            self.families = families
            self.update()
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(search)
        if edits == nil, let editor = search.currentEditor() as? NSTextView {
            edits = NotificationCenter.default.addObserver(
                forName: NSTextStorage.didProcessEditingNotification, object: editor.textStorage, queue: nil
            ) { [weak self] _ in
                // After this event, as composed letters are settled by deleting and typing them again.
                DispatchQueue.main.async { self?.searchIfChanged() }
            }
        }
        reveal(centered: true)
        scroll.flashScrollers()
    }

    #if VJDECK_TESTING
    var searchField: NSSearchField { search }
    #endif

    // MARK: List

    /// What is typed, with a letter still being composed.
    private var query: String {
        (search.currentEditor()?.string ?? search.stringValue).trimmingCharacters(in: .whitespaces)
    }
    private var shownQuery = ""

    private func searchIfChanged() {
        if query != shownQuery { update() }
    }

    private func update() {
        let query = self.query
        shownQuery = query
        visible = query.isEmpty ? families : families.filter { $0.matches(query) }
        empty.stringValue = families.isEmpty ? "Reading fonts…" : "No matching fonts"
        empty.isHidden = !visible.isEmpty
        table.reloadData()
        select()
        reveal(centered: true)
        wantSamples()
    }

    /// Marks the chosen family's row, if it is listed.
    private func select() {
        guard let row = selectedRow else { return table.deselectAll(nil) }
        table.selectRowIndexes([row], byExtendingSelection: false)
    }

    private var selectedRow: Int? { selected.flatMap { selected in visible.firstIndex { $0.name == selected.name } } }

    private func reveal(centered: Bool) {
        guard let row = selectedRow else { return table.scrollRowToVisible(0) }
        guard centered else { return table.scrollRowToVisible(row) }
        let height = scroll.contentView.bounds.height
        let y = table.rect(ofRow: row).midY - height / 2
        table.scroll(NSPoint(x: 0, y: min(max(y, 0), max(0, table.bounds.height - height))))
    }

    /// Asks for the samples of the rows in sight, then of a few on either side.
    private func wantSamples() {
        let rows = table.rows(in: table.visibleRect)
        guard rows.length > 0 else { return samples.want([]) }
        let shown = rows.location..<min(rows.location + rows.length, visible.count)
        let after = shown.upperBound..<min(shown.upperBound + 8, visible.count)
        let before = max(0, shown.lowerBound - 8)..<shown.lowerBound
        samples.want((Array(shown) + Array(after) + before.reversed()).map { visible[$0].name })
    }

    private func showSample(of family: String) {
        let rows = table.rows(in: table.visibleRect)
        for row in rows.location..<min(rows.location + rows.length, visible.count) where visible[row].name == family {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? FXFontCell)?.show(samples.image(of: family))
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: FXFontCell.identifier, owner: nil) as? FXFontCell ?? FXFontCell()
        let family = visible[row]
        cell.show(title: family.title)
        cell.show(samples.image(of: family.name))
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        tableView.makeView(withIdentifier: FXFontRow.identifier, owner: nil) as? FXFontRow ?? FXFontRow()
    }

    // MARK: Choosing

    @objc private func click() {
        guard visible.indices.contains(table.clickedRow) else { return select() }
        pick(table.clickedRow)
    }

    private func pick(_ row: Int) {
        let family = visible[row]
        let changes = family.name != selected?.name
        selected = family
        select()
        reveal(centered: false)
        guard changes else { return }
        choice += 1
        let choice = self.choice
        catalog.style(in: family, closestTo: style) { [weak self] style in
            guard let self, self.choice == choice, let style else { return }
            self.choose(style)
        }
    }

    private func move(_ step: Int) {
        guard !visible.isEmpty else { return }
        guard let row = selectedRow else { return pick(step > 0 ? 0 : visible.count - 1) }
        pick(min(max(row + step, 0), visible.count - 1))
    }

    // MARK: Search field

    func controlTextDidChange(_ obj: Notification) { searchIfChanged() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        let page = max(1, Int(scroll.contentView.bounds.height / Self.rowHeight) - 1)
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)): move(-1)
        case #selector(NSResponder.moveDown(_:)): move(1)
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)): move(-page)
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)): move(page)
        case #selector(NSResponder.insertNewline(_:)):
            // The first match of a search, unless one of them is chosen.
            if !query.isEmpty, selectedRow == nil, !visible.isEmpty { pick(0) }
            dismiss()
        case #selector(NSResponder.cancelOperation(_:)):
            if search.stringValue.isEmpty {
                dismiss()
            } else {
                search.stringValue = ""
                update()
            }
        default:
            return false
        }
        return true
    }
}

private final class FXFontPickerRoot: NSView {
    override var isFlipped: Bool { true }
}

/// A family's name, and its sample once that is drawn.
final class FXFontCell: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("font")
    static let sampleSize = CGSize(width: 206, height: FXFontPicker.rowHeight)
    private let label = NSTextField(labelWithString: "")
    private let sample = CALayer()
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        wantsLayer = true
        label.font = .systemFont(ofSize: 11)
        label.textColor = .white.withAlphaComponent(0.72)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        sample.contentsGravity = .resize
        layer?.addSublayer(sample)
    }

    required init?(coder: NSCoder) { fatalError() }

    #if VJDECK_TESTING
    var hasSample: Bool { sample.contents != nil }
    #endif

    func show(title: String) { label.stringValue = title }

    func show(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sample.contents = image
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let size = Self.sampleSize
        label.frame = NSRect(x: 12, y: 7, width: max(0, bounds.width - size.width - 28), height: 14)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sample.frame = CGRect(x: bounds.width - size.width - 8, y: 0, width: size.width, height: size.height)
        CATransaction.commit()
    }
}

private final class FXFontRow: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("fontRow")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
    }

    required init?(coder: NSCoder) { fatalError() }

    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.systemCyan.withAlphaComponent(0.2).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}
