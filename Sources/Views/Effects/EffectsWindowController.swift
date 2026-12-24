import AppKit
import Combine

@MainActor
final class EffectsWindowController: NSWindowController, RestorableWindowController {
    nonisolated static let stateKey = "effectsWindowState"
    nonisolated static let windowTitle = "Effects"
    /// The selected tab (`FXScope.path`), saved with the window while it is open.
    nonisolated static let tabKey = "effectsWindowTab"
    let model: EffectsViewModel
    private var subscription: AnyCancellable?
    private lazy var stateRecorder = WindowStateRecorder(
        matching: { [weak self] in $0 === self?.window },
        save: { [weak self] in self?.saveState() }
    )
    /// Narrow enough to sit beside a deck; each effect still fits on one line.
    static let minimumContentSize = NSSize(width: 412, height: 200)

    init(engine: FXMappingEngine) {
        model = EffectsViewModel(engine: engine)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 580),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        // The view draws the title beside the traffic lights, as the Layers window does. This one
        // stays set, hidden, for the Window menu.
        window.title = Self.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(window)
        WindowChrome.hideZoomButton(window)
        window.appearance = NSAppearance(named: .darkAqua)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentMinSize = Self.minimumContentSize
        window.contentView = EffectsWindowView(model: model)
        window.center()
        subscription = MiniDeckRegistry.decksAndMiniDecks().sink { [weak self] decks in
            self?.model.updateDecks(decks)
        }
        // Input mapping belongs to the window: closing it ends mapping mode.
        closeSubscription = NotificationCenter.default
            .publisher(for: NSWindow.willCloseNotification, object: window)
            .sink { [weak engine, weak model] _ in
                // So does automation mode.
                model?.setAutomating(false)
                guard let midi = engine?.midi, midi.isMappingMode else { return }
                midi.cancelMapping()
            }
        model.selectionDidChange = { [weak self] in self?.stateRecorder.setNeedsSave() }
        deminiaturizeSubscription = NotificationCenter.default
            .publisher(for: NSWindow.didDeminiaturizeNotification, object: window)
            .sink { [weak window] _ in (window?.contentView as? EffectsWindowView)?.showWaiting() }
    }

    private var closeSubscription: AnyCancellable?
    private var deminiaturizeSubscription: AnyCancellable?

    required init?(coder: NSCoder) { fatalError() }

    func show(for deck: Int?) {
        model.select(deck.map(EffectsViewModel.Target.deck) ?? .master)
        present()
    }

    /// Preset files opened from Finder: the window comes up on the tab it had to import them.
    func importPresets(_ urls: [URL]) {
        present()
        NSApp.activate()
        (window?.contentView as? EffectsWindowView)?.importPresets(urls)
    }

    private func present() {
        // Mapped values that arrived while the window was hidden.
        (window?.contentView as? EffectsWindowView)?.showChainValues()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        stateRecorder.setNeedsSave()
    }

    /// Reopened at launch on its saved tab, in front without becoming key: keys keep going to the
    /// window launch made key. Decks and mini decks are back by then; when the saved tab's deck is
    /// not, the window opens on Master.
    func restoreWindow(at frame: NSRect?) {
        restoreWindow(at: frame, tab: UserDefaults.standard.string(forKey: Self.tabKey))
    }

    private func restoreWindow(at frame: NSRect?, tab path: String?) {
        guard let window else { return }
        if let frame {
            window.setFrame(frame, display: false)
        } else if !window.isVisible {
            // A window closed this session keeps its last place; without a frame it opens at its
            // usual place, as on a launch.
            window.center()
        }
        if let path, let tab = FXScope(path: path) {
            model.select(tab)
        }
        (window.contentView as? EffectsWindowView)?.showChainValues()
        window.orderFront(nil)
        stateRecorder.setNeedsSave()
    }

    /// A layout preset's Effects window: open at `frame` on tab `path` (`FXScope.path`), as at
    /// launch, or closed when `frame` is nil (`applyLayout(frame:)`).
    func applyLayout(frame: NSRect?, tab path: String?) {
        guard let frame else {
            applyLayout(frame: nil)
            return
        }
        if openWindow == nil {
            restoreWindow(at: SavedWindowFrame.isOnScreen(frame) ? frame : nil, tab: path)
            return
        }
        applyLayout(frame: frame)
        if let path, let tab = FXScope(path: path) {
            model.select(tab)
        }
    }

    var openWindow: NSWindow? { window.flatMap { $0.isVisible || $0.isMiniaturized ? $0 : nil } }

    /// Whether the window is open, where, and on which tab: saved at quit and whenever one of them
    /// changes (`stateRecorder`).
    func saveState() {
        guard let window, window.isVisible || window.isMiniaturized else {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
            UserDefaults.standard.removeObject(forKey: Self.tabKey)
            return
        }
        SavedWindowFrame.store(window.frame, forKey: Self.stateKey)
        UserDefaults.standard.set(model.selection.path, forKey: Self.tabKey)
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
    /// Its edge passes presses up to the header, which moves the window from the first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.white.withAlphaComponent(0.04).setFill()
        shape.fill()
        NSColor.white.withAlphaComponent(0.08).setStroke()
        shape.stroke()
    }
}

