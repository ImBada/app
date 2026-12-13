import AppKit
import Combine

@MainActor
final class EffectsWindowController: NSWindowController {
    let model: EffectsViewModel
    private var subscription: AnyCancellable?

    init(master: MasterOutputViewModel) {
        model = EffectsViewModel(master: master)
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
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(for deck: Int?) {
        model.select(deck.map(EffectsViewModel.Target.deck) ?? .master)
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

final class EffectsWindowView: NSView {
    let model: EffectsViewModel
    private var tabs: [RoundedControlButton] = []
    let add = RoundedControlButton(frame: .zero)
    private let mapping = DarkControlButton(symbol: "link")
    private let presets = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scroll = NSScrollView()
    private let list = FXList()
    private let empty = NSTextField(labelWithString: "No effects")
    private(set) var picker: NSPopover?
    private(set) var rows: [FXRowView] = []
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
        presets.addItem(withTitle: "Presets")
        presets.controlSize = .small
        presets.isEnabled = false
        mapping.isEnabled = false
        mapping.bordersInside = true
        mapping.cornerRadius = 2
        mapping.toolTip = "Mapping"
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
        rows = model.chain.effects.map { effect in
            let row = FXRowView(effect: effect, model: model)
            let id = effect.id
            row.drag = { [weak self] event, final in self?.drag(id, event: event, final: final) }
            list.addSubview(row)
            return row
        }
        empty.isHidden = !rows.isEmpty
        needsLayout = true
    }

    private func refreshTabs() {
        for (target, button) in zip(model.targets, tabs) {
            let selected = target == model.selection
            let active = !model.chain(for: target).steps.isEmpty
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
        mapping.frame = NSRect(x: width - 41, y: 48, width: 29, height: 27)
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
