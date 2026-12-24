import AppKit
import Combine

/// The Cue List window's content. A 34 pt header with the window's name, the list, the lock and
/// the list's settings; the next cues with the time left to them; the cues; and + , Armed, Go,
/// restart, what is wrong, and 🔗.
@MainActor
final class CueListWindowView: HeaderMovedWindowView {
    static let defaultSize = NSSize(width: 460, height: 330)
    static let minimumSize = NSSize(width: 350, height: headerHeight + mainHeight + CueListTableView.headerHeight + 84 + footerHeight)
    /// The header and the hairline under it, as in the Layers window.
    private static let headerHeight = WindowChrome.headerHeight + 1
    private static let padding: CGFloat = 8
    private static let nextRowHeight: CGFloat = 24
    /// The next cues' row and the bar under it.
    private static let countdownHeight = nextRowHeight + 3 + CueCountdownDrawing.barHeight
    private static let mainHeight = 5 + countdownHeight + 7
    private static let buttonHeight: CGFloat = 20
    private static let footerHeight = 1 + 6 + buttonHeight + 6
    private static let toolSize = NSSize(width: 24, height: WindowChrome.headerControlHeight)

    let model: CueListModel
    let presets: FXPresetLibrary?

    private let titleLabel = NSTextField(labelWithString: CueListWindowController.windowTitle)
    let listPopup = NSPopUpButton.effects(pullsDown: false, font: .systemFont(ofSize: 11, weight: .semibold))
    let lockButton = ToolbarControlButton(symbol: "lock.open", pointSize: 11, weight: .medium, size: toolSize)
    let settingsButton = ToolbarControlButton(symbol: "slider.horizontal.3", pointSize: 11, weight: .medium, size: toolSize)
    private let headerSeparator = NSView()

    let nextLabel = DeckPassiveLabel(font: .systemFont(ofSize: 11.5), color: .white.withAlphaComponent(0.75))
    private let countdown: CueCountdownView
    private var switchButtons: [TimecodeSource: CueTextButton] = [:]

    private let columns = CueListColumnsView()
    private let scrollView = NSScrollView()
    let table = CueListTableView(frame: .zero)
    let editor = CueEditorView(frame: .zero)
    /// The cue being edited.
    private(set) var editedID: UUID?

    private let footerSeparator = NSView()
    let addButton = ToolbarControlButton(symbol: "plus", pointSize: 11, weight: .medium, size: NSSize(width: 24, height: buttonHeight))
    let armedButton: MappableControlButton
    let goButton: MappableControlButton
    let restartButton: MappableControlButton
    // A plain label, unlike the passive ones: it shows a tooltip.
    let problemsLabel = NSTextField(labelWithString: "")
    private let mappingButton: InputMappingButton

    /// What an import or export had to say, while it shows.
    var csvAlert: NSAlert?

    private var shownNext: UUID?
    private var occlusionObserver: NSObjectProtocol?

    init(model: CueListModel, presets: FXPresetLibrary?) {
        self.model = model
        self.presets = presets
        let midi = model.midi ?? MIDIViewModel(deck: MIDIMappingStore.cueListDeck, liveInputsEnabled: false)
        countdown = CueCountdownView(clock: model.timecode.clock)
        armedButton = MappableControlButton(action: .cueArmed, midi: midi, perform: {})
        goButton = MappableControlButton(action: .cueGo, midi: midi, perform: {})
        restartButton = MappableControlButton(action: .restart, midi: midi, perform: {})
        mappingButton = InputMappingButton(midi: midi, pointSize: 11, size: NSSize(width: 22, height: Self.buttonHeight))
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = FXLook.background.cgColor

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.88)
        listPopup.target = self
        listPopup.action = #selector(listChosen)
        listPopup.menu?.autoenablesItems = false
        lockButton.onPress = { [weak self] in
            self?.editor.commitAndEndEditing()
            self?.model.toggleLocked()
        }
        settingsButton.toolTip = "List Settings"
        settingsButton.onPress = { [weak self] in self?.showSettings() }
        nextLabel.lineBreakMode = .byTruncatingTail
        for source in TimecodeSource.allCases {
            let button = CueTextButton("Switch to \(source.title)", font: .systemFont(ofSize: 10.5, weight: .semibold), color: CueListLook.problem,
                                       fill: CueListLook.problem.withAlphaComponent(0.16), hoverFill: CueListLook.problem.withAlphaComponent(0.28))
            button.toolTip = "Sets the Timecode to \(source.title)"
            button.onPress = { [weak model] in model?.timecode.select(source) }
            button.isHidden = true
            switchButtons[source] = button
        }
        for line in [headerSeparator, footerSeparator] {
            line.wantsLayer = true
            line.layer?.backgroundColor = FXLook.hairline.cgColor
        }