/// One deck's, mini deck's or Master's tab. A cyan dot marks a chain with an effect on, or a
/// cyan title when the tabs are too narrow for the dot (`isShort`).
final class FXTabButton: RoundedControlButton {
    let scope: FXScope
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }
    var hasEffects = false { didSet { if hasEffects != oldValue { refresh() } } }
    /// "D1", "M1" and "Mst" in place of "Deck 1", "Mini 1" and "Master", when the tabs are
    /// too narrow for those. With all thirteen tabs even "●  Mst" would not fit, so a short
    /// title turns cyan instead of taking the dot.
    var isShort = false { didSet { if isShort != oldValue { refresh() } } }

    private static let titleFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    static func shortTitle(_ scope: FXScope) -> String {
        switch scope {
        case .deck(let number): return MiniDeckNumbers.badge(for: number)
        case .master: return "Mst"
        }
    }

    /// The width a tab needs for its full title with the dot, so the titles stay full or short
    /// whether or not a dot shows.
    static func fullWidth(_ scope: FXScope) -> CGFloat {
        if let width = fullWidths[scope] { return width }
        let dot = NSAttributedString(string: "●", attributes: [.font: NSFont.systemFont(ofSize: 7)]).size().width
        let gap = NSAttributedString(string: "  ", attributes: [.font: NSFont.systemFont(ofSize: 5)]).size().width
        let title = NSAttributedString(string: scope.title, attributes: [.font: titleFont]).size().width
        let width = ceil(dot + gap + title) + 12
        fullWidths[scope] = width
        return width
    }
    private static var fullWidths: [FXScope: CGFloat] = [:]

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
        let color: NSColor = isShort && hasEffects ? .systemCyan : .white.withAlphaComponent(isSelected ? 0.95 : 0.55)
        let text = NSMutableAttributedString()
        if hasEffects && !isShort {
            text.append(NSAttributedString(string: "●", attributes: [
                .font: NSFont.systemFont(ofSize: 7), .foregroundColor: NSColor.systemCyan, .baselineOffset: 1.5,
            ]))
            text.append(NSAttributedString(string: "  ", attributes: [.font: NSFont.systemFont(ofSize: 5)]))
        }
        text.append(NSAttributedString(string: isShort ? Self.shortTitle(scope) : scope.title, attributes: [
            .font: Self.titleFont, .foregroundColor: color,
        ]))
        attributedTitle = text
        toolTip = isShort ? scope.title : nil
    }
}

