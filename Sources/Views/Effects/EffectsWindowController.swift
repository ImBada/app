import AppKit
import Combine

@MainActor
final class EffectsWindowController: NSWindowController {
    let model: EffectsViewModel
    private var subscription: AnyCancellable?

    init(engine: FXMappingEngine) {
        model = EffectsViewModel(engine: engine)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 548),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = "Effects"
        window.appearance = NSAppearance(named: .darkAqua)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentMinSize = NSSize(width: 538, height: 250)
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
        NSRect(x: 12, y: dropY - 1, width: bounds.width - 24, height: 2).fill()
    }
}

final class EffectsWindowView: NSView, NSMenuDelegate {
    let model: EffectsViewModel
    private var tabs: [RoundedControlButton] = []
    let add = RoundedControlButton(frame: .zero)
    /// Input mapping is a borderless toolbar button in every window.
    let mapping = ToolbarControlButton(symbol: "link")
    /// The selected tab's preset, and the preset commands.
    let presets = NSPopUpButton(frame: .zero, pullsDown: true)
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
        super.init(frame: NSRect(x: 0, y: 0, width: 620, height: 548))
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.075, green: 0.075, blue: 0.095, alpha: 1).cgColor
        add.bordersInside = true
        add.cornerRadius = 2
        add.setText("＋  Add Effect", font: .systemFont(ofSize: 12, weight: .semibold), color: .systemCyan)
        add.fillColor = .systemCyan.withAlphaComponent(0.10)
        add.borderColor = .systemCyan.withAlphaComponent(0.35)
        add.onPress = { [weak self] in self?.showPicker() }
        presets.controlSize = .small
        presets.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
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
        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 13, weight: .medium)
        empty.alignment = .center
        [add, presets, mapping, scroll, empty].forEach { addSubview($0) }
        model.reload = { [weak self] in self?.reload() }
        model.updateMarkers = { [weak self] in self?.refreshTabs() }
        model.chainDidChange = { [weak self] in self?.refreshPresetTitle() }
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func reload() {
        tabs.forEach { $0.removeFromSuperview() }
        tabs = model.targets.map { target in
            let button = RoundedControlButton(frame: .zero)
            button.cornerRadius = 0
            button.bordersInside = true
            button.borderWidth = 0
            button.onPress = { [weak self] in
                self?.model.select(target)
                self?.list.scroll(.zero)
            }
            addSubview(button)
            return button
        }
        refreshTabs()
        rows.forEach { $0.removeFromSuperview() }
        var counts: [String: Int] = [:]
        rows = model.chain.effects.map { effect in
            let number = counts[effect.kindID, default: 0] + 1
            counts[effect.kindID] = number
            let row = FXRowView(effect: effect, number: number, model: model)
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
        if let pending = pendingPreset {
            title = "Waiting: \(pending.name)"
            help = "Press a MIDI button, OSC control, or keyboard key to load “\(pending.name)” on \(model.selection.title)..."
        } else {
            title = model.presetTitle
            help = model.engine.midi.isMappingMode
                ? "Choose a preset to assign an input that loads it on \(model.selection.title)"
                : "Load, save and manage effect chain presets"
        }
        if presets.numberOfItems == 0 { presets.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: "")) }
        if presets.itemTitle(at: 0) != title { presets.item(at: 0)?.title = title }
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
            let selected = target == model.selection
            let active = !model.chain(for: target).steps.isEmpty
            shownActive[target] = active
            button.setText((active ? "●  " : "") + target.title, font: .systemFont(ofSize: 12, weight: .semibold),
                           color: selected || active ? .systemCyan : .secondaryLabelColor)
            button.fillColor = selected ? .systemCyan.withAlphaComponent(0.13) : .white.withAlphaComponent(0.045)
        }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let tabWidth = width / CGFloat(tabs.count)
        for (i, tab) in tabs.enumerated() {
            tab.frame = NSRect(x: round(CGFloat(i) * tabWidth), y: 0, width: tabWidth - 1, height: 36)
        }
        add.frame = NSRect(x: 12, y: 48, width: 111, height: 27)
        presets.frame = NSRect(x: width - 177, y: 50, width: 126, height: 23)
        mapping.frame = NSRect(origin: NSPoint(x: width - 12 - mapping.size.width, y: 48), size: mapping.size)
        scroll.frame = NSRect(x: 0, y: 83, width: width, height: bounds.height - 83)
        empty.frame = NSRect(x: 0, y: scroll.frame.midY - 10, width: width, height: 20)
        var y: CGFloat = 4
        for row in rows {
            row.frame = NSRect(x: 12, y: y, width: scroll.contentSize.width - 24, height: row.height)
            y += row.height + 7
        }
        list.setFrameSize(NSSize(width: scroll.contentSize.width, height: max(scroll.contentSize.height, y + 5)))
    }

    private func drag(_ id: UUID, event: NSEvent, final: Bool) {
        list.autoscroll(with: event)
        let y = list.convert(event.locationInWindow, from: nil).y
        let gap = rows.firstIndex { y < $0.frame.midY } ?? rows.count
        if final {
            list.dropY = nil
            model.move(id, to: gap)
        } else {
            list.dropY = gap == 0 ? 1 : rows[gap - 1].frame.maxY + 3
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
        view = NSView(frame: NSRect(x: 0, y: 0, width: 256, height: 280))
        search.placeholderString = "Search effects"
        search.delegate = self
        search.frame = NSRect(x: 10, y: 244, width: 236, height: 24)
        view.addSubview(search)
        scroll.frame = NSRect(x: 0, y: 8, width: 256, height: 226)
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
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = .secondaryLabelColor
            label.frame = NSRect(x: 14, y: y + 10, width: 225, height: 16)
            list.addSubview(label)
            y += 28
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
                button.setText("  " + definition.displayName, font: .systemFont(ofSize: 13))
                button.alignment = .left
                button.cornerRadius = 2
                button.frame = NSRect(x: 8, y: y, width: 225, height: 27)
                button.onPress = { [weak self] in self?.choose(definition) }
                list.addSubview(button)
                y += 28
            }
        }
        if firstMatch == nil { header("No matching effects") }
        list.setFrameSize(NSSize(width: scroll.contentSize.width, height: max(y, scroll.contentSize.height)))
        list.scroll(.zero)
    }
}