        // What is being typed counts first for all of these: none takes the focus from it.
        table.onToggleOn = { [weak self] id in
            guard let self, !self.model.isLocked else { return }
            self.editor.commitAndEndEditing()
            self.model.editCue(id) { $0.isOn.toggle() }
        }
        table.onRun = { [weak self] id in
            self?.editor.commitAndEndEditing()
            self?.model.run(id)
        }
        table.onEdit = { [weak self] id in
            guard let self, !self.model.isLocked else { return }
            self.edit(self.editedID == id ? nil : id)
        }
        table.addSubview(editor)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.documentView = table

        editor.isHidden = true
        editor.currentTime = { [weak model] in model?.currentTime ?? 0 }
        editor.onChange = { [weak self] change in
            guard let self, !self.model.isLocked, let id = self.editor.cue?.id else { return }
            let time = self.editor.cue?.time
            self.model.editCue(id, change)
            // At once: the editor goes on from what it shows.
            self.reconcile()
            guard self.editedID == id else { return }
            if self.editor.cue?.time != time { self.table.removeRoom() }
            self.table.reveal(id)
        }
        editor.onChangeInPlace = { [weak self] change in
            guard let self, !self.model.isLocked, let id = self.editor.cue?.id else { return }
            self.table.keepInPlace(id) {
                self.model.editCue(id, change)
                self.reconcile()
            }
        }
        editor.onDuplicate = { [weak self] in
            guard let self, let id = self.editedID, let copy = self.model.duplicateCue(id) else { return }
            self.edit(copy)
        }
        editor.onDelete = { [weak self] in
            guard let self, let id = self.editedID else { return }
            self.edit(nil)
            self.model.deleteCue(id)
        }

        addButton.toolTip = "Add a cue at the current time"
        addButton.onPress = { [weak self] in
            guard let self else { return }
            self.edit(self.model.addCue())
        }
        armedButton.perform = { [weak self] in
            self?.editor.commitAndEndEditing()
            self?.model.toggleArmed()
        }
        goButton.perform = { [weak self] in
            self?.editor.commitAndEndEditing()
            self?.model.go()
        }
        restartButton.perform = { [weak self] in
            let time = NSApp.currentEvent?.timestamp
            self?.editor.commitAndEndEditing()
            self?.model.restart(at: time)
        }
        armedButton.help = "Armed: cues run at their time. Off, only Go and ▶ run them"
        goButton.help = "Go: runs the next cues now"
        restartButton.setSymbol("backward.end.fill", pointSize: 10, weight: .medium)
        problemsLabel.font = .systemFont(ofSize: 10.5)
        problemsLabel.textColor = CueListLook.problem
        problemsLabel.alignment = .right
        mappingButton.onToggle = { [weak self] in self?.editor.commitAndEndEditing() }

        for view in [titleLabel, listPopup, lockButton, settingsButton, headerSeparator, countdown, nextLabel, columns, scrollView,
                     footerSeparator, addButton, armedButton, goButton, restartButton, problemsLabel, mappingButton] + Array(switchButtons.values) as [NSView] {
            addSubview(view)
        }

        observe(model.changes)
        observe(model.timecode.$source)
        observe(model.timecode.$isRunning)
        observe(model.timecode.$rate)
        if let presets { observe(presets.$presets) }
        model.didRun.sink { [weak self] ids in
            // The rows as they are first: one may be new.
            self?.reconcile()
            self?.table.flash(ids)
        }.store(in: &subscriptions)
        // In mapping mode a button that does nothing now can be picked too.
        midi.mappingChanges.sink { [weak self] in self?.setNeedsReconcile() }.store(in: &subscriptions)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: State

