import AppKit
import Combine

/// The clips of the Bank shown, in rows that fill the window's width. Only those in sight have a view.
@MainActor
final class ClipsGridView: NSView, NSDraggingSource, NSMenuItemValidation {
    private static let padding: CGFloat = 8
    private static let top: CGFloat = 2
    private static let gap: CGFloat = 6

    let model: ClipsModel
    let scrollView = NSScrollView()
    /// The menus are the window's.
    var makeMenu: (_ clip: UUID?, _ frameTime: Double?) -> NSMenu? = { _, _ in nil }
    var makePlaceMenu: (ClipMappingTarget) -> NSMenu? = { _ in nil }

    /// By place.
    private(set) var tiles: [Int: ClipTileView] = [:]
    private var spareTiles: [ClipTileView] = []
    private var clipOfTile: [Int: UUID] = [:]
    private var shownTab: UUID?
    /// How far each tab was scrolled.
    private var places: [UUID: CGFloat] = [:]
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

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = self
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.publisher(for: NSView.boundsDidChangeNotification, object: scrollView.contentView)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.showTiles() } }
            .store(in: &subscriptions)
        model.pictures.changes.sink { [weak self] in self?.showTiles() }.store(in: &subscriptions)
        model.pictures.stripChanges.sink { [weak self] in self?.showPicture(of: self?.hover?.clip) }.store(in: &subscriptions)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { NSApp.isActive }

    // MARK: Layout

    private var clips: [Clip] { model.library.selected.clips }
    private var isMapping: Bool { model.midi.store.isMappingMode }
    private(set) var columns = 1
    private var tileSize = NSSize(width: 100, height: 71)

    /// How many places there are: the clips and the next one, or, while inputs are mapped, whole rows.
    private var placeCount: Int {
        let count = clips.count + 1
        guard isMapping else { return count }
        return max(ClipsModel.mappedPlaces, (count + columns - 1) / columns * columns)
    }

    func frame(of index: Int) -> NSRect {
        NSRect(x: Self.padding + CGFloat(index % columns) * (tileSize.width + Self.gap),
               y: Self.top + CGFloat(index / columns) * (tileSize.height + Self.gap), width: tileSize.width, height: tileSize.height)
    }

    /// After the clips, the tab or the window's size changed.
    func update() {
        let view = scrollView.contentView.bounds.size
        let width = max(view.width - 2 * Self.padding, 40)
        columns = max(Int((width + Self.gap) / (ClipsModel.tileWidths[model.tileStep] + Self.gap)), 1)
        let tileWidth = ((width - CGFloat(columns - 1) * Self.gap) / CGFloat(columns)).rounded(.down)
        tileSize = NSSize(width: tileWidth, height: (tileWidth * 9 / 16).rounded() + ClipTileView.nameHeight)
        let count = placeCount
        if isMapping { model.shownPlaces = count }

        let tab = model.library.selectedID
        let old = shownTab
        if let old, old != tab { places[old] = scrollView.contentView.bounds.minY }
        shownTab = tab
        let size = NSSize(width: view.width, height: max(frame(of: count - 1).maxY + Self.padding, view.height))
        if frame.size != size { setFrameSize(size) }
        if old != tab {
            endRenaming(saving: true)
            let y = min(places[tab] ?? 0, max(size.height - view.height, 0))
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        if let nameField, !clips.contains(where: { $0.id == nameField.id }) { endRenaming(saving: false) }
        emptyLabel.isHidden = !clips.isEmpty || isMapping
        let labelSize = emptyLabel.intrinsicContentSize
        emptyLabel.frame = NSRect(x: Self.padding + 1, y: frame(of: 0).maxY - 6, width: min(ceil(labelSize.width) + 2, width), height: ceil(labelSize.height))
        showTiles()
    }

    /// Shows the tiles in sight, and asks for their pictures.
    private func showTiles() {
        let clips = clips
        let visible = scrollView.contentView.bounds
        let rowHeight = tileSize.height + Self.gap
        let first = max(Int((visible.minY - Self.top) / rowHeight), 0) * columns
        let last = min((Int((visible.maxY - Self.top) / rowHeight) + 1) * columns, placeCount)
        let shown = first..<max(first, last)
        for (index, tile) in tiles where !shown.contains(index) {
            tile.isHidden = true
            tile.reset()
            tiles[index] = nil
            clipOfTile[index] = nil
            spareTiles.append(tile)
        }
        for index in shown {
            let tile = tiles[index] ?? makeTile()
            tiles[index] = tile
            let clip = clips.indices.contains(index) ? clips[index] : nil
            if clipOfTile[index] != clip?.id {
                tile.reset()
                clipOfTile[index] = clip?.id
            }
            connect(tile, index, clip)
            let frame = frame(of: index)
            if tile.frame != frame { tile.frame = frame }
            tile.isHidden = false
            tile.show(content(of: clip, at: index), picture: clip.flatMap(picture))
        }
        placeNameField()
        updateProgress()
        guard window?.isVisible ?? false else { return }
        model.pictures.want(shown.compactMap { clips.indices.contains($0) ? model.pictureKey(of: clips[$0]) : nil })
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

    private func content(of clip: Clip?, at index: Int) -> ClipTileView.Content {
        var content = ClipTileView.Content()
        if isMapping { content.mark = ClipMappingMark(.bank(index), in: model.midi.store) }
        guard let clip else {
            content.kind = isMapping ? .empty : .add
            if !isMapping { content.help = "Add Clips" }
            return content
        }
        // Neither is under the field.
        let isRenamed = nameField?.id == clip.id
        content.name = isRenamed ? "" : clip.title
        content.isSelected = model.selectedClip == clip.id && !isRenamed
        content.presence = model.presence(of: clip.id)
        content.state = model.state(of: clip)
        content.hasNoPicture = model.pictureKey(of: clip).map(model.pictures.hasFailed) ?? false
        content.tags = model.decks(with: clip.id).map {
            .init(text: MiniDeckNumbers.isMini($0) ? MiniDeckNumbers.badge(for: $0) : "\($0)", isOnMaster: model.decksOnMaster.contains($0))
        }
        if clip.isWeb { content.tags.append(.init(text: "WEB", isQuiet: true)) }
        if case .failed(let reason) = content.state { content.help = reason } else { content.help = clip.title }
        return content
    }

    /// The lines under the clips that are open. Often, so nothing else is looked at.
    func updateProgress() {
        for (index, tile) in tiles {
            guard let clip = clipOfTile[index] else { continue }
            let decks = model.decks(with: clip)
            tile.progress = (decks.first(where: model.decksOnMaster.contains) ?? decks.first).flatMap(model.progress)
        }
    }

    // MARK: What the tiles do

    private func connect(_ tile: ClipTileView, _ index: Int, _ clip: Clip?) {
        tile.onPress = { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
            if self.isMapping {
                self.model.midi.selectClipForMapping(.bank(index))
            } else if let clip {
                self.model.press(clip.id)
            } else if let menu = self.makeMenu(nil, nil) {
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
            if self.isMapping { return self.makePlaceMenu(.bank(index)) }
            if let clip { self.model.select(clip.id) }
            return self.makeMenu(clip?.id, clip.flatMap { self.hoveredFrame(of: $0)?.time })
        }
    }

    /// A press beside the tiles.
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        model.select(nil)
        if event.opensContextMenu { rightMouseDown(with: event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !isMapping, let menu = makeMenu(nil, nil) else { return }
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
            model.pictures.wantStrip(of: nil)
            if let clip, hover != nil, let key = model.stripKey(of: clip) {
                let start = DispatchWorkItem { [weak self] in
                    guard let self, self.hover?.clip == clip.id else { return }
                    self.model.pictures.wantStrip(of: key)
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
        guard let id, let index = clipOfTile.first(where: { $0.value == id })?.key, let tile = tiles[index], clips.indices.contains(index) else { return }
        tile.show(tile.content, picture: picture(of: clips[index]))
    }

    private func hoveredFrame(of clip: Clip) -> ClipPictures.Frame? {
        guard let hover, hover.clip == clip.id, let key = model.stripKey(of: clip) else { return nil }
        return model.pictures.stripFrame(of: key, at: hover.position)
    }

    // MARK: Keys and the Edit menu

    private var selectedClip: UUID? { model.selectedClip.flatMap { id in clips.contains { $0.id == id } ? id : nil } }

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
        model.copy(selectedClip)
        model.library.remove(selectedClip)
    }

    @objc func copy(_ sender: Any?) {
        if let selectedClip { model.copy(selectedClip) }
    }

    @objc func paste(_ sender: Any?) { model.paste(to: model.library.selectedID) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(cut(_:)), #selector(copy(_:)): return selectedClip != nil
        case #selector(paste(_:)): return model.canPaste()
        default: return true
        }
    }

    // MARK: Renaming

    func beginRenaming(_ id: UUID) {
        endRenaming(saving: true)
        guard let clip = clips.first(where: { $0.id == id }) else { return }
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
        guard let nameField, let index = clips.firstIndex(where: { $0.id == nameField.id }) else { return }
        let frame = frame(of: index)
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
        beginDraggingSession(with: [item], event: event, source: self)
    }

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

    /// The place before which something dropped at a point goes, and the row it is seen in.
    func insertion(at point: NSPoint) -> (index: Int, line: NSRect) {
        let count = clips.count
        let row = min(max(Int((point.y - Self.top) / (tileSize.height + Self.gap)), 0), count / columns)
        let column = min(max(Int(((point.x - Self.padding) / (tileSize.width + Self.gap)).rounded()), 0), columns)
        let index = min(row * columns + column, count)
        let isAtRowEnd = index > row * columns && index % columns == 0
        let tile = frame(of: isAtRowEnd ? index - 1 : index)
        let x = isAtRowEnd ? tile.maxX + Self.gap / 2 : tile.minX - Self.gap / 2
        return (index, NSRect(x: x - 1.5, y: tile.minY, width: 3, height: tile.height - ClipTileView.nameHeight))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = Self.operation(for: sender, in: model)
        guard operation != [] else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        scroll(toward: point)
        insertLine.frame = insertion(at: point).line
        insertLine.isHidden = false
        return operation
    }

    /// Near the top or bottom the list goes on.
    private func scroll(toward point: NSPoint) {
        let visible = scrollView.contentView.bounds
        let edge: CGFloat = 22
        let by: CGFloat = point.y < visible.minY + edge ? -8 : point.y > visible.maxY - edge ? 8 : 0
        let y = min(max(visible.minY + by, 0), max(frame.height - visible.height, 0))
        guard by != 0, y != visible.minY else { return }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { insertLine.isHidden = true }
    override func draggingEnded(_ sender: NSDraggingInfo) { insertLine.isHidden = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        insertLine.isHidden = true
        let index = insertion(at: convert(sender.draggingLocation, from: nil)).index
        let clips = clips
        return model.paste(sender.draggingPasteboard, moving: Self.operation(for: sender, in: model) == .move,
                           to: model.library.selectedID, before: clips.indices.contains(index) ? clips[index].id : nil)
    }
}