final class EffectsWindowView: NSView, NSMenuDelegate {
    let model: EffectsViewModel
    /// The Layers window's header button size.
    private static let headerButtonSize = NSSize(width: 24, height: WindowChrome.headerControlHeight)
    let titleLabel = NSTextField(labelWithString: EffectsWindowController.windowTitle)
    private let headerSeparator = NSView()
    private let tabGroup = FXTabGroup()
    private var tabs: [FXTabButton] = []
    /// Add, automation and input mapping can't be mapped, so they are borderless toolbar buttons.
    let add = ToolbarControlButton(symbol: "plus", pointSize: 12, weight: .medium, size: EffectsWindowView.headerButtonSize)
    /// Automation mode (#130), just before input mapping, which stays last.
    let automate = ToolbarControlButton(symbol: "alternatingcurrent", pointSize: 12, weight: .medium,
                                        size: EffectsWindowView.headerButtonSize)
    /// Whose sound controls react to (#131), shown in automation mode.
    let audioSource: FXAudioSourceButton
    let mapping: InputMappingButton
    /// A control's automation settings, while open.
    private(set) var automationPopover: NSPopover?
    /// Whether it opened from a marker rather than a control's menu.
    private var automationPopoverOnMarker = false
    /// Moves the automated controls' dots while the window shows and any control moves.
    private var automationLink: CADisplayLink?
    private var occlusionObserver: NSObjectProtocol?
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
        mapping = InputMappingButton(midi: model.engine.midi, help: "Map MIDI, OSC and keys to effect controls",
                                     pointSize: 12, weight: .medium, size: Self.headerButtonSize)
        audioSource = FXAudioSourceButton(model: model)
        super.init(frame: NSRect(x: 0, y: 0, width: 440, height: 560))
        wantsLayer = true
        layer?.backgroundColor = FXLook.background.cgColor
        add.toolTip = "Add an effect"
        add.onPress = { [weak self] in self?.showPicker() }
        automate.toolTip = "Make effect controls move with the beat or the sound"
        automate.onPress = { [weak self] in
            guard let self else { return }
            self.model.setAutomating(!self.model.isAutomating)
        }
        presets.effectsCell?.radius = 6
        presets.menu?.delegate = self
        presets.menu?.autoenablesItems = false
        presets.isEnabled = model.engine.presets != nil
        let midi = model.engine.midi
        midi.effectMappingChanges
            .sink { [weak self] in self?.setNeedsMappingRefresh() }
            .store(in: &subscriptions)
        model.engine.published
            .sink { [weak self] scope in self?.setNeedsChainValues(scope) }
            .store(in: &subscriptions)
        model.engine.quantizer.changes
            .sink { [weak self] in self?.showWaiting() }
            .store(in: &subscriptions)
        // Input mapping mode and automation mode never show at once.
        midi.$store
            .map { $0.$isMappingMode }
            .switchToLatest()
            .removeDuplicates()
            .sink { [weak self] isMapping in if isMapping { self?.model.setAutomating(false) } }
            .store(in: &subscriptions)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.88)
        for line in [headerSeparator, separator] {
            line.wantsLayer = true
            line.layer?.backgroundColor = FXLook.hairline.cgColor
        }
        empty.textColor = .white.withAlphaComponent(0.4)
        empty.font = .systemFont(ofSize: 12, weight: .medium)
        empty.alignment = .center
        audioSource.isHidden = true
        [titleLabel, presets, audioSource, add, automate, mapping, headerSeparator, tabGroup, separator, scroll, empty].forEach { addSubview($0) }
        model.reload = { [weak self] in self?.reload() }
        model.automationModeDidChange = { [weak self] in self?.showAutomationMode() }
        model.audioDidChange = { [weak self] in self?.showAudioSource() }
        model.automationDidChange = { [weak self] in
            // Its own tab changed, whatever else a flush published first.
            guard let self else { return }
            self.publishedScopes.insert(self.model.selection)
            self.showChainValues()
        }
        model.openAutomation = { [weak self] id, control, anchor in self?.openAutomation(id, control, from: anchor) }
        model.updateMarkers = { [weak self] in self?.refreshTabs() }
        model.chainDidChange = { [weak self] in self?.refreshPresetTitle() }
        registerForDraggedTypes([.fileURL])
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
            row.showAutomationMode()
            return row
        }
        empty.isHidden = !rows.isEmpty
        audioSource.refreshSource()
        refreshPresetTitle()
        refreshAutomation()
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
                refreshAutomation()
            } else {
                reload()
            }
        }
        if model.targets.contains(where: { shownActive[$0] != !model.chain(for: $0).steps.isEmpty }) {
            refreshTabs()
        }
    }

    /// What waits for Quantize turns between what it is and what it will be (#243), and shows its
    /// change as soon as that is made. A hidden window catches up when it shows again.
    func showWaiting() {
        guard window?.isVisible == true else { return }
        showChainValuesIfPending()
        rows.forEach { $0.showWaiting() }
        refreshPresetTitle()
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
        let waiting = model.engine.waitingPreset(in: model.selection)
        if let pending {
            title = "Waiting: \(pending.name)"
            help = "Press a MIDI button, OSC control, or keyboard key to load “\(pending.name)” on \(model.selection.title)..."
        } else if let waiting {
            title = waiting.shows ? waiting.preset.name : model.presetTitle
            let bar = model.engine.quantizer.mode == .bar ? "bar" : "beat"
            help = "“\(waiting.preset.name)” loads on \(model.selection.title) at the next \(bar) · Choose it again to cancel"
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
        presets.effectsCell?.titleColor = pending != nil ? .systemOrange
            : waiting != nil ? .systemCyan : .white.withAlphaComponent(0.88)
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
                let maps = midi.store.mappings(for: .preset(FXPresetTarget(scope: model.selection, id: preset.id)))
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
        menu.addItem(.separator())
        menu.addItem(presetCommand("Import Presets…", #selector(showImportPanel(_:)), enabled: true))
        let export = NSMenuItem(title: "Export", action: nil, keyEquivalent: "")
        export.isEnabled = !library.presets.isEmpty
        if export.isEnabled {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for preset in library.presets {
                let item = presetCommand("\(preset.name)…", #selector(exportPreset(_:)), enabled: true)
                item.representedObject = preset.id
                submenu.addItem(item)
            }
            submenu.addItem(.separator())
            submenu.addItem(presetCommand("All Presets…", #selector(exportAllPresets(_:)), enabled: true))
            export.submenu = submenu
        }
        menu.addItem(export)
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

    /// Typing a name or a search must not reach a control or preset waiting
    /// for its input in mapping mode, which would learn or swallow the keys.
    private func stopWaitingForInput() {
        model.engine.midi.store.clearPendingTargets()
        refreshMapping()
    }

    @objc private func saveNewPreset(_ sender: Any?) {
        guard let window, let library = model.engine.presets else { return }
        stopWaitingForInput()
        let scope = model.selection
        let sheet = FXPresetNameSheet(title: "Save \(scope.title)’s Effects as a New Preset", confirm: "Save",
                                      name: "", problem: { library.problem(with: $0) })
        sheet.begin(in: window) { [weak self] name in
            guard let self else { return }
            do { if try !self.model.savePreset(named: name, from: scope) { NSSound.beep() } } catch { NSSound.beep() }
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
            guard let self, response == .alertFirstButtonReturn else { return }
            if !self.model.overwritePreset(preset.id, from: scope) { NSSound.beep() }
            self.refreshPresetTitle()
        }
    }

    @objc private func renamePreset(_ sender: Any?) {
        guard let window, let library = model.engine.presets, let preset = model.currentPreset else { return }
        stopWaitingForInput()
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

    // MARK: - Preset files

    @objc private func showImportPanel(_ sender: Any?) {
        guard let window else { return }
        stopWaitingForInput()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [FXPresetFile.type, .json]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose effect presets to import"
        panel.prompt = "Import"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            self?.importPresets(panel.urls)
        }
    }

    /// Adds the files' presets, then says what came in and what did not.
    func importPresets(_ urls: [URL]) {
        guard let library = model.engine.presets, !urls.isEmpty else { return }
        // Return or Space closing the report must not map a waiting control.
        stopWaitingForInput()
        FXPresetTransfer.importFiles(urls, into: library) { [weak self] report in
            self?.showImportReport(report)
        }
    }

    /// The alert after an import, kept for tests.
    private(set) var importAlert: NSAlert?

    private func showImportReport(_ report: FXPresetTransfer.ImportReport) {
        let alert = NSAlert()
        alert.messageText = report.title
        alert.informativeText = report.details
        alert.alertStyle = report.failures.isEmpty ? .informational : .warning
        importAlert = alert
        guard let window else { return }
        // A control picked while the files were read must not learn the key that closes this.
        stopWaitingForInput()
        alert.beginSheetModal(for: window) { [weak self] _ in
            if self?.importAlert === alert { self?.importAlert = nil }
        }
    }

    @objc private func exportPreset(_ item: NSMenuItem) {
        guard let window, let library = model.engine.presets,
              let id = item.representedObject as? UUID, let preset = library.preset(id: id) else { return }
        stopWaitingForInput()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [FXPresetFile.type]
        panel.nameFieldStringValue = FXPresetFile.fileName(for: preset.name)
        panel.message = "Export “\(preset.name)”"
        panel.prompt = "Export"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            FXPresetTransfer.export(id, from: library, to: url) { error in
                guard let error else { return }
                self?.showExportFailure("“\(preset.name)” could not be exported.", error.localizedDescription)
            }
        }
    }

    @objc private func exportAllPresets(_ sender: Any?) {
        guard let window, let library = model.engine.presets else { return }
        stopWaitingForInput()
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder for the presets. Each preset becomes a file of its own."
        panel.prompt = "Export"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let directory = panel.url else { return }
            FXPresetTransfer.exportAll(from: library, to: directory) { failed in
                guard !failed.isEmpty else { return }
                self?.showExportFailure(failed.count == 1 ? "1 preset could not be exported."
                                            : "\(failed.count) presets could not be exported.",
                                        failed.map { "“\($0)”" }.joined(separator: ", "))
            }
        }
    }

    private func showExportFailure(_ message: String, _ details: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = details
        alert.alertStyle = .warning
        stopWaitingForInput()
        alert.beginSheetModal(for: window)
    }

    // MARK: - Dropping preset files

    private var isDropTarget = false {
        didSet {
            guard isDropTarget != oldValue else { return }
            layer?.borderWidth = isDropTarget ? 2 : 0
            layer?.borderColor = NSColor.systemCyan.cgColor
        }
    }

    private func droppedPresetFiles(_ info: NSDraggingInfo) -> [URL] {
        guard model.engine.presets != nil else { return [] }
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                       options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return (urls ?? []).filter(FXPresetFile.isImportable)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isDropTarget = !droppedPresetFiles(sender).isEmpty
        return isDropTarget ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        isDropTarget ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDropTarget = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        isDropTarget = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDropTarget = false
        let urls = droppedPresetFiles(sender)
        guard !urls.isEmpty else { return false }
        importPresets(urls)
        return true
    }

    // MARK: - Automation

    private func showAutomationMode() {
        automate.isActive = model.isAutomating
        rows.forEach { $0.showAutomationMode() }
        // A marker it points at is going.
        if !model.isAutomating, automationPopoverOnMarker { automationPopover?.close() }
        audioSource.isHidden = !model.isAutomating
        showAudioSource()
        needsLayout = true
        updateAutomationLink()
    }

    private func showAudioSource() {
        audioSource.refreshSource()
        if !audioSource.isHidden { needsLayout = true }
    }

    /// Opens a control's automation settings beside `anchor`, its marker or the control.
    private func openAutomation(_ id: UUID, _ control: FXControl, from anchor: NSView) {
        guard let index = model.chain.effects.firstIndex(where: { $0.id == id }) else { return }
        let effect = model.chain.effects[index]
        let number = model.chain.effects[...index].count(where: { $0.kindID == effect.kindID })
        let target = FXMappingTarget(scope: model.selection, kindID: effect.kindID, number: number, control: control)
        automationPopover?.close()
        stopWaitingForInput()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.appearance = NSAppearance(named: .darkAqua)
        if let initial = effect.definition.defaultPattern(control) {
            // A pattern starts as it opens: the settings have no On of their own.
            model.setPattern(id, control) { $0 = $0 ?? initial }
            let content = FXPatternPopover(model: model, effect: id, control: control, target: target)
            content.removed = { [weak popover] in popover?.close() }
            popover.contentViewController = content
        } else if let choices = effect.definition.beatChoices(control) {
            popover.contentViewController = FXBeatSnapPopover(model: model, effect: id, control: control, target: target,
                                                              choices: choices)
        } else {
            popover.contentViewController = FXAutomationPopover(model: model, effect: id, control: control, target: target)
        }
        automationPopover = popover
        automationPopoverOnMarker = anchor is FXAutomationMarker
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        updateAutomationLink()
    }

    /// The settings shown now, if any.
    private var automationSettings: FXAutomationSettings? {
        guard let popover = automationPopover, popover.isShown else { return nil }
        return popover.contentViewController as? FXAutomationSettings
    }

    /// Brings the open popover and the moving dots up to date with the chain.
    private func refreshAutomation() {
        if let settings = automationSettings {
            // Its effect may be gone, or on another tab.
            if model.chain.effects.contains(where: { $0.id == settings.effectID }) {
                settings.refresh()
            } else {
                automationPopover?.close()
            }
        }
        updateAutomationLink()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        automationLink?.invalidate()
        automationLink = nil
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
        guard let window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAutomationLink() }
        }
        updateAutomationLink()
    }

    /// Runs only while the window shows a control that moves, settings that do, or the levels of
    /// automation mode.
    private func updateAutomationLink() {
        let runs = window?.occlusionState.contains(.visible) == true
            && (model.isAutomating || rows.contains(where: \.isAutomated) || automationSettings?.isLive == true)
        if runs, automationLink == nil {
            let link = displayLink(target: self, selector: #selector(automationLinkFired(_:)))
            link.add(to: .main, forMode: .common)
            automationLink = link
        }
        automationLink?.isPaused = !runs
    }

    @objc private func automationLinkFired(_ link: CADisplayLink) {
        // A followed deck is read at now (its place then is kept for Hold), carried on to the frame.
        let now = CACurrentMediaTime()
        let ahead = link.targetTimestamp - now
        let beats = BeatClock.shared.reading(at: now, ahead: ahead).beats
        let sound = model.sound(at: now, ahead: ahead)
        for row in rows where row.isAutomated { row.showMoving(atBeats: beats, sound: sound) }
        if model.isAutomating {
            audioSource.show(levels: [AudioBand.low, .mid, .high].map { sound?.level($0, fall: .medium) ?? 0 })
        }
        if let settings = automationSettings, settings.isLive {
            settings.showNow(beats: beats, sound: sound)
        } else if !model.isAutomating, !rows.contains(where: \.isAutomated) {
            // The settings of a control that does not move closed.
            updateAutomationLink()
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

    /// Whether a click lands in the header, the two rows above the list.
    func isInHeader(_ point: NSPoint) -> Bool { point.y < scroll.frame.minY }

    /// The title and the hairlines take no presses: the header beneath moves the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === titleLabel || hit === headerSeparator || hit === separator ? self : hit
    }

    /// The title bar takes the first click on an inactive window, so the rest of the header
    /// does too: coming from another app, a drag there moves the window at once instead of
    /// only bringing it forward.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return isInHeader(convert(event.locationInWindow, from: nil))
    }

    /// A Command-press moves the window without bringing it forward, as the title bar does.
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    private var headerDrag = WindowHeaderDrag()

    /// The header's free space, in both rows, moves the window as a title bar does, and a
    /// double-click there runs the system's title-bar action. Controls take their own clicks;
    /// the tab group's edge passes its clicks up to here.
    override func mouseDown(with event: NSEvent) {
        guard let window, isInHeader(convert(event.locationInWindow, from: nil)) else {
            headerDrag.cancel()
            return super.mouseDown(with: event)
        }
        headerDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, headerDrag.mouseDragged(with: event, in: window) else { return super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard headerDrag.mouseUp() else { return super.mouseUp(with: event) }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let padding = FXLook.padding
        // The title with the preset pull-down, Add, automation and input mapping, laid out as the
        // Layers window's header, then the tabs, then the list.
        let barMidY = WindowChrome.headerHeight / 2
        let titleSize = titleLabel.intrinsicContentSize
        titleLabel.frame = NSRect(x: WindowChrome.trafficLightInset,
                                  y: round(barMidY - titleSize.height / 2) - PlaylistWindowLayout.toolbarTitleRaise,
                                  width: ceil(titleSize.width) + 2, height: ceil(titleSize.height))
        mapping.frame = NSRect(origin: NSPoint(x: width - 6 - mapping.size.width,
                                               y: round(barMidY - mapping.size.height / 2)), size: mapping.size)
        automate.frame = NSRect(origin: NSPoint(x: mapping.frame.minX - ToolbarButtonLook.spacing - automate.size.width,
                                                y: mapping.frame.minY), size: automate.size)
        add.frame = NSRect(origin: NSPoint(x: automate.frame.minX - ToolbarButtonLook.spacing - add.size.width,
                                           y: mapping.frame.minY), size: add.size)
        let controlHeight = WindowChrome.headerControlHeight
        let controlY = round(barMidY - controlHeight / 2)
        let sourceWidth = audioSource.fittingWidth
        audioSource.frame = NSRect(x: add.frame.minX - ToolbarButtonLook.spacing - 2 - sourceWidth, y: controlY,
                                   width: sourceWidth, height: controlHeight)
        let toolsStart = audioSource.isHidden ? add.frame.minX : audioSource.frame.minX
        let presetsX = titleLabel.frame.maxX + 6
        presets.frame = NSRect(x: presetsX, y: controlY,
                               width: max(0, min(220, toolsStart - 8 - presetsX)), height: controlHeight)
        headerSeparator.frame = NSRect(x: 0, y: WindowChrome.headerHeight, width: width, height: 1)

        let gap: CGFloat = 2
        let count = CGFloat(max(1, tabs.count))
        let room = width - padding * 2 - 4 - gap * (count - 1)
        // The tabs share the whole row: the same width for each, so a dot coming or going moves nothing.
        let tabWidth = room / count
        // All tabs together, so they read alike.
        let isShort = tabs.contains { tabWidth < FXTabButton.fullWidth($0.scope) }
        for tab in tabs { tab.isShort = isShort }
        tabGroup.frame = NSRect(x: padding, y: headerSeparator.frame.maxY + 5,
                                width: width - padding * 2, height: 24)
        for (i, tab) in tabs.enumerated() {
            // Edges on whole points, so the last tab still ends at the row's end.
            let x = round(CGFloat(i) * (tabWidth + gap))
            tab.frame = NSRect(x: 2 + x, y: 2, width: round(CGFloat(i + 1) * (tabWidth + gap)) - gap - x, height: 20)
        }
        let top = tabGroup.frame.maxY + 6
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
        stopWaitingForInput()
        let panel = NSPopover()
        panel.behavior = .transient
        panel.animates = false
        let content = FXPicker(chain: model.chain, choose: { [weak self] definition in
            guard let self else { return }
            self.picker?.close()
            self.model.add(definition)
            self.layoutSubtreeIfNeeded()
            if let row = self.rows.last { row.scrollToVisible(row.bounds) }
        }, dismiss: { [weak self] in self?.picker?.close() })
        panel.contentViewController = content
        picker = panel
        add.show(panel, preferredEdge: .maxY)
    }
}