    override func reconcile() {
        super.reconcile()
        let list = model.list
        let isMapping = model.midi?.isMappingMode ?? false
        let isOnItsSource = model.isOnItsSource
        let next = model.next

        showLists()
        lockButton.isActive = model.isLocked
        lockButton.setSymbol(model.isLocked ? "lock" : "lock.open", pointSize: 11, weight: .medium)
        lockButton.toolTip = model.isLocked ? "Unlock: the list can be edited again" : "Lock: keeps the list from edits"
        for (source, button) in switchButtons { button.isHidden = isOnItsSource || source != list.source }
        showNext(next, list, isOnItsSource)

        // The rows.
        if model.isLocked || !model.cues.contains(where: { $0.cue.id == editedID }) { closeEditor() }
        let rate = model.timecode.rate
        var rows: [CueListTableView.Row] = []
        var hasFirst = false
        for (index, timed) in model.cues.enumerated() {
            let mark = model.progress.marks[timed.cue.id]
            var row = CueListTableView.Row(cue: timed.cue, time: Timecode(seconds: timed.cue.time, rate: rate).text)
            row.repeatsTime = index > 0 && rows[index - 1].time == row.time
            if isOnItsSource {
                // One put in the frame the time stands in is still to come.
                row.isPast = mark != nil
                row.isNext = next.contains { $0.cue.id == timed.cue.id }
                if !hasFirst, mark == nil || timed.offset > model.progress.offset {
                    row.isFirstToCome = true
                    hasFirst = true
                }
            }
            row.problem = model.problems[timed.cue.id]
            switch mark {
            case .ran?: row.status = .ran
            case .failed?: row.status = .failed
            case .skipped?: row.status = .skipped
            case nil:
                switch model.readiness[timed.cue.id] {
                case .loading?: row.status = .loading
                case .ready?: row.status = .ready
                case nil: row.status = .none
                }
            }
            rows.append(row)
        }
        let problem = editedID.flatMap { model.problems[$0] }
        if let edited = model.cues.first(where: { $0.cue.id == editedID })?.cue {
            var files: [CueFile] = []
            for file in list.cues.compactMap(\.file) where !files.contains(file) { files.append(file) }
            files.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            editor.show(edited, problem: problem, rate: rate, files: files, presets: presets?.presets ?? [],
                        effects: model.effects(for: edited.id))
        }
        // The list follows the time while where it is shows, and not away from an edit.
        let follows = editedID == nil && (shownNext.map(table.isShown) ?? true)
        table.show(rows, lineAtEnd: isOnItsSource && !hasFirst, editing: editedID, editor: editor,
                   editorHeight: CueEditorView.height(hasProblem: problem != nil))
        if let id = next.first?.cue.id, id != shownNext, follows { table.reveal(id) }
        shownNext = next.first?.cue.id

        // The bottom row.
        addButton.isEnabled = !model.isLocked && isOnItsSource
        armedButton.isActive = model.isArmed
        armedButton.setText("Armed", font: .systemFont(ofSize: 11), color: model.isArmed ? BeatClockLook.cyan : .white.withAlphaComponent(0.88))
        goButton.isEnabled = isMapping || !next.isEmpty
        goButton.setText("Go", font: .systemFont(ofSize: 11, weight: .semibold), color: .white.withAlphaComponent(0.88))
        restartButton.isEnabled = isMapping || isOnItsSource
        restartButton.help = list.source == .generated
            ? "Restart: the Timecode goes back to 00:00:00:00 and all cues wait again"
            : "Restart: the cues still to come today wait again"
        let problems = model.cues.compactMap { model.problems[$0.cue.id] }
        problemsLabel.stringValue = problems.isEmpty ? "" : problems.count == 1 ? "1 problem" : "\(problems.count) problems"
        problemsLabel.toolTip = problems.isEmpty ? nil : problems.joined(separator: "\n")
        needsLayout = true
    }

