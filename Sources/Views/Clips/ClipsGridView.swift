import AppKit
import Combine

/// The clips of the tab shown: a Bank's in rows of `ClipsModel.perRow` that fill the window's width, a Matrix's each in its place,
/// beside and under the heads of its rows and columns (`ClipsDeckHeads`, `ClipsColumnHeads`). Only those in sight have a view.
@MainActor
final class ClipsGridView: NSView, NSDraggingSource, NSMenuItemValidation {
    private static let padding: CGFloat = 8
    private static let top: CGFloat = 2
    static let gap: CGFloat = 6
    /// Between a Matrix's rows, which have a name at their end.
    private static let rowGap: CGFloat = 5
    /// After a Matrix's last column, under the button for one more.
    static let addColumnWidth: CGFloat = 40

    let model: ClipsModel
    /// Weak: it holds this view. The window holds it.
    private(set) weak var scrollView: NSScrollView!
    /// The menus are the window's.
    var makeMenu: (_ clip: UUID?, _ frameTime: Double?, _ place: ClipPlace?) -> NSMenu? = { _, _, _ in nil }
    /// After it was scrolled, or its tiles changed their size.
    var onScroll: () -> Void = {}
    var makePlaceMenu: (ClipMappingTarget) -> NSMenu? = { _ in nil }

    private(set) var tiles: [ClipPlace: ClipTileView] = [:]
    private var spareTiles: [ClipTileView] = []
    private var clipOfTile: [ClipPlace: UUID] = [:]
    private var shownTab: UUID?
    /// How far each tab was scrolled.
    private var origins: [UUID: NSPoint] = [:]
    /// The empty place of a Matrix that was clicked, where Paste goes.
    private(set) var selectedPlace: ClipPlace?
    /// The place of a Matrix that something is dragged over, and what happens to the clip there.
    private var drop: (place: ClipPlace, text: String?)?
    private var draggedClip: UUID?
    private let insertLine = NSView()
    private let emptyLabel = DeckPassiveLabel("Drop videos, images or web video links here", font: .systemFont(ofSize: 11),
                                              color: .white.withAlphaComponent(0.4))

    private struct Hover {
        let clip: UUID
        let position: Double
    }
    private var hover: Hover?
    private var stripStart: DispatchWorkItem?
    private(set) var nameField: ClipNameField?
    /// Whether the window is open (`ClipsWindowView`).
    var isShown = true
    private var subscriptions: Set<AnyCancellable> = []

    init(model: ClipsModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        insertLine.wantsLayer = true
        insertLine.layer?.backgroundColor = ClipsLook.blue.cgColor
        insertLine.layer?.cornerRadius = 1.5
        insertLine.isHidden = true
        addSubview(emptyLabel)
        addSubview(insertLine)
        registerForDraggedTypes([.clips] + NSPasteboard.deckMediaTypes)
        model.pictures.changes.sink { [weak self] in
            guard let self, isShown else { return }
            showTiles()
        }.store(in: &subscriptions)
        model.pictures.stripChanges.sink { [weak self] in self?.showPicture(of: self?.hover?.clip) }.store(in: &subscriptions)
    }

