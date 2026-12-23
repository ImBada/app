import AppKit

/// Edits one cue, under its row: its time, what it does, and its name.
@MainActor
final class CueEditorView: NSView, NSTextFieldDelegate {
    private static let padding = NSEdgeInsets(top: 7, left: 36, bottom: 8, right: 8)
    private static let labelWidth: CGFloat = 44
    private static let lineHeight: CGFloat = 20
    private static let lineGap: CGFloat = 5
    private static let gap: CGFloat = 4

    static func height(hasProblem: Bool) -> CGFloat {
        padding.top + padding.bottom + 3 * lineHeight + 2 * lineGap + (hasProblem ? lineGap + 13 : 0) + 1
    }

    /// Changes the cue it shows.
    var onChange: ((inout Cue) -> Void) -> Void = { _ in }
    /// As `onChange`, for a later button: the editor stays under the pointer for its next press.
    var onChangeInPlace: ((inout Cue) -> Void) -> Void = { _ in }
    var onDuplicate: () -> Void = {}
    var onDelete: () -> Void = {}
    /// The timecode's frame now, in seconds.
    var currentTime: () -> Double = { 0 }
    var chooseFile: () -> URL? = { FilePanels.chooseMediaFile(videoOnly: false) }

    private(set) var cue: Cue?
    private var rate = TimecodeRate.standard
    private var files: [CueFile] = []
    private var presets: [FXPreset] = []
    private var effects: [CueEffect] = []