    private func showNext(_ next: [TimedCue], _ list: CueList, _ isOnItsSource: Bool) {
        let isPaused = list.source == .generated && !model.timecode.isRunning
        var text = ""
        var problem: String?
        if !isOnItsSource {
            text = "List runs on \(list.source.title)"
        } else if !next.isEmpty {
            var names: [String] = []
            for timed in next where !names.contains(timed.cue.title) { names.append(timed.cue.title) }
            text = (isPaused ? "Paused · " : "") + (model.isArmed ? "Next: " : "Not armed: ") + names[0]
                + (names.count > 1 ? " +\(names.count - 1)" : "")
            problem = model.isArmed ? next.compactMap { model.problems[$0.cue.id] }.first : nil
            if let problem { text += " · " + problem }
        } else if !model.cues.isEmpty {
            text = "No more cues"
        }
        nextLabel.stringValue = text
        nextLabel.textColor = isOnItsSource && problem == nil ? .white.withAlphaComponent(0.75) : CueListLook.problem

        var parts = countdown.parts
        parts.startOfDay = list.startOfDay
        parts.next = next.first?.offset
        if let offset = next.first?.offset {
            let before = model.cues.last { $0.offset < offset && $0.offset <= model.progress.offset }
            parts.barStart = before?.offset ?? offset - 60
        }
        parts.isArmed = model.isArmed
        parts.isPaused = isPaused
        countdown.parts = parts
    }

    private func edit(_ id: UUID?) {
        editor.commitAndEndEditing()
        editedID = id
        reconcile()
        if let id { table.reveal(id) }
    }

    private func closeEditor() {
        guard editedID != nil else { return }
        editor.endEditing()
        editedID = nil
    }

    // MARK: The lists

    private enum ListCommand {
        case new, rename, delete, importCSV, exportCSV

        /// In the menu's order, below the lists; nil is a separator.
        static let menu: [ListCommand?] = [.new, .rename, .delete, nil, .importCSV, .exportCSV]

        var title: String {
            switch self {
            case .new: return "New List…"
            case .rename: return "Rename…"
            case .delete: return "Delete…"
            case .importCSV: return "Import CSV…"
            case .exportCSV: return "Export CSV…"
            }
        }

        var editsList: Bool { self == .rename || self == .delete }
    }

    private func showLists() {
        let lists = model.library.lists
        let titles = lists.map(\.name) + [""] + ListCommand.menu.map { $0?.title ?? "" }
        if listPopup.itemTitles != titles {
            listPopup.removeAllItems()
            for title in titles {
                listPopup.menu?.addItem(title.isEmpty ? .separator() : NSMenuItem(title: title, action: nil, keyEquivalent: ""))
            }
        }
        for (index, command) in ListCommand.menu.enumerated() where command?.editsList == true {
            listPopup.item(at: lists.count + 1 + index)?.isEnabled = !model.isLocked
        }
        listPopup.selectItem(at: lists.firstIndex { $0.id == model.list.id } ?? 0)
        listPopup.toolTip = model.list.name
    }

    @objc private func listChosen() {
        editor.commitAndEndEditing()
        let lists = model.library.lists
        let index = listPopup.indexOfSelectedItem
        // The menu stays on the list until another one is there.
        showLists()
        if lists.indices.contains(index) {
            model.selectList(lists[index].id)
        } else if case let place = index - lists.count - 1, ListCommand.menu.indices.contains(place),
                  let command = ListCommand.menu[place] {
            run(command)
        }
        reconcile()
    }

