import AppKit
import Combine
import Quartz
import SwiftUI

/// The FastFind pane: toolbar, search field, index and sort controls, the results and
/// a footer. It follows `PlaylistSearchViewModel` and the few playlist values it shows,
/// coalesced into one `reconcile()` on the next main-queue turn.
final class PlaylistSearchView: NSView, QLPreviewPanelDataSource, QLPreviewPanelDelegate, NSMenuDelegate,
    NSPopoverDelegate {
    static let toolbarHeight = PlaylistWindowLayout.toolbarHeight

    let model: PlaylistSearchViewModel
    let playlist: PlaylistViewModel
    let searchBar = PlaylistSearchBar()
    let resultsCoordinator: PlaylistSearchResultsTable.Coordinator
    let resultsScrollView: PlaylistSearchResultsTable.ScrollView
    var resultsTable: NSTableView { resultsScrollView.documentView as! NSTableView }

    private let sidebarButton = ToolbarControlButton(symbol: "sidebar.left", pointSize: 12, weight: .medium,
                                                     size: PlaylistWindowLayout.toolbarButtonSize)
    private let titleLabel = NSTextField(labelWithString: "FastFind")
    /// The first, under the toolbar, only keeps its place: the window draws the header's hairline.
    private let dividers = [PlaylistDivider.headerPlaceholder()] + (1..<4).map { _ in PlaylistDivider() }
    private let depthLabel = NSTextField(labelWithString: "Search in")
    let depthPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    let fullWidthCheckbox = NSButton(checkboxWithTitle: "Full-width → ASCII", target: nil, action: nil)
    private let chooseButton = NSButton(title: "Choose Path…", target: nil, action: nil)
    let indexButton = PlaylistSearchIndexButton()
    private let libraryButton = NSButton()
    let sortButton = NSPopUpButton(frame: .zero, pullsDown: true)
    let pathLabel = NSTextField(labelWithString: "")
    let errorBanner = PlaylistSearchErrorBanner()
    private let overlay = NSView()
    private let overlaySpinner = NSProgressIndicator()
    private let overlayIcon = NSImageView()
    let overlayLabel = NSTextField(wrappingLabelWithString: "")
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let countLabel = NSTextField(labelWithString: "")
    private let searchingSpinner = NSProgressIndicator()
    let skippedLabel = NSTextField(labelWithString: "")
    let addButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private var libraryPopover: NSPopover?
    /// The text the search field last reported, to tell typing from a query set elsewhere.
    private var fieldQuery = ""

    private var subscriptions: Set<AnyCancellable> = []
    private var needsReconcile = false
    /// How many times the pane caught up with its models; tests check what is skipped.
    private(set) var reconcileCount = 0
    private var isSidebarVisible = true
    /// What the results table was last given, so unrelated changes skip it.
    private var shownTable: (revision: UInt, selection: Set<String>, decks: [Int], loaded: [Int: URL])?
    private var isAttached = true

    /// The file Quick Look shows, while its panel is open.
    private(set) var previewURL: URL? {
        didSet { updatePreviewPanel() }
    }

    init(model: PlaylistSearchViewModel, playlist: PlaylistViewModel) {
        self.model = model
        self.playlist = playlist
        let coordinator = PlaylistSearchResultsTable.Coordinator(PlaylistSearchResultsTable(
            entries: [], revision: 0, selection: .constant([]), deckNumbers: [], loadedURLs: [:],
            onPreview: {}, onDragEnded: {}, row: { _ in fatalError("no rows") }
        ))
        resultsCoordinator = coordinator
        resultsScrollView = PlaylistSearchResultsTable.makeScrollView(coordinator: coordinator)
        super.init(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        buildViews()
        subscribe()
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    // MARK: Views

    private static let font = NSFont.systemFont(ofSize: 11)

    private func buildViews() {
        sidebarButton.onPress = { [weak self] in self?.toggleSidebar() }
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.88)

        searchBar.onTextChange = { [weak self] text in
            guard let self else { return }
            self.fieldQuery = text
            guard self.model.query != text else { return }
            self.model.query = text
        }
        searchBar.onSubmit = { [weak self] in self?.model.rememberSearch(explicit: true) }

        depthLabel.font = Self.font
        depthLabel.textColor = .labelColor
        depthPopUp.controlSize = .small
        depthPopUp.font = Self.font
        depthPopUp.addItems(withTitles: ["Filename", "+ Parent folder", "+ Grandparent folder"])
        depthPopUp.target = self
        depthPopUp.action = #selector(changeDepth)

        fullWidthCheckbox.controlSize = .small
        fullWidthCheckbox.font = Self.font
        fullWidthCheckbox.target = self
        fullWidthCheckbox.action = #selector(toggleFullWidth)

        chooseButton.controlSize = .small
        chooseButton.font = Self.font
        chooseButton.target = self
        chooseButton.action = #selector(chooseDirectory)
        indexButton.target = self
        indexButton.action = #selector(rebuildIndex)

        libraryButton.bezelStyle = .push
        libraryButton.controlSize = .small
        libraryButton.image = SymbolImageCache.image("books.vertical", pointSize: 11)
        libraryButton.imagePosition = .imageOnly
        libraryButton.toolTip = "Bookmarked folders, recent searches and saved searches"
        libraryButton.target = self
        libraryButton.action = #selector(toggleLibrary)

        sortButton.controlSize = .small
        sortButton.font = Self.font
        sortButton.menu?.delegate = self
        let sortTitle = NSMenuItem(title: "Sort", action: nil, keyEquivalent: "")
        sortTitle.image = SymbolImageCache.image("arrow.up.arrow.down", pointSize: 11)
        sortButton.menu?.addItem(sortTitle)

        pathLabel.font = Self.font
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.maximumNumberOfLines = 1
        errorBanner.onDismiss = { [weak self] in self?.model.errorMessage = nil }

        overlaySpinner.style = .spinning
        overlaySpinner.controlSize = .small
        overlaySpinner.isDisplayedWhenStopped = false
        overlayIcon.image = SymbolImageCache.image("magnifyingglass", pointSize: 22)
        overlayIcon.contentTintColor = .secondaryLabelColor
        overlayLabel.font = Self.font
        overlayLabel.alignment = .center
        overlayLabel.isSelectable = false
        cancelButton.controlSize = .small
        cancelButton.font = Self.font
        cancelButton.target = self
        cancelButton.action = #selector(cancelIndexing)
        [overlaySpinner, overlayIcon, overlayLabel, cancelButton].forEach(overlay.addSubview)

        countLabel.font = Self.font
        countLabel.textColor = .secondaryLabelColor
        searchingSpinner.style = .spinning
        searchingSpinner.controlSize = .mini
        searchingSpinner.isDisplayedWhenStopped = false
        skippedLabel.font = Self.font
        skippedLabel.textColor = .systemOrange
        skippedLabel.lineBreakMode = .byTruncatingTail
        addButton.controlSize = .small
        addButton.font = Self.font
        addButton.menu?.delegate = self
        addButton.menu?.addItem(withTitle: "Add to Playlist", action: nil, keyEquivalent: "")

        let views: [NSView] = [sidebarButton, titleLabel, searchBar, depthLabel, depthPopUp, fullWidthCheckbox,
                               chooseButton, indexButton, libraryButton, sortButton, pathLabel, errorBanner,
                               resultsScrollView, overlay, countLabel, searchingSpinner, skippedLabel, addButton]
        views.forEach(addSubview)
        dividers.forEach(addSubview)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        // The playlist pane's toolbar: the sidebar toggle level with the sidebar header's buttons.
        let buttonY = PlaylistWindowLayout.toolbarButtonInset
        let rowMidY = buttonY + sidebarButton.size.height / 2
        let x = isSidebarVisible ? 8 : PlaylistWindowLayout.trafficLightInset
        sidebarButton.frame = NSRect(origin: NSPoint(x: x, y: buttonY), size: sidebarButton.size)
        let titleX = x + sidebarButton.size.width + 4
        place(titleLabel, x: titleX, midY: rowMidY - PlaylistWindowLayout.toolbarTitleRaise,
              width: max(0, width - 10 - titleX))

        var y = Self.toolbarHeight
        dividers[0].frame = NSRect(x: 0, y: y, width: width, height: 1)
        y += 1
        searchBar.frame = NSRect(x: 0, y: y, width: width, height: PlaylistSearchBar.height)
        y += PlaylistSearchBar.height
        dividers[1].frame = NSRect(x: 0, y: y, width: width, height: 1)
        y += 1
        y = layoutControls(top: y + 8, width: width) + 8
        dividers[2].frame = NSRect(x: 0, y: y, width: width, height: 1)
        y += 1

        let footerHeight = max(countLabel.intrinsicContentSize.height, addButton.intrinsicContentSize.height) + 16
        let footerY = bounds.height - footerHeight
        dividers[3].frame = NSRect(x: 0, y: footerY - 1, width: width, height: 1)
        let listFrame = NSRect(x: 0, y: y, width: width, height: max(0, footerY - 1 - y))
        resultsScrollView.frame = listFrame
        overlay.frame = listFrame
        layoutOverlay()
        layoutFooter(top: footerY, height: footerHeight, width: width)
    }

    /// The controls block between the search field and the results; returns its bottom.
    private func layoutControls(top: CGFloat, width: CGFloat) -> CGFloat {
        let left: CGFloat = 8
        let right = width - 8
        // First row: scope and the full-width option. As in SwiftUI, the scope picker's frame
        // takes what the checkbox leaves (at most 255) and centers the label and pop-up in it.
        let depthSize = depthPopUp.intrinsicContentSize
        let checkSize = fullWidthCheckbox.intrinsicContentSize
        let labelSize = depthLabel.intrinsicContentSize
        let row1Height = max(depthSize.height, checkSize.height, labelSize.height)
        let row1Mid = top + row1Height / 2
        let pickerFrameWidth = max(0, min(255, right - left - checkSize.width - 8))
        let labelGap: CGFloat = 8
        let popupWidth = max(0, min(depthSize.width, pickerFrameWidth - labelSize.width - labelGap))
        let pickerContentWidth = labelSize.width + labelGap + popupWidth
        let pickerX = left + max(0, ((pickerFrameWidth - pickerContentWidth) / 2).rounded())
        place(depthLabel, x: pickerX, midY: row1Mid)
        place(depthPopUp, x: pickerX + labelSize.width + labelGap, midY: row1Mid, width: popupWidth)
        place(fullWidthCheckbox, x: left + pickerFrameWidth + 8, midY: row1Mid)

        // Second row: path, index and library on the left, sort on the right.
        let row2Top = top + row1Height + 7
        let row2Height = max(chooseButton.intrinsicContentSize.height, indexButton.intrinsicContentSize.height,
                             sortButton.intrinsicContentSize.height)
        let row2Mid = row2Top + row2Height / 2
        var x = left
        for view in [chooseButton, indexButton, libraryButton] as [NSView] {
            place(view, x: x, midY: row2Mid)
            x += view.intrinsicContentSize.width + 6
        }
        // In a narrow pane the sort button gives up width rather than leave the pane.
        let sortWidth = sortButton.intrinsicContentSize.width
        let sortX = max(x, right - sortWidth)
        place(sortButton, x: sortX, midY: row2Mid, width: max(0, min(sortWidth, right - sortX)))

        // The folder, and any message.
        var y = row2Top + row2Height + 7
        let pathHeight = pathLabel.intrinsicContentSize.height
        pathLabel.frame = pathLabel.frame(forAlignmentRect: NSRect(x: left, y: y, width: max(0, right - left),
                                                                   height: pathHeight))
        y += pathHeight
        if !errorBanner.isHidden {
            y += 7
            let height = errorBanner.height(forWidth: right - left)
            errorBanner.frame = NSRect(x: left, y: y, width: max(0, right - left), height: height)
            y += height
        }
        return y
    }

    private func layoutOverlay() {
        let bounds = overlay.bounds
        let width = max(0, bounds.width - 32)
        var views: [(NSView, NSSize)] = []
        for view in [overlaySpinner, overlayIcon, overlayLabel, cancelButton] as [NSView] where !view.isHidden {
            if view === overlayLabel {
                let size = overlayLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1000)) ?? .zero
                views.append((view, NSSize(width: width, height: ceil(size.height))))
            } else if view === overlaySpinner {
                views.append((view, NSSize(width: 16, height: 16)))
            } else if view === overlayIcon {
                // SwiftUI gives a 22-point symbol a 27-point tall frame.
                views.append((view, NSSize(width: view.intrinsicContentSize.width, height: 27)))
            } else {
                views.append((view, view.intrinsicContentSize))
            }
        }
        let total = views.map(\.1.height).reduce(0, +) + CGFloat(max(0, views.count - 1)) * 8
        // `overlay` is not flipped: lay out from the top down.
        var y = ((bounds.height + total) / 2).rounded()
        for (view, size) in views {
            y -= size.height
            var rect = NSRect(x: ((bounds.width - size.width) / 2).rounded(), y: y, width: size.width, height: size.height)
            if view === overlayIcon {
                let glyph = view.intrinsicContentSize
                rect = NSRect(x: rect.minX, y: (rect.midY - glyph.height / 2).rounded(), width: glyph.width, height: glyph.height)
            }
            view.frame = view.frame(forAlignmentRect: rect)
            y -= 8
        }
    }

    private func layoutFooter(top: CGFloat, height: CGFloat, width: CGFloat) {
        let mid = top + height / 2
        place(countLabel, x: 8, midY: mid)
        var x = 8 + countLabel.intrinsicContentSize.width + 8
        if !searchingSpinner.isHidden {
            searchingSpinner.frame = NSRect(x: x, y: (mid - 6).rounded(), width: 12, height: 12)
            x += 12 + 8
        }
        // The add button keeps its size; the skipped note truncates in what is left.
        let addWidth = addButton.intrinsicContentSize.width
        let addX = width - 8 - addWidth
        place(addButton, x: addX, midY: mid)
        place(skippedLabel, x: x, midY: mid,
              width: max(0, min(skippedLabel.intrinsicContentSize.width, addX - 8 - x)))
    }

    /// Places a view by its alignment rectangle, which for a symbol is the glyph without its margins.
    private func place(_ view: NSView, x: CGFloat, midY: CGFloat, width: CGFloat? = nil) {
        let size = view.intrinsicContentSize
        view.frame = view.frame(forAlignmentRect: NSRect(
            x: x, y: (midY - size.height / 2).rounded(), width: width ?? size.width, height: size.height
        ))
    }

    // MARK: Models

    private func subscribe() {
        let refresh: (Any) -> Void = { [weak self] _ in self?.setNeedsReconcile() }
        // The pane shows nearly everything the search model publishes.
        model.objectWillChange.sink(receiveValue: refresh).store(in: &subscriptions)
        playlist.$isSidebarVisible.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        playlist.$activeDecks.map { Array($0.keys) }.removeDuplicates().dropFirst()
            .sink(receiveValue: refresh).store(in: &subscriptions)
        playlist.$deckLoadedURLs.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        playlist.$isLibraryReadOnly.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        model.$selectedResultIDs.removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.followSelectionInPreview() }
        }.store(in: &subscriptions)
    }

    /// `@Published` sends before the value is stored, so the update reads it on the next turn.
    private func setNeedsReconcile() {
        guard !needsReconcile else { return }
        needsReconcile = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconcile else { return }
            self.reconcile()
        }
    }

    private var isSearchReady: Bool { model.hasIndexed && !model.isIndexing }

    private var searchAvailabilityMessage: String {
        if model.isIndexing { return "Indexing… Search will be available when indexing finishes." }
        if model.directory == nil { return "Choose a folder to enable indexing." }
        return "Not indexed — click Index to enable search."
    }

    private var selectedFiles: [PlaylistSearchEntry] {
        let selection = model.selectedResultIDs
        guard !selection.isEmpty else { return [] }
        return model.results.filter { selection.contains($0.id) && !$0.isDirectory }
    }

    /// Brings everything shown up to date with the models.
    func reconcile() {
        needsReconcile = false
        guard isAttached else { return }
        reconcileCount += 1
        var relayout = false
        func set<T: Equatable>(_ current: T, _ new: T, _ apply: () -> Void) {
            guard current != new else { return }
            apply()
            relayout = true
        }

        if isSidebarVisible != playlist.isSidebarVisible {
            isSidebarVisible = playlist.isSidebarVisible
            relayout = true
        }

        let ready = isSearchReady
        searchBar.isEnabled = ready
        searchBar.toolTip = ready ? "Search indexed files" : searchAvailabilityMessage
        // While typing, the field leads; a query set elsewhere (a saved or recent search) still
        // replaces it. Comparing against the field's last report keeps a composing input method
        // undisturbed.
        if !searchBar.isEditing || model.query != fieldQuery {
            searchBar.replaceText(model.query)
            fieldQuery = model.query
        }

        depthPopUp.selectItem(at: min(2, max(0, model.folderDepth)))
        fullWidthCheckbox.state = model.convertFullWidth ? .on : .off
        fullWidthCheckbox.isEnabled = !model.isIndexing
        let indexState = PlaylistSearchIndexButton.State(model: model)
        set(indexButton.shown, indexState) { indexButton.update(indexState) }
        let path = model.directory?.path
        set(pathLabel.stringValue, path ?? "Choose a folder to search") {
            pathLabel.stringValue = path ?? "Choose a folder to search"
        }
        pathLabel.toolTip = path
        let message = model.errorMessage
        set(errorBanner.isHidden ? nil : errorBanner.message, message) {
            errorBanner.message = message ?? ""
            errorBanner.isHidden = message == nil
        }

        updateOverlay(ready: ready)
        let count = "\(model.results.count) results · \(model.indexedCount) indexed"
        set(countLabel.stringValue, count) { countLabel.stringValue = count }
        set(searchingSpinner.isHidden, !model.isSearching) {
            searchingSpinner.isHidden = !model.isSearching
            if model.isSearching { searchingSpinner.startAnimation(nil) } else { searchingSpinner.stopAnimation(nil) }
        }
        let skipped = model.skippedPaths
        let skippedText = skipped.isEmpty ? "" : "\(skipped.count) skipped"
        set(skippedLabel.stringValue, skippedText) { skippedLabel.stringValue = skippedText }
        skippedLabel.isHidden = skipped.isEmpty
        skippedLabel.toolTip = skipped.joined(separator: "\n")
        let selection = model.selectedResultIDs
        addButton.isEnabled = !playlist.isLibraryReadOnly && !selection.isEmpty
            && model.results.contains { selection.contains($0.id) && !$0.isDirectory }

        updateResultsTable()
        if relayout { needsLayout = true }
    }

    private func updateOverlay(ready: Bool) {
        let empty = model.results.isEmpty
        overlay.isHidden = !empty
        guard empty else {
            overlaySpinner.stopAnimation(nil)
            return
        }
        let indexing = model.isIndexing
        overlaySpinner.isHidden = !indexing
        if indexing { overlaySpinner.startAnimation(nil) } else { overlaySpinner.stopAnimation(nil) }
        cancelButton.isHidden = !indexing
        overlayIcon.isHidden = indexing || ready
        let text: String
        if indexing {
            text = "Indexing… \(model.indexedCount) items"
        } else if !ready {
            text = searchAvailabilityMessage
        } else {
            text = model.query.isEmpty ? "Enter words or a \"quoted phrase\" to search"
                : model.isSearching ? "Searching…" : "No results"
        }
        let warning = !indexing && !ready
        overlayLabel.font = .systemFont(ofSize: 11)
        overlayLabel.textColor = warning ? NSColor.systemOrange.withAlphaComponent(0.85) : .secondaryLabelColor
        if overlayLabel.stringValue != text {
            overlayLabel.stringValue = text
        }
        layoutOverlay()
    }

    private func updateResultsTable() {
        let revision = model.resultRevision
        let selection = model.selectedResultIDs
        let decks = playlist.sortedDeckNumbers
        let loaded = playlist.deckLoadedURLs
        if let shown = shownTable, shown.revision == revision, shown.selection == selection,
           shown.decks == decks, shown.loaded == loaded {
            return
        }
        shownTable = (revision, selection, decks, loaded)
        // Freeze row data for the table's native drag session, like the playlist.
        let entries = model.results
        let tokens = model.resultTokens
        let convert = model.resultConvertFullWidth
        let standardizedLoaded = loaded.mapValues(\.standardizedFileURL)
        let model = self.model
        resultsCoordinator.update(PlaylistSearchResultsTable(
            entries: entries, revision: revision,
            selection: Binding(get: { [weak model] in model?.selectedResultIDs ?? [] },
                               set: { [weak model] in model?.selectedResultIDs = $0 }),
            deckNumbers: decks, loadedURLs: loaded,
            onPreview: { [weak self] in
                guard let self, !self.model.selectedResultIDs.isEmpty else { return }
                self.togglePreview()
            },
            onDragEnded: { [weak model] in model?.rememberSearch() },
            viewport: model.viewport,
            menuItems: { [weak self] row in self?.contextMenuItems(clickedRow: row, entries: entries) ?? [] },
            row: { [weak self] index in
                let entry = entries[index]
                let url = entry.url.standardizedFileURL
                return PlaylistSearchResultRow(
                    entry: entry, index: index + 1, tokens: tokens, convertFullWidth: convert,
                    deckNumbers: decks,
                    loadedDeckNumbers: Set(decks.filter { standardizedLoaded[$0] == url }),
                    onLoadToDeck: { deck in
                        guard let self else { return }
                        self.model.load(entry, to: deck, playlist: self.playlist)
                    })
            }
        ), table: resultsTable)
    }

    // MARK: Menus

    private func contextMenuItems(clickedRow row: Int, entries: [PlaylistSearchEntry]) -> [NSMenuItem] {
        guard entries.indices.contains(row) else { return [] }
        let selection = model.selectedResultIDs
        let clicked = entries[row]
        let targets = selection.contains(clicked.id) ? entries.filter { selection.contains($0.id) } : [clicked]
        var items: [NSMenuItem] = [
            PlaylistMenuItem("Quick Look") { [weak self] in
                guard let self else { return }
                // Select the clicked row, as Finder does, so ↑ and ↓ move on from it.
                if !selection.contains(clicked.id) { model.selectedResultIDs = [clicked.id] }
                previewURL = targets.first?.url
                model.rememberSearch()
            },
            PlaylistMenuItem("Copy Full Path") { Self.copy(targets.map(\.url.path)) },
            PlaylistMenuItem("Copy Filename Only") { Self.copy(targets.map(\.url.lastPathComponent)) },
            .separator(),
            PlaylistMenuItem("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(targets.map(\.url))
            },
        ]
        if targets.count == 1, let entry = targets.first, !entry.isDirectory {
            for deck in playlist.sortedDeckNumbers {
                items.append(PlaylistMenuItem("Load to Deck \(deck)") { [weak self] in
                    guard let self else { return }
                    self.model.load(entry, to: deck, playlist: self.playlist)
                })
            }
        }
        let files = targets.filter { !$0.isDirectory }
        let add = NSMenuItem(title: "Add to Playlist", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        addPlaylistItems(for: files).forEach(submenu.addItem)
        add.submenu = submenu
        add.isEnabled = !files.isEmpty && !playlist.isLibraryReadOnly
        items.append(add)
        return items
    }

    /// One item per editable playlist, sorted by name, that adds `entries` to it.
    private func addPlaylistItems(for entries: [PlaylistSearchEntry]) -> [NSMenuItem] {
        let urls = entries.map(\.url)
        return playlist.library.playlists.values.filter { playlist.canEditPlaylist($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { target in
                PlaylistMenuItem(target.name) { [weak self] in self?.playlist.addDroppedURLs(urls, to: target.id) }
            }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // A pull-down button's first item is its title.
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        if menu === addButton.menu {
            addPlaylistItems(for: selectedFiles).forEach(menu.addItem)
        } else if menu === sortButton.menu {
            // The order is a submenu, as SwiftUI showed a Picker inside a Menu.
            let orders = NSMenu()
            for option in PlaylistSearchSort.allCases {
                let item = PlaylistMenuItem(option.title) { [weak self] in self?.model.sort = option }
                item.state = model.sort == option ? .on : .off
                orders.addItem(item)
            }
            let sort = NSMenuItem(title: "Sort", action: nil, keyEquivalent: "")
            sort.submenu = orders
            menu.addItem(sort)
            menu.addItem(.separator())
            let descending = PlaylistMenuItem("Descending") { [weak self] in
                guard let self else { return }
                self.model.descending.toggle()
            }
            descending.state = model.descending ? .on : .off
            menu.addItem(descending)
        }
    }

    private static func copy(_ values: [String]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(values.joined(separator: "\n"), forType: .string)
    }

    // MARK: Actions

    @objc private func toggleSidebar() { playlist.isSidebarVisible.toggle() }
    @objc private func changeDepth() { model.folderDepth = depthPopUp.indexOfSelectedItem }
    @objc private func toggleFullWidth() { model.convertFullWidth = fullWidthCheckbox.state == .on }
    @objc private func chooseDirectory() { model.chooseDirectory() }
    @objc private func rebuildIndex() { model.rebuildIndex() }
    @objc private func cancelIndexing() { model.cancelIndexing() }

    @objc private func toggleLibrary() {
        if let libraryPopover, libraryPopover.isShown {
            libraryPopover.performClose(nil)
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = PlaylistSearchLibraryViewController(model: model)
        popover.contentSize = PlaylistSearchLibraryViewController.contentSize
        libraryPopover = popover
        // Below the button, as SwiftUI placed it.
        popover.show(relativeTo: libraryButton.bounds, of: libraryButton, preferredEdge: .minY)
    }

    /// Lets the closed library go, so it stops following the search.
    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, popover === libraryPopover else { return }
        libraryPopover = nil
    }

    /// Called when the pane leaves the window: closes Quick Look and the library, and keeps the search.
    func detach() {
        guard isAttached else { return }
        isAttached = false
        libraryPopover?.close()
        previewURL = nil
        resultsCoordinator.viewportTracker.detach()
        model.rememberSearch()
    }

    // MARK: Quick Look

    private func togglePreview() {
        if previewURL != nil {
            previewURL = nil
        } else {
            previewURL = model.results.first { model.selectedResultIDs.contains($0.id) }?.url
            model.rememberSearch()
        }
    }

    private func followSelectionInPreview() {
        guard previewURL != nil else { return }
        let selection = model.selectedResultIDs
        let next = model.results.first { selection.contains($0.id) }?.url
        // Reloading the same file would restart a playing clip.
        if next != previewURL { previewURL = next }
    }

    private var isPreviewPanelOwner = false

    private func updatePreviewPanel() {
        if previewURL != nil {
            let panel = QLPreviewPanel.shared()!
            if isPreviewPanelOwner {
                panel.reloadData()
            } else {
                window?.makeFirstResponder(resultsTable)
                panel.makeKeyAndOrderFront(nil)
            }
        } else if isPreviewPanelOwner, QLPreviewPanel.sharedPreviewPanelExists() {
            QLPreviewPanel.shared()?.orderOut(nil)
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        isPreviewPanelOwner = true
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        isPreviewPanelOwner = false
        panel.dataSource = nil
        panel.delegate = nil
        // Closing the panel ends the preview, as the SwiftUI binding did.
        if previewURL != nil { previewURL = nil }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURL == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        previewURL as NSURL?
    }

    /// ↑ and ↓ move through the results, as in Finder; the preview follows the selection.
    /// Every other key, and an arrow with a modifier, stays with Quick Look.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        guard event.type == .keyDown, flags.isEmpty, [125, 126].contains(event.keyCode) else { return false }
        resultsTable.keyDown(with: event)
        return true
    }
}

/// "Index", "Reindex" or "Indexing…" on a colored rounded background.
final class PlaylistSearchIndexButton: NSButton {
    struct State: Equatable {
        var title: String
        var hasIndexed: Bool
        var isEnabled: Bool

        @MainActor init(model: PlaylistSearchViewModel) {
            title = model.isIndexing ? "Indexing…" : model.hasIndexed ? "Reindex" : "Index"
            hasIndexed = model.hasIndexed
            isEnabled = model.directory != nil && !model.isIndexing
        }

        init(title: String, hasIndexed: Bool, isEnabled: Bool) {
            self.title = title
            self.hasIndexed = hasIndexed
            self.isEnabled = isEnabled
        }
    }

    private(set) var shown = State(title: "", hasIndexed: false, isEnabled: true)
    private static let font = NSFont.systemFont(ofSize: 11, weight: .semibold)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        setButtonType(.momentaryPushIn)
        refusesFirstResponder = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ state: State) {
        shown = state
        isEnabled = state.isEnabled
        alphaValue = state.isEnabled ? 1 : 0.4
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let size = (shown.title as NSString).size(withAttributes: [.font: Self.font])
        return NSSize(width: ceil(size.width) + 20, height: ceil(size.height) + 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        let background = shown.hasIndexed ? NSColor.systemCyan.withAlphaComponent(0.12) : NSColor.systemOrange
        background.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        let text = NSAttributedString(string: shown.title, attributes: [
            .font: Self.font, .foregroundColor: shown.hasIndexed ? NSColor.systemCyan : NSColor.black,
        ])
        let size = text.size()
        text.draw(at: NSPoint(x: ((bounds.width - size.width) / 2).rounded(),
                              y: ((bounds.height - size.height) / 2).rounded()))
    }
}

/// An orange message with a dismiss button, up to three lines.
final class PlaylistSearchErrorBanner: NSView {
    var onDismiss: () -> Void = {}
    var message = "" {
        didSet {
            label.stringValue = message
            label.toolTip = message
        }
    }
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let dismissButton = NSButton()
    private static let font = NSFont.systemFont(ofSize: 10)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.08).cgColor
        icon.image = SymbolImageCache.image("exclamationmark.triangle", pointSize: 10)
        icon.contentTintColor = .systemOrange
        label.font = Self.font
        label.textColor = .systemOrange
        label.maximumNumberOfLines = 3
        label.isSelectable = false
        label.cell?.truncatesLastVisibleLine = true
        dismissButton.image = SymbolImageCache.image("xmark", pointSize: 10)
        dismissButton.contentTintColor = .systemOrange
        dismissButton.isBordered = false
        dismissButton.imagePosition = .imageOnly
        dismissButton.refusesFirstResponder = true
        dismissButton.toolTip = "Dismiss message"
        dismissButton.target = self
        dismissButton.action = #selector(dismiss)
        [icon, label, dismissButton].forEach(addSubview)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    private func labelWidth(forWidth width: CGFloat) -> CGFloat {
        max(0, width - 12 - icon.intrinsicContentSize.width - dismissButton.intrinsicContentSize.width - 12)
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        let labelSize = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: labelWidth(forWidth: width),
                                                                height: 1000)) ?? .zero
        let lineHeight = ceil(Self.font.ascender - Self.font.descender + Self.font.leading)
        return min(ceil(labelSize.height), lineHeight * 3) + 12
    }

    override func layout() {
        super.layout()
        let iconSize = icon.intrinsicContentSize
        icon.frame = icon.frame(forAlignmentRect: NSRect(x: 6, y: 7, width: iconSize.width, height: iconSize.height))
        let buttonSize = dismissButton.intrinsicContentSize
        dismissButton.frame = dismissButton.frame(forAlignmentRect: NSRect(
            x: bounds.width - 6 - buttonSize.width, y: 7, width: buttonSize.width, height: buttonSize.height))
        label.frame = NSRect(x: 6 + iconSize.width + 6, y: 6, width: labelWidth(forWidth: bounds.width),
                             height: max(0, bounds.height - 12))
    }

    @objc private func dismiss() { onDismiss() }
}