    /// The view that this one scrolls in, once.
    func makeScrollView() -> NSScrollView {
        let scrollView = NSScrollView()
        self.scrollView = scrollView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = self
        scrollView.contentView.postsBoundsChangedNotifications = true
        // Not a publisher: that would hold the content view, which holds this one.
        NotificationCenter.default.addObserver(self, selector: #selector(wasScrolled), name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        return scrollView
    }

    @objc private func wasScrolled() {
        showTiles()
        onScroll()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { NSApp.isActive }

    // MARK: Layout

    private var tab: ClipTab { model.library.selected }
    private var isMatrix: Bool { tab.kind == .matrix }
    private var isMapping: Bool { model.midi.store.isMappingMode }
    private(set) var columns = 1
    private(set) var tileSize = NSSize(width: 100, height: 71)
    /// From one column to the next. Not whole points in a Bank, so that its rows end at the window's edge.
    private(set) var pitch: CGFloat = 106
    /// From one row to the next.
    var rowHeight: CGFloat { tileSize.height + (isMatrix ? Self.rowGap : Self.gap) }

    /// How many places a Bank has: the clips and the next one, or, while inputs are mapped, whole rows.
    private func bankPlaces(_ tab: ClipTab) -> Int {
        let count = tab.clips.count + 1
        guard isMapping else { return count }
        return (max(count, ClipsModel.mappedPlaces) + columns - 1) / columns * columns
    }

    private func frame(column: Int, row: Int) -> NSRect {
        NSRect(x: (isMatrix ? 0 : Self.padding) + (CGFloat(column) * pitch).rounded(),
               y: (isMatrix ? 0 : Self.top) + CGFloat(row) * rowHeight, width: tileSize.width, height: tileSize.height)
    }

    func frame(of place: ClipPlace) -> NSRect {
        switch place {
        case .bank(let index): return frame(column: index % columns, row: index / columns)
        case .matrix(let deck, let column): return frame(column: column, row: tab.rows.firstIndex { $0.deck == deck } ?? 0)
        }
    }

    /// Those in the rectangle.
    private func places(in rect: NSRect, of tab: ClipTab) -> [ClipPlace] {
        func range(_ low: CGFloat, _ high: CGFloat, _ size: CGFloat, _ count: Int) -> Range<Int> {
            let first = min(max(Int(low / size), 0), count)
            return first..<max(min(Int(high / size) + 1, count), first)
        }
        guard tab.kind == .matrix else {
            let count = bankPlaces(tab)
            let rows = range(rect.minY - Self.top, rect.maxY - Self.top, rowHeight, (count + columns - 1) / columns)
            // Scrolled past the last one, until the clips that are gone leave a shorter list.
            let end = min(rows.upperBound * columns, count)
            return (min(rows.lowerBound * columns, end)..<end).map(ClipPlace.bank)
        }
        let shown = range(rect.minX, rect.maxX, pitch, tab.columns)
        return tab.rows[range(rect.minY, rect.maxY, rowHeight, tab.rows.count)].flatMap { row in
            shown.map { .matrix(deck: row.deck, column: $0) }
        }
    }

    /// The place of a Matrix at a point, also a little beside its tile.
    func matrixPlace(at point: NSPoint) -> ClipPlace? {
        guard isMatrix, point.x >= 0, point.y >= 0 else { return nil }
        let (column, row) = (Int(point.x / pitch), Int(point.y / rowHeight))
        guard column < tab.columns, tab.rows.indices.contains(row) else { return nil }
        return .matrix(deck: tab.rows[row].deck, column: column)
    }

    /// Remembers how far a tab was scrolled once another one is shown.
    func keepOrigin() {
        guard let old = shownTab, old != tab.id else { return }
        origins[old] = scrollView.contentView.bounds.origin
        shownTab = nil
    }

    /// After the clips, the tab or the window's size changed.
    func update() {
        keepOrigin()
        let tab = tab
        let view = scrollView.contentView.bounds.size
        var size = view
        if tab.kind == .matrix {
            columns = tab.columns
            tileSize.width = ClipsModel.tileWidths[model.tileStep]
            pitch = tileSize.width + Self.gap
        } else {
            let width = max(view.width - 2 * Self.padding, 40)
            columns = model.perRow
            pitch = (width + Self.gap) / CGFloat(columns)
            tileSize.width = max((pitch - Self.gap).rounded(.down), 1)
        }
        tileSize.height = (tileSize.width * 9 / 16).rounded() + ClipTileView.nameHeight
        if tab.kind == .matrix {
            let last = frame(column: tab.columns - 1, row: tab.rows.count - 1)
            size.width = max(last.maxX + Self.gap + Self.addColumnWidth, view.width)
            size.height = max(last.maxY + Self.rowGap + ClipsDeckHeads.addRowHeight, view.height)
        } else {
            let count = bankPlaces(tab)
            if isMapping { model.shownPlaces = count }
            size.height = max(frame(of: .bank(count - 1)).maxY + Self.padding, view.height)
        }

        let old = shownTab
        shownTab = tab.id
        if frame.size != size { setFrameSize(size) }
        if old != tab.id {
            endRenaming(saving: true)
            selectedPlace = nil
            scroll(to: origins[tab.id] ?? .zero)
        }
        if let nameField, tab.place(of: nameField.id) == nil { endRenaming(saving: false) }
        if case .matrix(let deck, let column)? = selectedPlace,
           model.selectedClip != nil || column >= tab.columns || tab.row(of: deck)?.clips[column] != nil || tab.row(of: deck) == nil {
            selectedPlace = nil
        }
        emptyLabel.isHidden = tab.kind == .matrix || !tab.clips.isEmpty || isMapping
        let labelSize = emptyLabel.intrinsicContentSize
        emptyLabel.frame = NSRect(x: Self.padding + 1, y: frame(column: 0, row: 0).maxY - 6, width: min(ceil(labelSize.width) + 2, view.width),
                                  height: ceil(labelSize.height))
        showTiles()
    }

    private func scroll(to origin: NSPoint) {
        let view = scrollView.contentView.bounds.size
        scrollView.contentView.scroll(to: NSPoint(x: min(max(origin.x, 0), max(frame.width - view.width, 0)),
                                                  y: min(max(origin.y, 0), max(frame.height - view.height, 0))))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// Shows the last column, after one was added.
    func scrollToEnd() { scroll(to: NSPoint(x: frame.width, y: scrollView.contentView.bounds.minY)) }

    /// Shows the tiles in sight, and asks for their pictures.
    private func showTiles() {
        let tab = tab
        // Another tab is about to be laid out: columns and scrolling are still the last one's.
        guard shownTab == tab.id else { return }
        let shown = places(in: scrollView.contentView.bounds, of: tab)
        let inSight = Set(shown)
        for (place, tile) in tiles where !inSight.contains(place) {
            tile.isHidden = true
            tile.reset()
            tiles[place] = nil
            clipOfTile[place] = nil
            spareTiles.append(tile)
        }
        var keys: [ClipPictures.Key] = []
        for place in shown {
            let tile = tiles[place] ?? makeTile()
            tiles[place] = tile
            let clip = tab.clip(at: place)
            if clipOfTile[place] != clip?.id {
                tile.reset()
                clipOfTile[place] = clip?.id
            }
            connect(tile, place, clip)
            let frame = frame(of: place)
            if tile.frame != frame { tile.frame = frame }
            tile.isHidden = false
            tile.show(content(of: clip, at: place), picture: clip.flatMap(picture))
            if let key = clip.flatMap(model.pictureKey) { keys.append(key) }
        }
        placeNameField()
        updateProgress()
        guard window?.isVisible ?? false else { return }
        model.pictures.want(keys, for: model)
    }

    private func makeTile() -> ClipTileView {
        if let tile = spareTiles.popLast() { return tile }
        let tile = ClipTileView()
        addSubview(tile, positioned: .below, relativeTo: insertLine)
        return tile
    }

    private func picture(of clip: Clip) -> CGImage? {
        guard case .ready = model.state(of: clip) else {
            return model.pictureKey(of: clip).flatMap(model.pictures.picture)
        }
        if let frame = hoveredFrame(of: clip) { return frame.picture }
        return model.pictureKey(of: clip).flatMap(model.pictures.picture)
    }

    private func content(of clip: Clip?, at place: ClipPlace) -> ClipTileView.Content {
        var content = ClipTileView.Content()
        if isMapping { content.mark = ClipMappingMark(.place(place), in: model.midi.store) }
        if let drop, drop.place == place { content.drop = .init(text: drop.text) }
        guard let clip else {
            content.isSelected = selectedPlace == place
            content.kind = isMapping || isMatrix ? .empty : .add
            if content.kind == .add { content.help = "Add Clips" }
            return content
        }
        // Neither is under the field.
        let isRenamed = nameField?.id == clip.id
        content.name = isRenamed ? "" : clip.title
        content.isSelected = model.selectedClip == clip.id && !isRenamed
        content.presence = model.presence(of: clip.id)
        content.state = model.state(of: clip)
        content.hasNoPicture = model.pictureKey(of: clip).map(model.pictures.hasFailed) ?? false
        // Its row says which deck it is on, unless it was opened on another.
        content.tags = model.decks(with: clip.id).filter { deck in if case .matrix(deck, _) = place { false } else { true } }.map {
            .init(text: MiniDeckNumbers.isMini($0) ? MiniDeckNumbers.badge(for: $0) : "\($0)", isOnMaster: model.decksOnMaster.contains($0))
        }
        if clip.isWeb { content.tags.append(.init(text: "WEB", isQuiet: true)) }
        if case .failed(let reason) = content.state { content.help = reason } else { content.help = clip.title }
        return content
    }

    /// The lines under the clips that are open. Often, so nothing else is looked at.
    func updateProgress() {
        for (place, tile) in tiles {
            guard let clip = clipOfTile[place] else { continue }
            let decks = model.decks(with: clip)
            tile.progress = (decks.first(where: model.decksOnMaster.contains) ?? decks.first).flatMap(model.progress)
        }
    }

    // MARK: What the tiles do

    private func connect(_ tile: ClipTileView, _ place: ClipPlace, _ clip: Clip?) {
        tile.onPress = { [weak self, weak tile] in
            guard let self, let tile else { return }
            self.window?.makeFirstResponder(self)
            if self.isMapping {
                self.model.midi.selectClipForMapping(.place(place))
            } else if let clip {
                self.model.press(clip.id)
            } else if self.isMatrix {
                self.select(place)
            } else if let menu = self.makeMenu(nil, nil, nil) {
                menu.popUp(positioning: nil, at: NSPoint(x: tile.frame.minX, y: tile.frame.maxY - ClipTileView.nameHeight + 3), in: self)
            }
        }
        tile.onName = { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
            self.model.select(clip?.id)
        }
        tile.onRename = { [weak self] in if let clip { self?.beginRenaming(clip.id) } }
        tile.onDrag = { [weak self, weak tile] in if let self, let tile, let clip { self.drag(clip, tile, $0) } }
        tile.onHover = { [weak self] in self?.hover(clip, at: $0) }
        tile.makeMenu = { [weak self] in
            guard let self else { return nil }
            if self.isMapping { return self.makePlaceMenu(.place(place)) }
            if let clip { self.model.select(clip.id) } else if self.isMatrix { self.select(place) }
            return self.makeMenu(clip?.id, clip.flatMap { self.hoveredFrame(of: $0)?.time }, place)
        }
    }

    /// An empty place of a Matrix, for Paste.
    private func select(_ place: ClipPlace?) {
        model.select(nil)
        selectedPlace = place
        showTiles()
    }

    /// A press beside the tiles.
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        select(nil)
        if event.opensContextMenu { rightMouseDown(with: event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !isMapping, !isMatrix, let menu = makeMenu(nil, nil, nil) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // MARK: The pointer over a picture

    /// Moving across it goes through the video. Not at once: the pointer may only pass by.
    private func hover(_ clip: Clip?, at position: Double?) {
        let last = hover
        if let clip, let position, !isMapping, model.state(of: clip) == .ready, !model.isStill(clip) {
            hover = Hover(clip: clip.id, position: position)
        } else {
            hover = nil
        }
        if hover?.clip != last?.clip {
            stripStart?.cancel()
            stripStart = nil
            model.pictures.wantStrip(of: nil, for: model)
            if let clip, hover != nil, let key = model.stripKey(of: clip) {
                let start = DispatchWorkItem { [weak self] in
                    guard let self, self.hover?.clip == clip.id else { return }
                    self.model.pictures.wantStrip(of: key, for: self.model)
                }
                stripStart = start
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: start)
            }
        }
        if last?.clip != hover?.clip { showPicture(of: last?.clip) }
        showPicture(of: hover?.clip)
    }

    /// Only the picture of one clip, as it changes with the pointer.
    private func showPicture(of id: UUID?) {
        guard let id, let place = clipOfTile.first(where: { $0.value == id })?.key, let tile = tiles[place], let clip = tab.clip(at: place) else { return }
        tile.show(tile.content, picture: picture(of: clip))
    }

    private func hoveredFrame(of clip: Clip) -> ClipPictures.Frame? {
        guard let hover, hover.clip == clip.id, let key = model.stripKey(of: clip) else { return nil }
        return model.pictures.stripFrame(of: key, at: hover.position)
    }

    // MARK: Keys and the Edit menu

    private var selectedClip: UUID? { model.selectedClip.flatMap { tab.place(of: $0) == nil ? nil : $0 } }

    override func keyDown(with event: NSEvent) {
        // Return, as in the Playlist.
        if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]), let selectedClip {
            return beginRenaming(selectedClip)
        }
        let isDelete = event.specialKey == .delete || event.specialKey == .deleteForward || event.specialKey == .backspace
        guard isDelete, event.modifierFlags.isDisjoint(with: [.command, .option, .control]), let selectedClip else {
            return super.keyDown(with: event)
        }
        model.library.remove(selectedClip)
    }

    @objc func cut(_ sender: Any?) {
        guard let selectedClip else { return }
        let place = tab.place(of: selectedClip)
        model.copy(selectedClip)
        model.library.remove(selectedClip)
        // Paste puts it back.
        if isMatrix { select(place) }
    }

    @objc func copy(_ sender: Any?) {
        if let selectedClip { model.copy(selectedClip) }
    }

    @objc func paste(_ sender: Any?) {
        guard tab.hasRoom(at: selectedPlace) else { return }
        model.paste(to: tab.id, at: selectedPlace)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(cut(_:)), #selector(copy(_:)): return selectedClip != nil
        case #selector(paste(_:)): return tab.hasRoom(at: selectedPlace) && model.canPaste()
        default: return true
        }
    }

    // MARK: Renaming

    func beginRenaming(_ id: UUID) {
        endRenaming(saving: true)
        guard tab.place(of: id) != nil, let clip = model.library.clip(id) else { return }
        // Its keys would be learned instead.
        MIDIMappingStore.stopWaitingForInput()
        model.select(id)
        let field = ClipNameField(id: id, name: clip.title, font: ClipsLook.nameFont, next: self) { [weak self] name in
            guard let self else { return }
            self.nameField = nil
            if let name, name != self.model.library.clip(id)?.title { self.model.library.editClip(id) { $0.name = name } }
            self.showTiles()
        }
        nameField = field
        addSubview(field)
        showTiles()
        field.begin()
    }

    private func placeNameField() {
        guard let nameField, let place = tab.place(of: nameField.id) else { return }
        let frame = frame(of: place)
        nameField.frame = NSRect(x: frame.minX, y: frame.maxY - ClipTileView.nameHeight, width: frame.width,
                                 height: ClipNameField.height(for: ClipsLook.nameFont))
    }

    func endRenaming(saving: Bool) { nameField?.end(saving: saving) }

    // MARK: Dragging a clip

    private func drag(_ clip: Clip, _ tile: ClipTileView, _ event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: model.pasteboardItem(for: clip))
        let picture = tile.pictureRect
        let image = tile.dragImage ?? NSImage(size: picture.size, flipped: false) { rect in
            NSColor.black.withAlphaComponent(0.7).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            ClipsLook.draw(clip.title, font: ClipsLook.nameFont, color: .white, in: rect)
            return true
        }
        item.setDraggingFrame(convert(picture, from: tile), contents: image)
        draggedClip = clip.id
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { draggedClip = nil }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.move, .copy] : .copy
    }

    /// What a drag over this window would do: with ⌥ a clip is copied, else moved.
    static func operation(for sender: NSDraggingInfo, in model: ClipsModel) -> NSDragOperation {
        let types = sender.draggingPasteboard.types ?? []
        if types.contains(.clips) {
            return sender.draggingSource is ClipsGridView && sender.draggingSourceOperationMask.contains(.move) ? .move : .copy
        }
        // Looked at again when dropped: reading it at every move takes too long with many files.
        return types.contains(.fileURL) || types.contains(.URL) ? .copy : []
    }

    /// The place of a Bank before which something dropped at a point goes, and the row it is seen in.
    func insertion(at point: NSPoint) -> (index: Int, line: NSRect) {
        let count = tab.clips.count
        let row = min(max(Int((point.y - Self.top) / (tileSize.height + Self.gap)), 0), count / columns)
        let column = min(max(Int(((point.x - Self.padding) / pitch).rounded()), 0), columns)
        let index = min(row * columns + column, count)
        let isAtRowEnd = index > row * columns && index % columns == 0
        let tile = frame(of: .bank(isAtRowEnd ? index - 1 : index))
        let x = isAtRowEnd ? tile.maxX + Self.gap / 2 : tile.minX - Self.gap / 2
        return (index, NSRect(x: x - 1.5, y: tile.minY, width: 3, height: tile.height - ClipTileView.nameHeight))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = Self.operation(for: sender, in: model)
        guard operation != [] else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        scroll(toward: point)
        guard isMatrix else {
            insertLine.frame = insertion(at: point).line
            insertLine.isHidden = false
            return operation
        }
        // Left by a Bank, when a mapped pad changed the tab under the drag.
        insertLine.isHidden = true
        guard let place = matrixPlace(at: point) else {
            showDrop(nil)
            return []
        }
        var text: String?
        if let clip = tab.clip(at: place), clip.id != draggedClip || operation == .copy {
            text = operation == .move && draggedClip.flatMap(tab.place) != nil ? "Swap" : "Replace"
        }
        showDrop((place, text))
        return operation
    }

    private func showDrop(_ drop: (place: ClipPlace, text: String?)?) {
        guard drop?.place != self.drop?.place || drop?.text != self.drop?.text else { return }
        self.drop = drop
        showTiles()
    }

    /// Near an edge the list goes on.
    private func scroll(toward point: NSPoint) {
        let visible = scrollView.contentView.bounds
        func step(_ at: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            let edge: CGFloat = 22
            return at < low + edge ? -8 : at > high - edge ? 8 : 0
        }
        let by = NSPoint(x: isMatrix ? step(point.x, visible.minX, visible.maxX) : 0, y: step(point.y, visible.minY, visible.maxY))
        if by != .zero { scroll(to: NSPoint(x: visible.minX + by.x, y: visible.minY + by.y)) }
    }

    private func endDrop() {
        insertLine.isHidden = true
        showDrop(nil)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { endDrop() }
    override func draggingEnded(_ sender: NSDraggingInfo) { endDrop() }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        endDrop()
        let point = convert(sender.draggingLocation, from: nil)
        let place = isMatrix ? matrixPlace(at: point) : .bank(insertion(at: point).index)
        guard let place else { return false }
        return model.paste(sender.draggingPasteboard, moving: Self.operation(for: sender, in: model) == .move, to: tab.id, at: place)
    }
}
