import AppKit
import Combine

@MainActor
final class EffectsWindowController: NSWindowController {
    let model: EffectsViewModel
    private var subscription: AnyCancellable?
    /// Narrow enough to sit beside a deck; each effect still fits on one line.
    static let minimumContentSize = NSSize(width: 400, height: 200)

    init(engine: FXMappingEngine) {
        model = EffectsViewModel(engine: engine)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 580),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        // The tabs sit beside the traffic lights, as the Playlist's toolbar does. The title stays
        // set, hidden, for the Window menu.
        window.title = "Effects"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // The green button zooms: full screen would hide the traffic lights the tabs leave room for.
        window.collectionBehavior.insert(.fullScreenNone)
        window.appearance = NSAppearance(named: .darkAqua)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentMinSize = Self.minimumContentSize
        window.contentView = EffectsWindowView(model: model)
        window.center()
        subscription = PlaylistViewModel.shared.$activeDecks.sink { [weak self] decks in
            self?.model.updateDecks(decks)
        }
        // Input mapping belongs to the window: closing it ends mapping mode.
        closeSubscription = NotificationCenter.default
            .publisher(for: NSWindow.willCloseNotification, object: window)
            .sink { [weak engine] _ in
                guard let midi = engine?.midi, midi.isMappingMode else { return }
                midi.cancelMapping()
            }
        deminiaturizeSubscription = NotificationCenter.default
            .publisher(for: NSWindow.didDeminiaturizeNotification, object: window)
            .sink { [weak window] _ in (window?.contentView as? EffectsWindowView)?.showChainValuesIfPending() }
    }

    private var closeSubscription: AnyCancellable?
    private var deminiaturizeSubscription: AnyCancellable?

    required init?(coder: NSCoder) { fatalError() }

    func show(for deck: Int?) {
        model.select(deck.map(EffectsViewModel.Target.deck) ?? .master)
        // Mapped values that arrived while the window was hidden.
        (window?.contentView as? EffectsWindowView)?.showChainValues()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }
}

private final class FXList: NSView {
    override var isFlipped: Bool { true }
    var dropY: CGFloat? { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        guard let dropY else { return }
        NSColor.systemCyan.setFill()
        NSRect(x: 6, y: dropY - 1, width: bounds.width - 12, height: 2).fill()
    }
}

/// The tabs' rounded ground, a segmented control's.
private final class FXTabGroup: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.white.withAlphaComponent(0.04).setFill()
        shape.fill()
        NSColor.white.withAlphaComponent(0.08).setStroke()
        shape.stroke()
    }
}

/// One deck's or Master's tab. A cyan dot marks a chain with an effect on.
final class FXTabButton: RoundedControlButton {
    let scope: FXScope
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }
    var hasEffects = false { didSet { if hasEffects != oldValue { refresh() } } }

    init(scope: FXScope) {
        self.scope = scope
        super.init(frame: .zero)
        cornerRadius = 4
        bordersInside = true
        borderWidth = 0
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hoverDidChange() { refresh() }

    private func refresh() {
        fillColor = isSelected ? .white.withAlphaComponent(0.13) : .white.withAlphaComponent(isHovering ? 0.06 : 0)
        let color: NSColor = .white.withAlphaComponent(isSelected ? 0.95 : 0.55)
        let text = NSMutableAttributedString()
        if hasEffects {
            text.append(NSAttributedString(string: "●", attributes: [
                .font: NSFont.systemFont(ofSize: 7), .foregroundColor: NSColor.systemCyan, .baselineOffset: 1.5,
            ]))
            text.append(NSAttributedString(string: "  ", attributes: [.font: NSFont.systemFont(ofSize: 5)]))
        }
        text.append(NSAttributedString(string: scope.title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: color,
        ]))
        attributedTitle = text
    }
}

final class EffectsWindowView: NSView, NSMenuDelegate {
    let model: EffectsViewModel
    private let tabGroup = FXTabGroup()
    private var tabs: [FXTabButton] = []
    let add = RoundedControlButton(frame: .zero)
    /// Input mapping is a borderless toolbar button in every window.
    let mapping = ToolbarControlButton(symbol: "link")
    /// The selected tab's preset, and the preset commands.
    let presets = NSPopUpButton.effects(pullsDown: true, font: .systemFont(ofSize: 11, weight: .medium))
    private let separator = NSView()
    private let scroll = NSScrollView()
    private let list = FXList()
    private let empty = NSTextField(labelWithString: "No effects")
    private(set) var picker: NSPopover?
    private(set) var rows: [FXRowView] = []
    private var subscriptions: Set<AnyCancellable> = []
    private var needsMappingRefresh = false
    /// Chains that mapped values changed since the window last showed them.
    private var publishedScopes = Set<FXScope>()
    private var isChainValuesScheduled = false
    /// Whether each tab showed its "has effects" dot.
    private var shownActive: [FXScope: Bool] = [:]
    override var isFlipped: Bool { true }

