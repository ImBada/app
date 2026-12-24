import AppKit

/// The inputs that work the selected control, a row each: what it is, for MIDI the device it may come
/// from, and × to take it away, as in Settings.
@MainActor
final class DashboardInputsView: NSView {
    static let rowHeight: CGFloat = 20

    var onDevice: (MIDIMap, _ deviceID: Int32) -> Void = { _, _ in }
    var onRemove: (MIDIMap) -> Void = { _ in }

    private let title = DeckPassiveLabel("Input", font: .systemFont(ofSize: 11), color: .white.withAlphaComponent(0.5))
    private let emptyLabel = DeckPassiveLabel("Not mapped", font: .systemFont(ofSize: 11, weight: .medium), color: .white.withAlphaComponent(0.5))
    private(set) var rows: [DashboardInputRow] = []

    init() {
        super.init(frame: .zero)
        for view in [title, emptyLabel] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// One line with nothing mapped too.
    var fittingHeight: CGFloat { CGFloat(max(rows.count, 1)) * Self.rowHeight }

    func update(_ maps: [MIDIMap], devices: [MIDIDeviceOption]) {
        // Another control has rows of its own: a menu that is still open keeps to the one it is for.
        if rows.map(\.map.id) != maps.map(\.id) {
            rows.forEach { $0.removeFromSuperview() }
            rows = maps.map { map in
                let row = DashboardInputRow(map: map)
                row.onDevice = { [weak self] in self?.onDevice($0, $1) }
                row.onRemove = { [weak self] in self?.onRemove($0) }
                addSubview(row)
                return row
            }
        }
        for (row, map) in zip(rows, maps) { row.show(map, devices: devices) }
        emptyLabel.isHidden = !maps.isEmpty
        needsLayout = true
    }

    override func layout() {
        super.layout()
        func place(_ label: NSTextField, x: CGFloat) {
            let size = label.intrinsicContentSize
            label.frame = NSRect(x: x, y: ((Self.rowHeight - ceil(size.height)) / 2).rounded(), width: ceil(size.width) + 2, height: ceil(size.height))
        }
        place(title, x: 6)
        let x = title.frame.maxX + 4
        place(emptyLabel, x: x)
        for (index, row) in rows.enumerated() {
            row.frame = NSRect(x: x, y: CGFloat(index) * Self.rowHeight, width: max(bounds.width - 8 - x, 0), height: Self.rowHeight)
        }
    }
}

/// "CC 21 (Ch1)", the device it may come from and ×.
@MainActor
final class DashboardInputRow: NSView {
    private static let deviceWidth: CGFloat = 136

    private(set) var map: MIDIMap
    var onDevice: (MIDIMap, _ deviceID: Int32) -> Void = { _, _ in }
    var onRemove: (MIDIMap) -> Void = { _ in }
    let label = NSTextField(labelWithString: "")
    let devicePopup = NSPopUpButton.effects(pullsDown: false)
    let removeButton = ToolbarControlButton(symbol: "xmark", pointSize: 9, weight: .medium, size: NSSize(width: 18, height: 18))
    private var choices: [MIDIDeviceOption] = []

    init(map: MIDIMap) {
        self.map = map
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .white.withAlphaComponent(0.88)
        label.lineBreakMode = .byTruncatingTail
        devicePopup.isHidden = !map.isMIDI
        devicePopup.target = self
        devicePopup.action = #selector(chooseDevice)
        removeButton.toolTip = "Remove assignment"
        removeButton.onPress = { [weak self] in
            guard let self else { return }
            self.onRemove(self.map)
        }
        for view in [label, devicePopup, removeButton] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func show(_ map: MIDIMap, devices: [MIDIDeviceOption]) {
        self.map = map
        label.stringValue = map.fullInput
        // All of it, where it is cut off.
        label.toolTip = label.stringValue
        guard map.isMIDI else { return }
        let choices = map.deviceChoices(among: devices)
        if choices != self.choices {
            self.choices = choices
            devicePopup.removeAllItems()
            // By hand: `addItems` leaves out one of two with the same name.
            for choice in choices {
                devicePopup.menu?.addItem(NSMenuItem(title: choice.name, action: nil, keyEquivalent: ""))
            }
        }
        devicePopup.selectItem(at: choices.firstIndex { $0.id == map.deviceID } ?? -1)
        devicePopup.toolTip = "\(devicePopup.titleOfSelectedItem ?? "")\nLimit this assignment to a MIDI device"
    }

    @objc private func chooseDevice() {
        let index = devicePopup.indexOfSelectedItem
        guard choices.indices.contains(index), choices[index].id != map.deviceID else { return }
        onDevice(map, choices[index].id)
    }

    override func layout() {
        super.layout()
        removeButton.setFrame(shape: NSRect(x: bounds.width - 18, y: 1, width: 18, height: 18))
        var right = bounds.width - 18 - 4
        if !devicePopup.isHidden {
            right -= Self.deviceWidth
            devicePopup.frame = NSRect(x: right, y: 1, width: Self.deviceWidth, height: 18)
            right -= 6
        }
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 0, y: ((bounds.height - height) / 2).rounded(), width: max(right, 0), height: height)
    }
}
