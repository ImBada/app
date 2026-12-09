import AppKit
import Combine

/// The FastFind library popover: bookmarked folders, recent searches and saved searches.
final class PlaylistSearchLibraryViewController: NSViewController {
    static let contentSize = NSSize(width: 340, height: 300)

    let model: PlaylistSearchViewModel
    private(set) var section = 0

    private let segments = NSSegmentedControl(labels: ["Folders", "Recent", "Saved"],
                                              trackingMode: .selectOne, target: nil, action: nil)
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "Retry Reading Saved Searches", target: nil, action: nil)
    private let primaryButton = NSButton(title: "", target: nil, action: nil)
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let listStack = NSStackView()
    private var subscriptions: Set<AnyCancellable> = []
    private var needsRefresh = false
    private var needsListRefresh = false
    /// How many times the list was rebuilt, for tests.
    private(set) var listBuildCount = 0
    var canSaveCurrentSearch: Bool { primaryButton.isEnabled }

    init(model: PlaylistSearchViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        root.frame = NSRect(origin: .zero, size: Self.contentSize)
        root.setHuggingPriority(.defaultLow, for: .vertical)

        segments.selectedSegment = section
        segments.controlSize = .small
        segments.font = .systemFont(ofSize: 11)
        segments.target = self
        segments.action = #selector(changeSection)

        errorLabel.font = .systemFont(ofSize: 10)
        errorLabel.textColor = .systemOrange
        for button in [retryButton, primaryButton, clearButton] {
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11)
            button.bezelStyle = .push
            button.target = self
        }
        retryButton.action = #selector(retry)
        primaryButton.action = #selector(primaryAction)
        clearButton.action = #selector(clearRecent)

        let buttonRow = NSStackView(views: [primaryButton, NSView(), clearButton])
        buttonRow.orientation = .horizontal

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 8
        listStack.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(listStack)
        scrollView.documentView = document
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        NSLayoutConstraint.activate([
            listStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: document.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
        ])

        // As SwiftUI drew the segmented Picker: its label, then segments sized to their titles.
        let sectionLabel = NSTextField(labelWithString: "Search Library")
        sectionLabel.font = .systemFont(ofSize: 11)
        let sectionRow = NSStackView(views: [sectionLabel, segments, NSView()])
        sectionRow.orientation = .horizontal
        sectionRow.spacing = 8
        for subview in [sectionRow, errorLabel, retryButton, buttonRow, scrollView] as [NSView] {
            root.addArrangedSubview(subview)
        }
        for subview in [sectionRow, errorLabel, buttonRow, scrollView] as [NSView] {
            subview.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24).isActive = true
        }
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view = root
        preferredContentSize = Self.contentSize
        subscribe()
        refresh()
    }

    private func subscribe() {
        let refresh: (Any) -> Void = { [weak self] _ in self?.setNeedsRefresh(list: true) }
        model.$preferences.sink(receiveValue: refresh).store(in: &subscriptions)
        model.$preferencesError.sink(receiveValue: refresh).store(in: &subscriptions)
        model.$directory.sink(receiveValue: refresh).store(in: &subscriptions)
        // Typing only changes whether the current search can be saved.
        model.$query.sink { [weak self] _ in self?.setNeedsRefresh(list: false) }.store(in: &subscriptions)
    }

    /// `@Published` sends before the value is stored, so the refresh reads it on the next turn.
    private func setNeedsRefresh(list: Bool) {
        needsListRefresh = needsListRefresh || list
        guard !needsRefresh else { return }
        needsRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsRefresh else { return }
            if self.needsListRefresh {
                self.refresh()
            } else {
                self.needsRefresh = false
                self.refreshButtons()
            }
        }
    }

    func refresh() {
        needsRefresh = false
        needsListRefresh = false
        refreshButtons()
        let enabled = model.preferencesError == nil
        rebuildList(enabled: enabled)
    }

    private func refreshButtons() {
        let error = model.preferencesError
        errorLabel.stringValue = error ?? ""
        errorLabel.isHidden = error == nil
        retryButton.isHidden = error == nil
        let enabled = error == nil
        segments.selectedSegment = section

        if section == 0 {
            primaryButton.title = model.isCurrentLocationFavorite ? "Folder Bookmarked" : "Bookmark Current Folder"
            primaryButton.isEnabled = enabled && model.directory != nil && !model.isCurrentLocationFavorite
            clearButton.isHidden = true
        } else {
            primaryButton.title = "Save Current Search…"
            primaryButton.isEnabled = enabled && model.directory != nil
                && !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            clearButton.isHidden = section != 1
            clearButton.isEnabled = enabled && !model.preferences.recent.isEmpty
        }
    }

    /// What the list shows, so an update to another section (a search entering Recent while
    /// Saved is open) leaves its rows alone.
    private enum ListContent: Equatable {
        case locations([PlaylistSearchLocation])
        case conditions(section: Int, [PlaylistSearchCondition])
    }
    private var shownList: (content: ListContent, enabled: Bool)?

    private func rebuildList(enabled: Bool) {
        let content: ListContent = section == 0 ? .locations(model.preferences.locations)
            : .conditions(section: section, section == 1 ? model.preferences.recent : model.preferences.saved)
        if let shownList, shownList.content == content, shownList.enabled == enabled { return }
        shownList = (content, enabled)
        listBuildCount += 1
        listStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let rows: [PlaylistSearchLibraryRow]
        if section == 0 {
            listStack.spacing = 8
            rows = model.preferences.locations.map { location in
                PlaylistSearchLibraryRow(lines: [.init(location.path, weight: .regular, secondary: false,
                                                       maxLines: 2, middle: true)],
                    symbol: "folder", toolTip: location.path, removeHelp: "Remove bookmark",
                    onSelect: { [weak self] in self?.model.selectLocation(location) },
                    onRemove: { [weak self] in self?.model.removeLocation(location.id) })
            }
            if rows.isEmpty { listStack.addArrangedSubview(Self.emptyLabel("No bookmarked folders")) }
        } else {
            listStack.spacing = 10
            let conditions = section == 1 ? model.preferences.recent : model.preferences.saved
            let canRemove = section == 2
            rows = conditions.map { condition in
                PlaylistSearchLibraryRow(lines: [
                    .init(condition.name, weight: .medium, secondary: false, maxLines: 2, middle: false),
                    .init(condition.location.path, weight: .regular, secondary: true, maxLines: 1, middle: true),
                    .init("\(Self.scopeTitle(condition.folderDepth)) · \(condition.sort.title)\(condition.descending ? " ↓" : " ↑")",
                          weight: .regular, secondary: true, maxLines: 1, middle: false, size: 10),
                ], symbol: nil, toolTip: condition.query + "\n" + condition.location.path,
                    removeHelp: canRemove ? "Remove saved search" : nil,
                    onSelect: { [weak self] in self?.model.apply(condition) },
                    onRemove: { [weak self] in self?.model.removeSavedSearch(condition.id) })
            }
            if rows.isEmpty { listStack.addArrangedSubview(Self.emptyLabel("No searches yet")) }
        }
        for row in rows {
            row.isEnabled = enabled
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
    }

    private static func emptyLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        return label
    }

    static func scopeTitle(_ depth: Int) -> String {
        switch depth {
        case 1: return "Parent folder"
        case 2: return "Grandparent folder"
        default: return "Filename"
        }
    }

    // MARK: Actions

    @objc private func changeSection() {
        section = max(0, segments.selectedSegment)
        refresh()
    }

    func select(section: Int) {
        self.section = section
        if isViewLoaded { refresh() }
    }

    @objc private func retry() { model.reloadPreferences() }

    @objc private func clearRecent() { model.clearRecentSearches() }

    @objc private func primaryAction() {
        if section == 0 {
            model.addCurrentLocation()
        } else {
            askToSaveSearch()
        }
    }

    private func askToSaveSearch() {
        let alert = NSAlert()
        alert.messageText = "Save Search"
        alert.informativeText = "Saves the query, folder, search options and sort order."
        let field = NSTextField(string: model.query)
        field.placeholderString = "Name"
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        model.saveSearch(named: field.stringValue)
        select(section: 2)
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// One clickable library entry, with an optional remove button.
private final class PlaylistSearchLibraryRow: NSView {
    struct Line {
        let text: String
        let weight: NSFont.Weight
        let secondary: Bool
        let maxLines: Int
        let middle: Bool
        var size: CGFloat = 11

        init(_ text: String, weight: NSFont.Weight, secondary: Bool, maxLines: Int, middle: Bool, size: CGFloat = 11) {
            self.text = text
            self.weight = weight
            self.secondary = secondary
            self.maxLines = maxLines
            self.middle = middle
            self.size = size
        }
    }

    var isEnabled = true {
        didSet { alphaValue = isEnabled ? 1 : 0.5 }
    }
    private let onSelect: () -> Void
    private let onRemove: () -> Void

    init(lines: [Line], symbol: String?, toolTip: String, removeHelp: String?,
         onSelect: @escaping () -> Void, onRemove: @escaping () -> Void) {
        self.onSelect = onSelect
        self.onRemove = onRemove
        super.init(frame: .zero)
        self.toolTip = toolTip

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        for line in lines {
            let label = NSTextField(wrappingLabelWithString: line.text)
            label.font = .systemFont(ofSize: line.size, weight: line.weight)
            label.textColor = line.secondary ? .secondaryLabelColor : .labelColor
            label.maximumNumberOfLines = line.maxLines
            label.lineBreakMode = line.middle && line.maxLines == 1 ? .byTruncatingMiddle : .byTruncatingTail
            label.cell?.truncatesLastVisibleLine = true
            label.isSelectable = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            textStack.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true
        }

        var views: [NSView] = []
        if let symbol {
            let icon = NSImageView(image: SymbolImageCache.image(symbol, pointSize: 11) ?? NSImage())
            icon.contentTintColor = .labelColor
            icon.setContentHuggingPriority(.required, for: .horizontal)
            views.append(icon)
        }
        views.append(textStack)
        if let removeHelp {
            let remove = NSButton(image: SymbolImageCache.image("minus.circle", pointSize: 11) ?? NSImage(),
                                  target: self, action: #selector(remove))
            remove.isBordered = false
            remove.toolTip = removeHelp
            remove.setContentHuggingPriority(.required, for: .horizontal)
            views.append(remove)
        }
        // The text takes the room there is, keeping the remove button at the trailing edge.
        textStack.setHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = symbol == nil ? .centerY : .firstBaseline
        row.spacing = 8
        row.distribution = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, let hit = super.hitTest(point) else { return nil }
        return hit is NSButton ? hit : self
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onSelect()
    }

    @objc private func remove() {
        guard isEnabled else { return }
        onRemove()
    }
}