    private func run(_ command: ListCommand) {
        guard let window else { return }
        // The sheets take keys.
        MIDIMappingStore.stopWaitingForInput()
        let list = model.list
        switch command {
        case .importCSV: showImportPanel(in: window)
        case .exportCSV: showExportPanel(in: window)
        case .new:
            let sheet = FXPresetNameSheet(title: "New Cue List", confirm: "Create", name: "", placeholder: "List Name", kind: "list",
                                          problem: { [library = model.library] in library.problem(with: $0) })
            sheet.begin(in: window) { [weak model] name in try? model?.addList(named: name) }
        case .rename:
            let sheet = FXPresetNameSheet(title: "Rename Cue List", confirm: "Rename", name: list.name, placeholder: "List Name", kind: "list",
                                          problem: { [library = model.library] in library.problem(with: $0, renaming: list.id) })
            sheet.begin(in: window) { [weak model] name in
                guard let model, model.list.id == list.id else { return }
                try? model.renameList(to: name)
            }
        case .delete:
            let alert = NSAlert()
            alert.messageText = "Delete “\(list.name)”?"
            alert.informativeText = list.cues.isEmpty ? "It has no cues." : list.cues.count == 1 ? "Its cue goes with it." : "Its \(list.cues.count) cues go with it."
            alert.addButton(withTitle: "Delete").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak model] response in
                guard response == .alertFirstButtonReturn, let model, model.list.id == list.id else { return }
                model.deleteList()
            }
        }
    }

    private func showSettings() {
        editor.commitAndEndEditing()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = CueListSettingsController(model: model)
        settingsButton.show(popover, preferredEdge: .maxY)
    }

    // MARK: Drawing only while it shows

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = occlusionObserver { NotificationCenter.default.removeObserver(observer) }
        occlusionObserver = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: window)
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateRunning() }
        }
        updateRunning()
    }

    /// Another window was clicked: what was typed counts.
    @objc private func windowDidResignKey() { editor.commitAndEndEditing() }

    func updateRunning() {
        countdown.setRunning(window?.occlusionState.contains(.visible) ?? false)
    }

    /// The window is closing; it draws again when it shows.
    func stop() {
        editor.commitAndEndEditing()
        closeEditor()
        setNeedsReconcile()
        countdown.setRunning(false)
    }

    override var headerDecorations: [NSView] { [titleLabel, headerSeparator] }

    override func mouseDown(with event: NSEvent) {
        editor.commitAndEndEditing()
        super.mouseDown(with: event)
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let width = bounds.width
        let padding = Self.padding

        // Header: the name and the list beside the traffic lights, the tools at the end.
        let barMidY = WindowChrome.headerHeight / 2
        let titleSize = titleLabel.intrinsicContentSize
        titleLabel.frame = NSRect(x: WindowChrome.trafficLightInset,
                                  y: (barMidY - titleSize.height / 2).rounded() - PlaylistWindowLayout.toolbarTitleRaise,
                                  width: ceil(titleSize.width) + 2, height: ceil(titleSize.height))
        let controlHeight = WindowChrome.headerControlHeight
        let toolY = (barMidY - controlHeight / 2).rounded()
        settingsButton.setFrame(shape: NSRect(x: width - 6 - Self.toolSize.width, y: toolY, width: Self.toolSize.width, height: controlHeight))
        lockButton.setFrame(shape: NSRect(x: width - 6 - Self.toolSize.width * 2 - 2, y: toolY, width: Self.toolSize.width, height: controlHeight))
        let listX = titleLabel.frame.maxX + 6
        let name = (listPopup.titleOfSelectedItem ?? "") as NSString
        let nameWidth = ceil(name.size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]).width) + 30
        listPopup.frame = NSRect(x: listX, y: toolY, width: min(nameWidth, 170, width - 6 - Self.toolSize.width * 2 - 2 - 6 - listX), height: controlHeight)
        headerSeparator.frame = NSRect(x: 0, y: Self.headerHeight - 1, width: width, height: 1)

        // The next cues.
        let mainY = Self.headerHeight + 5
        countdown.frame = NSRect(x: padding, y: mainY, width: width - padding * 2, height: Self.countdownHeight)
        countdown.parts.width = countdown.frame.width
        countdown.parts.height = Self.countdownHeight
        let switchButton = switchButtons.values.first { !$0.isHidden }
        let taken = switchButton?.fittingWidth ?? (countdown.parts.next == nil ? 0 : CueCountdownDrawing.textWidth)
        switchButton?.setFrame(shape: NSRect(x: width - padding - taken, y: mainY + 3, width: taken, height: 18))
        let labelHeight = ceil(nextLabel.intrinsicContentSize.height)
        nextLabel.frame = NSRect(x: padding - 2, y: mainY + ((Self.nextRowHeight - labelHeight) / 2).rounded(),
                                 width: max(width - padding * 2 - taken - (taken > 0 ? 8 : 0), 0), height: labelHeight)

        // The cues.
        let columnsY = Self.headerHeight + Self.mainHeight
        columns.frame = NSRect(x: 0, y: columnsY, width: width, height: CueListTableView.headerHeight)
        if columns.frame.width != width { columns.needsDisplay = true }
        let footerY = bounds.height - Self.footerHeight
        scrollView.frame = NSRect(x: 0, y: columns.frame.maxY, width: width, height: max(footerY - columns.frame.maxY, 0))
        scrollView.tile()
        table.place()

        // The bottom row.
        footerSeparator.frame = NSRect(x: 0, y: footerY, width: width, height: 1)
        let y = footerY + 7
        addButton.setFrame(shape: NSRect(x: padding, y: y, width: 24, height: Self.buttonHeight))
        armedButton.setFrame(shape: NSRect(x: padding + 24 + 12, y: y, width: 54, height: Self.buttonHeight))
        goButton.setFrame(shape: NSRect(x: padding + 24 + 12 + 54 + 3, y: y, width: 44, height: Self.buttonHeight))
        restartButton.setFrame(shape: NSRect(x: padding + 24 + 12 + 54 + 3 + 44 + 3, y: y, width: 28, height: Self.buttonHeight))
        mappingButton.setFrame(shape: NSRect(x: width - padding - 22, y: y, width: 22, height: Self.buttonHeight))
        let problemsX = padding + 24 + 12 + 54 + 3 + 44 + 3 + 28 + 8
        let problemsHeight = ceil(problemsLabel.intrinsicContentSize.height)
        problemsLabel.frame = NSRect(x: problemsX, y: y + ((Self.buttonHeight - problemsHeight) / 2).rounded(),
                                     width: max(width - padding - 22 - 6 - problemsX, 0), height: problemsHeight)
    }

    /// The parts of each row, left to right, for the layout tests.
    var layoutFrames: (header: [NSRect], main: [NSRect], footer: [NSRect]) {
        ([titleLabel.frame, listPopup.frame, lockButton.frame, settingsButton.frame],
         [nextLabel.frame] + switchButtons.values.filter { !$0.isHidden }.map(\.frame),
         [addButton.frame, armedButton.frame, goButton.frame, restartButton.frame, problemsLabel.frame, mappingButton.frame])
    }
}