    private let labels = ["Time", "Action", "Name"].map {
        DeckPassiveLabel($0, font: .systemFont(ofSize: 11), color: .white.withAlphaComponent(0.6))
    }
    let timeField = CueTextField(font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular))
    let nameField = CueTextField(font: .systemFont(ofSize: 11))
    let nowButton = CueTextButton("Now")
    let laterButtons = [CueStepButton("+1s"), CueStepButton("+1m"), CueStepButton("+1h")]
    let targetPopup = NSPopUpButton.effects(pullsDown: false, font: .systemFont(ofSize: 11))
    let actionPopup = NSPopUpButton.effects(pullsDown: false, font: .systemFont(ofSize: 11))
    let valuePopup = NSPopUpButton.effects(pullsDown: false, font: .systemFont(ofSize: 11))
    private let duplicateButton = CueTextButton("Duplicate")
    private let deleteButton = CueTextButton("Delete", hoverColor: NSColor(srgbRed: 1, green: 0.41, blue: 0.38, alpha: 1))
    private let problemLabel = DeckPassiveLabel(font: .systemFont(ofSize: 11), color: CueListLook.problem)
    /// What a later button is at while it is held. The cue gets it on release: it must not run, or
    /// open its file, at a time that is only passed on the way.
    private var heldTime: Double?
    /// What each item of the value popup does.
    private var values: [() -> Void] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        problemLabel.lineBreakMode = .byTruncatingTail
        timeField.textField.delegate = self
        timeField.toolTip = "Hours : Minutes : Seconds : Frames"
        nameField.textField.delegate = self
        nameField.textField.placeholderString = "Name"
        nowButton.toolTip = "The timecode's time now"
        nowButton.onPress = { [weak self] in
            guard let self else { return }
            // In place of a time being typed.
            self.endEditing(self.timeField)
            let time = self.currentTime()
            self.onChange { $0.time = time }
        }
        for (button, (seconds, name)) in zip(laterButtons, [(1.0, "second"), (60, "minute"), (3600, "hour")]) {
            button.toolTip = "One \(name) later; hold to go on"
            button.onStep = { [weak self] in self?.stepLater(by: seconds) }
            button.onRelease = { [weak self] in self?.commitHeldTime() }
        }
        duplicateButton.onPress = { [weak self] in
            self?.commit()
            self?.onDuplicate()
        }
        deleteButton.onPress = { [weak self] in
            self?.endEditing()
            self?.onDelete()
        }
        for (popup, action) in [(targetPopup, #selector(targetChosen)), (actionPopup, #selector(actionChosen)),
                                (valuePopup, #selector(valueChosen))] {
            popup.target = self
            popup.action = action
            popup.menu?.autoenablesItems = false
        }
        for target in Self.targets {
            guard let target else {
                targetPopup.menu?.addItem(.separator())
                continue
            }
            let item = NSMenuItem(title: target.title, action: nil, keyEquivalent: "")
            item.representedObject = target
            targetPopup.menu?.addItem(item)
        }
        targetPopup.menu?.addItem(.separator())
        targetPopup.menu?.addItem(effectsItem)
        for view in labels + [timeField, nowButton] + laterButtons + [targetPopup, actionPopup, valuePopup, nameField, duplicateButton,
                                                                      deleteButton, problemLabel] as [NSView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        FXLook.parameterBackground.setFill()
        bounds.fill(using: .sourceOver)
        FXLook.hairline.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }

    // MARK: Contents

    /// Nil is a separator. The chains are in a menu of their own (`effectsItem`).
    private static let targets: [CueTarget?] =
        CueTarget.deckNumbers.map { .deck($0) } + [nil, .master, nil, .abLayer]
        + CueTarget.deckNumbers.map { .layer($0) } + MiniDeckNumbers.all.map { .layer($0) }
    private static let scopes: [FXScope?] =
        [.master, nil] + CueTarget.deckNumbers.map { .deck($0) } + [nil] + MiniDeckNumbers.all.map { .deck($0) }

    private lazy var effectsItem: NSMenuItem = {
        let item = NSMenuItem(title: "Effects", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.autoenablesItems = false
        for scope in Self.scopes {
            guard let scope else {
                menu.addItem(.separator())
                continue
            }
            let choice = NSMenuItem(title: scope.title, action: #selector(scopeChosen(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = CueTarget.effects(scope)
            menu.addItem(choice)
        }
        item.submenu = menu
        return item
    }()

    /// `files`: those the list's cues have, to choose again. `effects`: those the cue's chain has by then.
    func show(_ cue: Cue, problem: String?, rate: TimecodeRate, files: [CueFile], presets: [FXPreset], effects: [CueEffect]) {
        // Another cue: what is typed was for the one before.
        if cue.id != self.cue?.id { endEditing() }
        self.cue = cue
        self.rate = rate
        self.files = files
        self.presets = presets
        self.effects = effects
        if !timeField.isEditing { revert(timeField) }
        if !nameField.isEditing { revert(nameField) }
        problemLabel.stringValue = problem ?? ""
        problemLabel.isHidden = problem == nil
        showTarget(of: cue)
        fill(actionPopup, cue.target.kinds.map(\.title), selected: cue.target.kinds.firstIndex(of: cue.kind))
        showValues(of: cue)
        needsLayout = true
    }

    private func showTarget(of cue: Cue) {
        let isEffects = if case .effects = cue.target { true } else { false }
        if isEffects {
            targetPopup.select(effectsItem)
        } else {
            targetPopup.selectItem(at: targetPopup.itemArray.firstIndex { $0.representedObject as? CueTarget == cue.target } ?? 0)
        }
        // The item is only "Effects": the button says whose.
        targetPopup.effectsCell?.movingTitle = isEffects ? cue.target.title : nil
        for item in effectsItem.submenu?.items ?? [] {
            item.state = item.representedObject as? CueTarget == cue.target ? .on : .off
        }
    }

    private func fill(_ popup: NSPopUpButton, _ titles: [String], selected: Int?) {
        if popup.itemTitles != titles {
            popup.removeAllItems()
            // By hand: `addItems` leaves out one of two with the same name.
            for title in titles {
                popup.menu?.addItem(title.isEmpty ? .separator() : NSMenuItem(title: title, action: nil, keyEquivalent: ""))
            }
        }
        popup.selectItem(at: selected ?? -1)
        popup.toolTip = popup.titleOfSelectedItem
    }

    private func showValues(of cue: Cue) {
        var titles: [String] = []
        values = []
        var selected: Int?
        func add(_ title: String, isSelected: Bool = false, _ choose: @escaping () -> Void = {}) {
            if isSelected { selected = titles.count }
            titles.append(title)
            values.append(choose)
        }
        func set(_ change: @escaping (inout Cue) -> Void) -> () -> Void { { [weak self] in self?.onChange(change) } }

        switch cue.kind {
        case .on where cue.switchesEffects, .off where cue.switchesEffects:
            // Nothing chosen yet.
            if cue.kind == .on, cue.effect == nil { add("No effect", isSelected: true) }
            if cue.kind == .off {
                add("All effects", isSelected: cue.effect == nil, set { $0.effect = nil })
                if !effects.isEmpty { add("") }
            }
            for effect in effects { add(effect.title, isSelected: effect == cue.effect, set { $0.effect = effect }) }
            // Not there now.
            if let effect = cue.effect, selected == nil { add(effect.title, isSelected: true) }
        case .play, .load:
            if cue.kind == .play { add("Current file", isSelected: cue.file == nil, set { $0.file = nil }) }
            // Nothing chosen yet.
            if cue.kind == .load, cue.file == nil { add("No file", isSelected: true) }
            for file in files { add(file.name, isSelected: file == cue.file, set { $0.file = file }) }
            if !titles.isEmpty { add("") }
            add("Choose File…") { [weak self] in self?.pickFile() }
        case .hotCue:
            for slot in 1...HotCueSlots.count { add("\(slot)", isSelected: slot == cue.hotCue, set { $0.hotCue = slot }) }
        case .fadeToA, .fadeToB:
            for length in CueLength.all + (CueLength.all.contains(cue.length) ? [] : [cue.length]) {
                add(length.title, isSelected: length == cue.length, set { $0.length = length })
            }
        case .opacity:
            let percent = Int((cue.opacity * 100).rounded())
            for value in Set(stride(from: 0, through: 100, by: 5)).union([percent]).sorted() {
                add("\(value)%", isSelected: value == percent, set { $0.opacity = Float(value) / 100 })
            }
        case .preset:
            add("None", isSelected: cue.preset == nil, set { $0.preset = nil })
            if !presets.isEmpty { add("") }
            for preset in presets {
                add(preset.name, isSelected: preset.id == cue.preset?.id, set { $0.preset = CuePreset(id: preset.id, name: preset.name) })
            }
            // Deleted since.
            if let preset = cue.preset, selected == nil { add(preset.name, isSelected: true) }
        case .pause, .cue, .stop, .on, .off, .show, .hide: break
        }
        valuePopup.isHidden = titles.isEmpty
        fill(valuePopup, titles, selected: selected)
    }

    @objc private func targetChosen() {
        guard let target = targetPopup.selectedItem?.representedObject as? CueTarget else { return }
        onChange { $0.setTarget(target) }
    }

    @objc private func scopeChosen(_ item: NSMenuItem) {
        guard let target = item.representedObject as? CueTarget else { return }
        onChange { $0.setTarget(target) }
    }

    @objc private func actionChosen() {
        guard let cue else { return }
        let kind = cue.target.kinds[actionPopup.indexOfSelectedItem]
        onChange { $0.setKind(kind) }
    }

    @objc private func valueChosen() {
        guard values.indices.contains(valuePopup.indexOfSelectedItem) else { return }
        values[valuePopup.indexOfSelectedItem]()
        // Nothing was chosen in the end: back to what it is.
        if let cue { showValues(of: cue) }
    }

    private func pickFile() {
        guard let id = cue?.id, let url = chooseFile() else { return }
        do {
            let file = try CueFile(url: url)
            // The panel was open for a while.
            guard cue?.id == id else { return }
            onChange { $0.file = file }
        } catch {
            print("[Cue List] Could not keep \(url.lastPathComponent): \(error.localizedDescription)")
            NSSound.beep()
        }
    }

    /// From a time being typed, if it is one. Past midnight it goes on from 00:00.
    private func stepLater(by seconds: Double) {
        guard let cue else { return }
        if heldTime == nil {
            let typed = timeField.isEditing ? Timecode(text: timeField.text, rate: rate) : nil
            let name = nameField.isEditing ? nameField.text : cue.name
            // In place of what is typed; a name being typed counts.
            endEditing()
            if name != cue.name { onChangeInPlace { $0.name = name } }
            heldTime = typed?.seconds ?? cue.time
        }
        guard let time = heldTime else { return }
        // Of the frame shown, as if typed: cues at the same time compare equal.
        heldTime = Timecode(seconds: Timecode(seconds: time, rate: rate).seconds + seconds, rate: rate).seconds
        revert(timeField)
    }

    private func commitHeldTime() {
        guard let time = heldTime else { return }
        heldTime = nil
        onChangeInPlace { $0.time = time }
    }

    // MARK: Typing

    private func revert(_ field: CueTextField) {
        guard let cue else { return }
        field.isInvalid = false
        field.text = field === timeField ? Timecode(seconds: heldTime ?? cue.time, rate: rate).text : cue.name
    }

    /// Takes what is typed. A time that is none stays as it was. False then.
    @discardableResult
    func commit() -> Bool {
        commitHeldTime()
        guard let cue else { return true }
        if nameField.isEditing, nameField.text != cue.name {
            let name = nameField.text
            onChange { $0.name = name }
        }
        guard timeField.isEditing, timeField.text != Timecode(seconds: cue.time, rate: rate).text else { return true }
        guard let timecode = Timecode(text: timeField.text, rate: rate) else { return false }
        onChange { $0.time = timecode.seconds }
        return true
    }

    /// Nothing here has the keys any more.
    func endEditing() {
        heldTime = nil
        for field in [timeField, nameField] { endEditing(field) }
    }

    private func endEditing(_ field: CueTextField) {
        guard field.isEditing else { return }
        field.isEditing = false
        window?.makeFirstResponder(nil)
        revert(field)
    }

    func commitAndEndEditing() {
        commit()
        endEditing()
    }

    private func field(_ control: Any?) -> CueTextField? {
        [timeField, nameField].first { $0.textField === control as? NSTextField }
    }

    func controlTextDidChange(_ obj: Notification) { field(obj.object)?.isInvalid = false }

    /// Focus went elsewhere.
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = field(obj.object), field.isEditing else { return }
        commit()
        field.isEditing = false
        revert(field)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let field = field(control) else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            guard commit() else {
                NSSound.beep()
                field.isInvalid = true
                textView.selectAll(nil)
                return true
            }
            endEditing()
            // AppKit's Tab could pick a field that is not shown, or this one again.
            if selector != #selector(NSResponder.insertNewline(_:)) { focus(field === timeField ? nameField : timeField) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            endEditing()
            return true
        default:
            return false
        }
    }

    private func focus(_ field: CueTextField) {
        window?.makeFirstResponder(field.textField)
    }

    // MARK: Layout

    private func buttonWidth(_ title: String?) -> CGFloat {
        ceil(((title ?? "") as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width) + 28
    }

    override func layout() {
        super.layout()
        let x = Self.padding.left + Self.labelWidth + 8
        let right = bounds.width - Self.padding.right
        func line(_ index: Int) -> CGFloat { Self.padding.top + CGFloat(index) * (Self.lineHeight + Self.lineGap) }
        for (index, label) in labels.enumerated() {
            placeLabel(label, textRect: NSRect(x: Self.padding.left, y: line(index) + (Self.lineHeight - label.textSize.height) / 2,
                                               width: Self.labelWidth, height: label.textSize.height))
        }
        timeField.frame = NSRect(x: x, y: line(0), width: 92, height: Self.lineHeight)
        nowButton.setFrame(shape: NSRect(x: timeField.frame.maxX + Self.gap, y: line(0), width: nowButton.fittingWidth, height: Self.lineHeight))
        var laterX = nowButton.frame.maxX + Self.gap
        for button in laterButtons {
            button.setFrame(shape: NSRect(x: laterX, y: line(0), width: button.fittingWidth, height: Self.lineHeight))
            laterX += button.fittingWidth + Self.gap
        }

        // The target and the action as wide as they need; the value has the rest.
        let targetWidth = max(70, buttonWidth(targetPopup.effectsCell?.shownTitle))
        targetPopup.frame = NSRect(x: x, y: line(1), width: targetWidth, height: Self.lineHeight)
        let actionX = x + targetWidth + Self.gap
        let actionWidth = min(buttonWidth(actionPopup.titleOfSelectedItem), (right - actionX) * 0.6)
        actionPopup.frame = NSRect(x: actionX, y: line(1), width: actionWidth, height: Self.lineHeight)
        let valueX = actionX + actionWidth + Self.gap
        valuePopup.frame = NSRect(x: valueX, y: line(1), width: min(max(right - valueX, 0), 220), height: Self.lineHeight)

        deleteButton.setFrame(shape: NSRect(x: right - deleteButton.fittingWidth, y: line(2), width: deleteButton.fittingWidth, height: Self.lineHeight))
        let duplicateX = right - deleteButton.fittingWidth - Self.gap - duplicateButton.fittingWidth
        duplicateButton.setFrame(shape: NSRect(x: duplicateX, y: line(2), width: duplicateButton.fittingWidth, height: Self.lineHeight))
        nameField.frame = NSRect(x: x, y: line(2), width: max(duplicateX - Self.gap - x, 0), height: Self.lineHeight)
        problemLabel.frame = NSRect(x: x - 2, y: line(3) - 1, width: right - x + 2, height: 15)
    }
}

/// A one-line text field on a light ground, with a cyan edge while it is typed in.
@MainActor
final class CueTextField: NSView {
    let textField: NSTextField = FocusTextField()
    /// It has the keys, typed in or not.
    var isEditing = false { didSet { if isEditing != oldValue { showEdge() } } }
    var isInvalid = false { didSet { if isInvalid != oldValue { showEdge() } } }

    init(font: NSFont) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
        textField.font = font
        textField.textColor = .white.withAlphaComponent(0.88)
        textField.isBezeled = false
        textField.isBordered = false
        textField.drawsBackground = false
        textField.usesSingleLineMode = true
        textField.focusRingType = .none
        textField.cell?.isScrollable = true
        (textField as? FocusTextField)?.onFocus = { [weak self] in self?.isEditing = true }
        addSubview(textField)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private final class FocusTextField: NSTextField {
        var onFocus: () -> Void = {}

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            onFocus()
            return true
        }
    }

    /// What is typed, or was last set.
    var text: String {
        get { textField.currentEditor()?.string ?? textField.stringValue }
        set { if textField.stringValue != newValue { textField.stringValue = newValue } }
    }

    private func showEdge() {
        layer?.borderWidth = isEditing ? 1 : 0
        layer?.borderColor = (isInvalid ? CueListLook.position : BeatClockLook.cyan.withAlphaComponent(0.6)).cgColor
    }

    override func layout() {
        super.layout()
        let height = ceil(textField.intrinsicContentSize.height)
        textField.frame = NSRect(x: 4, y: ((bounds.height - height) / 2).rounded(), width: bounds.width - 8, height: height)
    }
}

/// A borderless button with words: nothing here can be mapped.
@MainActor
class CueTextButton: RoundedControlButton {
    private let text: String
    private let textFont: NSFont
    private let color: NSColor
    private let hoverColor: NSColor
    private let restingFill: NSColor
    private let hoverFill: NSColor

    init(_ text: String, font: NSFont = .systemFont(ofSize: 11), color: NSColor = .white.withAlphaComponent(0.7), hoverColor: NSColor? = nil,
         fill: NSColor = .clear, hoverFill: NSColor = .white.withAlphaComponent(0.1)) {
        self.text = text
        textFont = font
        self.color = color
        self.hoverColor = hoverColor ?? color
        restingFill = fill
        self.hoverFill = hoverFill
        super.init(frame: .zero)
        bordersInside = true
        borderWidth = 0
        borderColor = .clear
        hoverDidChange()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var fittingWidth: CGFloat { ceil((text as NSString).size(withAttributes: [.font: textFont]).width) + 14 }

    override func hoverDidChange() {
        fillColor = isHovering ? hoverFill : restingFill
        setText(text, font: textFont, color: isHovering ? hoverColor : color)
    }
}

/// Steps when pressed, and on and on while held.
final class CueStepButton: CueTextButton {
    private static let delay: TimeInterval = 0.4
    private static let interval: TimeInterval = 0.1

    var onStep: () -> Void = {}
    /// After the last step.
    var onRelease: () -> Void = {}
    private var timer: Timer?

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, timer == nil else { return }
        isHighlighted = true
        let timer = Timer(fire: Date(timeIntervalSinceNow: Self.delay), interval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Off the button it waits, held still.
                guard let self, self.isHighlighted else { return }
                self.onStep()
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        onStep()
    }

    override func mouseDragged(with event: NSEvent) {
        guard timer != nil else { return }
        isHighlighted = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) { release() }

    private func release() {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        isHighlighted = false
        onRelease()
        updateHoverFromPointer()
    }

    // Gone while held, it may not hear the mouse come up.
    override func viewDidHide() {
        super.viewDidHide()
        release()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { release() }
    }
}