    init(model: EffectsViewModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 440, height: 560))
        wantsLayer = true
        layer?.backgroundColor = FXLook.background.cgColor
        add.bordersInside = true
        add.cornerRadius = 5
        let addTitle = NSMutableAttributedString(string: "+", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.systemCyan,
        ])
        addTitle.append(NSAttributedString(string: " Add", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.systemCyan,
        ]))
        add.attributedTitle = addTitle
        add.fillColor = .systemCyan.withAlphaComponent(0.10)
        add.borderColor = .systemCyan.withAlphaComponent(0.35)
        add.toolTip = "Add an effect"
        add.onPress = { [weak self] in self?.showPicker() }
        presets.effectsCell?.radius = 6
        presets.menu?.delegate = self
        presets.menu?.autoenablesItems = false
        presets.isEnabled = model.engine.presets != nil
        let midi = model.engine.midi
        mapping.activeColor = .systemOrange
        mapping.toolTip = "Map MIDI, OSC and keys to effect controls"
        mapping.onPress = { [weak midi] in midi?.toggleMappingMode() }
        midi.effectMappingChanges
            .sink { [weak self] in self?.setNeedsMappingRefresh() }
            .store(in: &subscriptions)
        model.engine.published
            .sink { [weak self] scope in self?.setNeedsChainValues(scope) }
            .store(in: &subscriptions)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        separator.wantsLayer = true
        separator.layer?.backgroundColor = FXLook.hairline.cgColor
        empty.textColor = .white.withAlphaComponent(0.4)
        empty.font = .systemFont(ofSize: 12, weight: .medium)
        empty.alignment = .center
        [tabGroup, presets, add, mapping, separator, scroll, empty].forEach { addSubview($0) }
        model.reload = { [weak self] in self?.reload() }
        model.updateMarkers = { [weak self] in self?.refreshTabs() }
        model.chainDidChange = { [weak self] in self?.refreshPresetTitle() }
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func reload() {
        tabs.forEach { $0.removeFromSuperview() }
        tabs = model.targets.map { target in
            let button = FXTabButton(scope: target)
            button.onPress = { [weak self] in
                self?.model.select(target)
                self?.list.scroll(.zero)
            }
            tabGroup.addSubview(button)
            return button
        }
        refreshTabs()
        rows.forEach { $0.removeFromSuperview() }
        var counts: [String: Int] = [:]
        rows = model.chain.effects.enumerated().map { index, effect in
            let number = counts[effect.kindID, default: 0] + 1
            counts[effect.kindID] = number
            let row = FXRowView(effect: effect, number: number, model: model)
            row.isStriped = index % 2 == 1
            let id = effect.id
            row.drag = { [weak self] event, final in self?.drag(id, event: event, final: final) }
            list.addSubview(row)
            row.showMapping()
            return row
        }
        empty.isHidden = !rows.isEmpty
        refreshPresetTitle()
        needsLayout = true
    }

    // MARK: - Mapped values and mapping mode

    private func setNeedsChainValues(_ scope: FXScope) {
        publishedScopes.insert(scope)
        guard !isChainValuesScheduled else { return }
        isChainValuesScheduled = true
        // On the next turn, after any window edit that flushed these values.
        // A hidden window catches up when it shows again.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isChainValuesScheduled = false
            if self.window?.isVisible == true { self.showChainValuesIfPending() }
        }
    }

    func showChainValuesIfPending() {
        if !publishedScopes.isEmpty { showChainValues() }
    }

    /// Brings the controls up to date with values set elsewhere. Setting a
    /// control's value sends nothing, so this never edits the chain.
    func showChainValues() {
        let scopes = publishedScopes
        publishedScopes.removeAll()
        if scopes.isEmpty || scopes.contains(model.selection) {
            let effects = model.chain.effects
            if effects.count == rows.count, zip(effects, rows).allSatisfy({ $0.id == $1.id }) {
                for (effect, row) in zip(effects, rows) { row.show(effect) }
                refreshPresetTitle()
            } else {
                reload()
            }
        }
        if model.targets.contains(where: { shownActive[$0] != !model.chain(for: $0).steps.isEmpty }) {
            refreshTabs()
        }
    }

    /// `@Published` sends before the value is stored, so the redraw reads it on the next turn.
    private func setNeedsMappingRefresh() {
        guard !needsMappingRefresh else { return }
        needsMappingRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsMappingRefresh else { return }
            self.refreshMapping()
        }
    }

    func refreshMapping() {
        needsMappingRefresh = false
        mapping.isActive = model.engine.midi.isMappingMode
        rows.forEach { $0.showMapping() }
        refreshPresetTitle()
    }

    // MARK: - Presets

    /// What waits for input in mapping mode: loading this tab's preset.
    private var pendingPreset: FXPreset? {
        let midi = model.engine.midi
        guard midi.isMappingMode, let pending = midi.pendingPreset, pending.scope == model.selection else { return nil }
        return model.engine.presets?.preset(id: pending.id)
    }

    /// A pull-down shows its first item as its title.
    func refreshPresetTitle() {
        let title: String
        let help: String
        let pending = pendingPreset
        if let pending {
            title = "Waiting: \(pending.name)"
            help = "Press a MIDI button, OSC control, or keyboard key to load “\(pending.name)” on \(model.selection.title)..."
        } else {
            title = model.presetTitle
            help = model.engine.midi.isMappingMode
                ? "Choose a preset to assign an input that loads it on \(model.selection.title)"
                : "Load, save and manage effect chain presets"
        }
        if presets.numberOfItems == 0 { presets.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: "")) }
        if presets.itemTitle(at: 0) != title {
            presets.item(at: 0)?.title = title
            presets.needsDisplay = true
        }
        presets.effectsCell?.titleColor = pending != nil ? .systemOrange : .white.withAlphaComponent(0.88)
        if presets.toolTip != help { presets.toolTip = help }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshPresetTitle()
        while menu.numberOfItems > 1 { menu.removeItem(at: 1) }
        guard let library = model.engine.presets else { return }
        let midi = model.engine.midi
        let current = model.currentPreset
        for preset in library.presets {
            let item = NSMenuItem(title: preset.name, action: #selector(choosePreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.id
            item.state = preset.id == current?.id ? .on : .off
            if midi.isMappingMode {
                let maps = midi.store.mappings(for: FXPresetTarget(scope: model.selection, id: preset.id))
                if !maps.isEmpty { item.subtitle = maps.map(\.displayString).joined(separator: " / ") }
            }
            menu.addItem(item)
        }
        for newer in library.newerPresets {
            let item = NSMenuItem(title: "\(newer.name) (newer version)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.toolTip = "Saved by a later version of VJDeck. It is kept unchanged."
            menu.addItem(item)
        }
        if menu.numberOfItems > 1 { menu.addItem(.separator()) }
        let name = current.map { "“\($0.name)”" }
        menu.addItem(presetCommand("Save as New Preset…", #selector(saveNewPreset(_:)), enabled: true))
        menu.addItem(presetCommand(name.map { "Overwrite \($0)" } ?? "Overwrite Preset",
                                   #selector(overwritePreset(_:)), enabled: current != nil))
        menu.addItem(presetCommand(name.map { "Rename \($0)…" } ?? "Rename Preset…",
                                   #selector(renamePreset(_:)), enabled: current != nil))
        menu.addItem(presetCommand(name.map { "Delete \($0)…" } ?? "Delete Preset…",
                                   #selector(deletePreset(_:)), enabled: current != nil))
    }

    private func presetCommand(_ title: String, _ action: Selector, enabled: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        return item
    }

    /// Loads the preset, or in mapping mode waits for the input that will load it.
    @objc func choosePreset(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        let midi = model.engine.midi
        if midi.isMappingMode {
            midi.selectPresetForMapping(FXPresetTarget(scope: model.selection, id: id))
            refreshPresetTitle()
        } else {
            model.loadPreset(id)
        }
    }

    @objc private func saveNewPreset(_ sender: Any?) {
        guard let window, let library = model.engine.presets else { return }
        let sheet = FXPresetNameSheet(title: "Save \(model.selection.title)’s Effects as a New Preset", confirm: "Save",
                                      name: "", problem: { library.problem(with: $0) })
        sheet.begin(in: window) { [weak self] name in
            guard let self else { return }
            do { try self.model.savePreset(named: name) } catch { NSSound.beep() }
            self.refreshPresetTitle()
        }
    }

    @objc private func overwritePreset(_ sender: Any?) {
        guard let window, let preset = model.currentPreset else { return }
        let scope = model.selection
        let alert = NSAlert()
        alert.messageText = "Overwrite “\(preset.name)”?"
        alert.informativeText = "The preset will hold \(scope.title)’s current effects."
        alert.addButton(withTitle: "Overwrite")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, self.model.selection == scope else { return }
            self.model.overwriteCurrentPreset()
            self.refreshPresetTitle()
        }
    }

    @objc private func renamePreset(_ sender: Any?) {
        guard let window, let library = model.engine.presets, let preset = model.currentPreset else { return }
        let sheet = FXPresetNameSheet(title: "Rename “\(preset.name)”", confirm: "Rename", name: preset.name,
                                      problem: { library.problem(with: $0, renaming: preset.id) })
        sheet.begin(in: window) { [weak self] name in
            guard let self else { return }
            do { try self.model.engine.renamePreset(preset.id, to: name) } catch { NSSound.beep() }
            self.refreshPresetTitle()
            self.refreshMapping()
        }
    }

    @objc private func deletePreset(_ sender: Any?) {
        guard let window, let preset = model.currentPreset else { return }
        let inputs = MIDIMappingStore.effects.presetMappingCount(preset.id)
        let alert = NSAlert()
        alert.messageText = "Delete “\(preset.name)”?"
        alert.informativeText = inputs == 0
            ? "This cannot be undone."
            : "\(inputs == 1 ? "1 input that loads it" : "\(inputs) inputs that load it") will be removed too. This cannot be undone."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.model.engine.deletePreset(preset.id)
            self.refreshPresetTitle()
        }
    }

    private func refreshTabs() {
        for (target, button) in zip(model.targets, tabs) {
            let active = !model.chain(for: target).steps.isEmpty
            shownActive[target] = active
            button.isSelected = target == model.selection
            button.hasEffects = active
        }
    }

    /// Leading space the traffic lights take, as in the Playlist window.
    static let trafficLightInset: CGFloat = 78
    /// The tabs' width when the window has room: the same for each, so a dot coming or going moves nothing.
    static let tabWidth: CGFloat = 72

    /// The title bar the content runs under: the tabs center on the traffic lights in it.
    private var titlebarHeight: CGFloat {
        guard let window, window.styleMask.contains(.fullSizeContentView) else { return 32 }
        return max(24, window.frame.height - window.contentLayoutRect.height)
    }

    /// Whether a click lands in the header, the two rows above the list.
    func isInHeader(_ point: NSPoint) -> Bool { point.y < scroll.frame.minY }

    /// The title bar takes the first click on an inactive window, so the rest of the header
    /// does too: coming from another app, a drag there moves the window at once instead of
    /// only bringing it forward.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return isInHeader(convert(event.locationInWindow, from: nil))
    }

    /// Where a drag in the header started: the mouse and the window's origin, in screen points.
    private var headerDrag: (mouse: NSPoint, origin: NSPoint)?

    /// The header's free space, in both rows, moves the window as a title bar does, and a
    /// double-click there runs the system's title-bar action. Controls take their own clicks;
    /// the tab group's edge passes its clicks up to here. The view moves the window itself:
    /// below the title bar, `performDrag(with:)` ends without moving it ("Window move
    /// completed without beginning").
    override func mouseDown(with event: NSEvent) {
        headerDrag = nil
        guard let window, isInHeader(convert(event.locationInWindow, from: nil)) else {
            return super.mouseDown(with: event)
        }
        guard event.clickCount == 2 else {
            headerDrag = (window.convertPoint(toScreen: event.locationInWindow), window.frame.origin)
            return
        }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let drag = headerDrag else { return super.mouseDragged(with: event) }
        let mouse = window.convertPoint(toScreen: event.locationInWindow)
        let origin = NSPoint(x: drag.origin.x + mouse.x - drag.mouse.x, y: drag.origin.y + mouse.y - drag.mouse.y)
        // Keeps the top below the menu bar of the screen under the mouse, as a title-bar drag
        // does; the window's own screen would stop it at a display arranged above.
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? window.screen
        window.setFrameOrigin(window.constrainFrameRect(NSRect(origin: origin, size: window.frame.size),
                                                        to: screen).origin)
    }

    override func mouseUp(with event: NSEvent) {
        guard headerDrag != nil else { return super.mouseUp(with: event) }
        headerDrag = nil
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let padding = FXLook.padding
        // The tabs, then the preset pull-down with Add and input mapping, then the list.
        let gap: CGFloat = 2
        let count = CGFloat(max(1, tabs.count))
        let room = width - Self.trafficLightInset - padding - 4 - gap * (count - 1)
        let tabWidth = floor(min(Self.tabWidth, room / count))
        tabGroup.frame = NSRect(x: Self.trafficLightInset, y: round((titlebarHeight - 24) / 2),
                                width: 4 + tabWidth * count + gap * (count - 1), height: 24)
        for (i, tab) in tabs.enumerated() {
            tab.frame = NSRect(x: 2 + CGFloat(i) * (tabWidth + gap), y: 2, width: tabWidth, height: 20)
        }
        let toolsY = tabGroup.frame.maxY + 6
        mapping.frame = NSRect(origin: NSPoint(x: width - padding - mapping.size.width + 2,
                                               y: toolsY + (24 - mapping.size.height) / 2), size: mapping.size)
        add.frame = NSRect(x: mapping.frame.minX - 4 - 58, y: toolsY, width: 58, height: 24)
        presets.frame = NSRect(x: padding, y: toolsY, width: min(220, add.frame.minX - 12 - padding), height: 24)
        let top = toolsY + 24 + 6
        separator.frame = NSRect(x: 0, y: top - 1, width: width, height: 1)
        scroll.frame = NSRect(x: 0, y: top, width: width, height: bounds.height - top)
        empty.frame = NSRect(x: 0, y: scroll.frame.midY - 10, width: width, height: 20)
        var y: CGFloat = 0
        for row in rows {
            row.frame = NSRect(x: 0, y: y, width: scroll.contentSize.width, height: row.height)
            y += row.height
        }
        list.setFrameSize(NSSize(width: scroll.contentSize.width, height: max(scroll.contentSize.height, y + 8)))
    }

    private func drag(_ id: UUID, event: NSEvent, final: Bool) {
        list.autoscroll(with: event)
        let y = list.convert(event.locationInWindow, from: nil).y
        let gap = rows.firstIndex { y < $0.frame.midY } ?? rows.count
        if final {
            list.dropY = nil
            model.move(id, to: gap)
        } else {
            list.dropY = gap == 0 ? 1 : rows[gap - 1].frame.maxY
        }
    }

    private func showPicker() {
        let panel = NSPopover()
        panel.behavior = .transient
        panel.contentViewController = FXPicker { [weak self] definition in
            guard let self else { return }
            self.picker?.close()
            self.model.add(definition)
            self.layoutSubtreeIfNeeded()
            if let row = self.rows.last { row.scrollToVisible(row.bounds) }
        }
        picker = panel
        panel.show(relativeTo: add.bounds, of: add, preferredEdge: .maxY)
    }
}

/// A searchable add menu. Keep focus in the search field as the list changes.
private final class FXPicker: NSViewController, NSSearchFieldDelegate {
    private let search = NSSearchField()
    private let scroll = NSScrollView()
    private let list = FXList()
    private let choose: (FXDefinition) -> Void
    private var firstMatch: FXDefinition?

    init(choose: @escaping (FXDefinition) -> Void) {
        self.choose = choose
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 232, height: 300))
        search.placeholderString = "Search effects"
        search.controlSize = .small
        search.font = .systemFont(ofSize: 11)
        search.delegate = self
        search.frame = NSRect(x: 8, y: 270, width: 216, height: 22)
        view.addSubview(search)
        scroll.frame = NSRect(x: 0, y: 6, width: 232, height: 258)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = list
        view.addSubview(scroll)
        filter()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(search)
    }

    func controlTextDidChange(_ obj: Notification) { filter() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.insertNewline(_:)), let firstMatch else { return false }
        choose(firstMatch)
        return true
    }

    private func filter() {
        firstMatch = nil
        list.subviews.forEach { $0.removeFromSuperview() }
        let query = search.stringValue.trimmingCharacters(in: .whitespaces)
        var y: CGFloat = 0
        func header(_ title: String) {
            let label = NSTextField(labelWithString: "")
            label.attributedStringValue = NSAttributedString(string: title.uppercased(), attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.4),
                .kern: 1,
            ])
            label.frame = NSRect(x: 12, y: y + 8, width: 208, height: 14)
            list.addSubview(label)
            y += 24
        }
        for category in FXDefinition.Category.allCases {
            let matches = FXDefinition.all.filter {
                $0.category == category && (query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query))
            }
            guard !matches.isEmpty else { continue }
            header(category.rawValue)
            for definition in matches {
                if firstMatch == nil { firstMatch = definition }
                let button = ToolbarControlButton(symbol: "plus")
                button.setText("  " + definition.displayName, font: .systemFont(ofSize: 12))
                button.alignment = .left
                button.cornerRadius = 4
                button.frame = NSRect(x: 6, y: y, width: 212, height: 22)
                button.onPress = { [weak self] in self?.choose(definition) }
                list.addSubview(button)
                y += 22
            }
        }
        if firstMatch == nil { header("No matching effects") }
        list.setFrameSize(NSSize(width: scroll.contentSize.width, height: max(y, scroll.contentSize.height)))
        list.scroll(.zero)
    }
}