extension TimecodeSource {
    var title: String {
        switch self {
        case .generated: return "Generated"
        case .timeOfDay: return "Time of Day"
        }
    }
}

/// The list's settings, in a popover from the header.
@MainActor
final class CueListSettingsController: NSViewController {
    private let model: CueListModel
    let sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let dayStartPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let loadAheadPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var grid: NSGridView?
    private var subscription: AnyCancellable?

    init(model: CueListModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        func label(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            return label
        }
        for popup in [sourcePopup, dayStartPopup, loadAheadPopup] {
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: 11)
            popup.target = self
            popup.action = #selector(chosen)
        }
        sourcePopup.toolTip = "The timecode these cues run on"
        dayStartPopup.toolTip = "Cues before this time belong to the night before"
        loadAheadPopup.toolTip = "How long before its time a Play cue's file is opened"
        let grid = NSGridView(views: [
            [label("Runs on"), sourcePopup], [label("Day starts at"), dayStartPopup], [label("Load ahead"), loadAheadPopup],
        ])
        grid.rowSpacing = 6
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        grid.column(at: 1).xPlacement = .fill
        grid.column(at: 1).width = 120
        self.grid = grid
        let view = NSView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            grid.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            grid.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            grid.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
        ])
        self.view = view
        subscription = model.changes.sink { [weak self] in self?.refresh() }
        refresh()
    }

    private var dayStarts: [Double] { Self.choices(CueList.dayStartChoices, model.list.dayStart) }
    private var loadAheads: [Double] { Self.choices(CueList.loadAheadChoices, model.list.loadAhead) }

    private static func choices(_ choices: [Double], _ current: Double) -> [Double] { Set(choices).union([current]).sorted() }

    private func refresh() {
        func fill(_ popup: NSPopUpButton, _ titles: [String], _ selected: Int?) {
            if popup.itemTitles != titles {
                popup.removeAllItems()
                popup.addItems(withTitles: titles)
            }
            popup.selectItem(at: selected ?? 0)
            popup.isEnabled = !model.isLocked
        }
        let list = model.list
        fill(sourcePopup, TimecodeSource.allCases.map(\.title), TimecodeSource.allCases.firstIndex(of: list.source))
        fill(dayStartPopup, dayStarts.map { String(Timecode(seconds: $0, rate: .standard).text.prefix(5)) }, dayStarts.firstIndex(of: list.dayStart))
        fill(loadAheadPopup, loadAheads.map { "\(Int($0)) s" }, loadAheads.firstIndex(of: list.loadAhead))
        grid?.row(at: 1).isHidden = list.source != .timeOfDay
        preferredContentSize = view.fittingSize
    }

    @objc private func chosen(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        switch sender {
        case sourcePopup: model.setSource(TimecodeSource.allCases[index])
        case dayStartPopup: model.setDayStart(dayStarts[index])
        default: model.setLoadAhead(loadAheads[index])
        }
    }
}
