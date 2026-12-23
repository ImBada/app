import AppKit

/// Visual state passed to a `MasterLayerRowView` cell.
struct MasterLayerRowDisplayState: Equatable {
    let row: MasterLayerRow
    let isStriped: Bool
    let isEditing: Bool
    let dropHighlight: MasterLayerDropHighlight
    let abRouteSummary: String
    /// Live media summary for a regular deck layer (filename, Syphon server, Browser title, or "Empty").
    let deckSubtitle: String
    /// What the eye shows this turn while its press waits for Quantize, where that is not the
    /// layer's own state.
    var waitingEnabled: Bool?
}

/// One row in the Master Layers table: drag grip, indentation guides, type badge/icon,
/// inline-editable name + status badge, visibility toggle, compact Opacity pill, Blend popup, and Alpha swatch.
final class MasterLayerRowView: NSTableCellView, NSTextFieldDelegate {
    static let rowHeight: CGFloat = 28
    static let indentStep: CGFloat = 14
    /// Deeper rows indent no further, so the name keeps room before the VIS column at the 324pt minimum width.
    static let maxIndentDepth = 4
    /// Narrowest name worth showing; trailing accessories drop out before the name shrinks below it.
    static let minimumNameWidth: CGFloat = 24
    private static let identityGap: CGFloat = 6
    static let controlsGap: CGFloat = 4
    static let onOffWidth: CGFloat = 20
    static let sliderWidth: CGFloat = 44
    /// As wide as the longest mode.
    static let blendWidth: CGFloat = 76
    static let alphaWidth: CGFloat = 20
    static let trailingPadding: CGFloat = 6

    private(set) var state: MasterLayerRowDisplayState?
    var editedName: String { renameField.stringValue }
    var isShowingRenameField: Bool { !renameBox.isHidden }

    static func indentDepth(for depth: Int) -> Int {
        min(max(depth, 0), maxIndentDepth)
    }

    /// Frames of the identity column's visible parts (icons, name or rename box, badge, ungroup, media),
    /// for layout checks against `enabledButton`.
    var visibleIdentityFrames: [NSRect] {
        [chevronButton, folderIcon, abBadge, colorDot, nameLabel, renameBox, subBadgeView, removeButton, mediaLabel]
            .filter { !$0.isHidden && $0.frame.width > 0 }
            .map(\.frame)
    }

    var renameBoxFrame: NSRect { renameBox.frame }
    var isShowingSubBadge: Bool { !subBadgeView.isHidden && subBadgeView.frame.width > 0 }
    var isShowingRemoveButton: Bool { !removeButton.isHidden && removeButton.frame.width > 0 }
    var insertLineFrame: NSRect? { insertLine.isHidden ? nil : insertLine.frame }

    var onToggleExpanded: (UUID) -> Void = { _ in }
    var onToggleEnabled: (UUID) -> Void = { _ in }
    var onChangeOpacity: (UUID, Float) -> Void = { _, _ in }
    var onChangeBlendMode: (UUID, MasterLayerBlendMode) -> Void = { _, _ in }
    var onToggleAlphaMode: (UUID) -> Void = { _ in }
    var onRemoveGroup: (UUID) -> Void = { _ in }
    var onCommitRename: (String) -> Void = { _ in }
    var onCancelRename: () -> Void = {}

    private let dropBorderView = NSView()
    private let insertLine = NSView()
    private let chevronButton = ToolbarControlButton(
        symbol: "chevron.down", pointSize: 9, weight: .bold, size: NSSize(width: 16, height: 20)
    )
    private let folderIcon = NSImageView()
    private let abBadge = ABBadgeView()
    private let colorDot = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let renameBox = NSView()
    private let renameField = NSTextField()
    private let subBadgeView = LayerPillBadgeView()
    private let mediaLabel = NSTextField(labelWithString: "")

    /// Showing a layer can't be mapped here, so the toggle is a borderless toolbar button, cyan while on.
    let enabledButton = ToolbarControlButton(
        symbol: "eye", pointSize: 10.5, weight: .medium, size: NSSize(width: MasterLayerRowView.onOffWidth, height: FXLook.controlHeight)
    )
    let opacityControl = CompactOpacityPill(frame: .zero)
    let blendPopup = NSPopUpButton.effects(pullsDown: false)
    let alphaButton = AlphaModeSwatchButton()
    private let removeButton = ToolbarControlButton(
        symbol: "xmark", pointSize: 9, weight: .semibold, size: NSSize(width: 18, height: 18)
    )

    private var currentID: UUID?
    private var isUpdatingControls = false
    private var isHovering = false
    private var hoverArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true

        dropBorderView.wantsLayer = true
        dropBorderView.layer?.cornerRadius = 4
        dropBorderView.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.78).cgColor
        dropBorderView.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.09).cgColor
        dropBorderView.layer?.borderWidth = 1.5
        dropBorderView.isHidden = true

        insertLine.wantsLayer = true
        insertLine.layer?.backgroundColor = NSColor.systemCyan.cgColor
        insertLine.layer?.cornerRadius = 1
        insertLine.isHidden = true

        chevronButton.cornerRadius = 4
        chevronButton.restingTint = .white.withAlphaComponent(0.55)
        chevronButton.onPress = { [weak self] in
            guard let id = self?.currentID else { return }
            self?.onToggleExpanded(id)
        }

        folderIcon.contentTintColor = .systemOrange.withAlphaComponent(0.78)

        colorDot.wantsLayer = true
        colorDot.layer?.cornerRadius = 2

        nameLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.usesSingleLineMode = true
        nameLabel.maximumNumberOfLines = 1
        nameLabel.cell?.truncatesLastVisibleLine = true

        configureRenameField()

        mediaLabel.font = .systemFont(ofSize: 10, weight: .regular)
        mediaLabel.textColor = .white.withAlphaComponent(0.38)
        mediaLabel.lineBreakMode = .byTruncatingTail
        mediaLabel.usesSingleLineMode = true
        mediaLabel.maximumNumberOfLines = 1
        mediaLabel.cell?.truncatesLastVisibleLine = true

        enabledButton.cornerRadius = 4
        enabledButton.restingTint = .white.withAlphaComponent(0.35)
        enabledButton.onPress = { [weak self] in
            guard let id = self?.currentID else { return }
            self?.onToggleEnabled(id)
        }

        opacityControl.onChange = { [weak self] value in
            guard let self, !self.isUpdatingControls, let id = self.currentID else { return }
            self.onChangeOpacity(id, value)
        }
        opacityControl.toolTip = "Opacity — Drag to adjust · Double-click to reset to 100%"

        blendPopup.addItems(withTitles: MasterLayerBlendMode.allCases.map(\.title))
        blendPopup.effectsCell?.titleFont = .systemFont(ofSize: 9.5, weight: .medium)
        blendPopup.target = self
        blendPopup.action = #selector(blendChanged)
        blendPopup.toolTip = "Blend Mode"

        alphaButton.onPress = { [weak self] in
            guard let id = self?.currentID else { return }
            self?.onToggleAlphaMode(id)
        }

        removeButton.cornerRadius = 4
        removeButton.restingTint = .white.withAlphaComponent(0.42)
        removeButton.toolTip = "Ungroup (keeps layers inside)"
        removeButton.onPress = { [weak self] in
            guard let id = self?.currentID else { return }
            self?.onRemoveGroup(id)
        }

        for view in [
            dropBorderView, chevronButton, folderIcon, abBadge, colorDot,
            nameLabel, renameBox, subBadgeView, mediaLabel,
            enabledButton, opacityControl, blendPopup, alphaButton, removeButton, insertLine,
        ] as [NSView] {
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func configureRenameField() {
        renameField.font = .systemFont(ofSize: 11.5, weight: .medium)
        renameField.textColor = .white
        renameField.isBezeled = false
        renameField.isBordered = false
        renameField.drawsBackground = false
        renameField.usesSingleLineMode = true
        renameField.focusRingType = .none
        renameField.lineBreakMode = .byClipping
        renameField.cell?.isScrollable = true
        renameField.delegate = self

        renameBox.wantsLayer = true
        renameBox.layer?.cornerRadius = 3
        renameBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.1).cgColor
        renameBox.layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.45).cgColor
        renameBox.layer?.borderWidth = 1
        renameBox.addSubview(renameField)
        renameBox.isHidden = true
    }

    // MARK: - State Application

    func apply(_ newState: MasterLayerRowDisplayState, editName: String = "") {
        let old = state
        state = newState
        currentID = newState.row.id

        let row = newState.row
        let node = row.node
        let effective = row.effectivelyEnabled

        isUpdatingControls = true
        defer { isUpdatingControls = false }

        switch node {
        case .abMixer:
            abBadge.isHidden = false
            chevronButton.isHidden = true
            folderIcon.isHidden = true
            colorDot.isHidden = true
            subBadgeView.isHidden = true
            mediaLabel.isHidden = true
            removeButton.isHidden = true
            nameLabel.stringValue = newState.abRouteSummary

        case .group(let group):
            abBadge.isHidden = true
            chevronButton.isHidden = false
            chevronButton.setSymbol(group.isExpanded ? "chevron.down" : "chevron.right", pointSize: 9, weight: .bold)
            folderIcon.isHidden = false
            folderIcon.image = SymbolImageCache.image(
                group.isExpanded ? "folder.fill" : "folder", pointSize: 11, weight: .regular
            )
            colorDot.isHidden = true
            subBadgeView.isHidden = false
            subBadgeView.configure(
                text: "\(row.childCount)",
                textColor: .systemOrange.withAlphaComponent(effective ? 0.85 : 0.42),
                fillColor: .systemOrange.withAlphaComponent(effective ? 0.14 : 0.07)
            )
            mediaLabel.isHidden = true
            removeButton.isHidden = false
            nameLabel.stringValue = node.displayName

        case .regular(let regular):
            abBadge.isHidden = true
            chevronButton.isHidden = true
            folderIcon.isHidden = true
            colorDot.isHidden = false
            colorDot.layer?.backgroundColor = Self.dotColor(for: regular).cgColor
            let defaultTitle = regular.source.deckNumber.map(MiniDeckNumbers.title(for:)) ?? ""
            let isCustomName = !defaultTitle.isEmpty && regular.name != defaultTitle
            if isCustomName, let deck = regular.source.deckNumber {
                subBadgeView.isHidden = false
                subBadgeView.configure(
                    text: MiniDeckNumbers.badge(for: deck),
                    textColor: .white.withAlphaComponent(effective ? 0.6 : 0.3),
                    fillColor: .white.withAlphaComponent(0.07)
                )
            } else {
                subBadgeView.isHidden = true
            }
            mediaLabel.isHidden = newState.deckSubtitle.isEmpty
            mediaLabel.stringValue = newState.deckSubtitle
            mediaLabel.textColor = .white.withAlphaComponent(effective ? 0.38 : 0.22)
            removeButton.isHidden = true
            nameLabel.stringValue = node.displayName
        }

        if newState.isEditing {
            // The rename box takes the whole identity column; secondary badges would sit under it.
            subBadgeView.isHidden = true
            removeButton.isHidden = true
            mediaLabel.isHidden = true
        }

        nameLabel.textColor = .white.withAlphaComponent(effective ? (node.isGroup ? 0.86 : 0.92) : 0.38)

        let isOn = newState.waitingEnabled ?? node.enabled
        enabledButton.setSymbol(isOn ? "eye" : "eye.slash", pointSize: 10.5, weight: .medium)
        enabledButton.isActive = isOn
        enabledButton.toolTip = isOn ? "Visible — Click to hide" : "Hidden — Click to show"

        opacityControl.show(node.opacity)
        opacityControl.isDimmed = !effective

        if let idx = MasterLayerBlendMode.allCases.firstIndex(of: node.blendMode),
           blendPopup.indexOfSelectedItem != idx {
            blendPopup.selectItem(at: idx)
        }
        blendPopup.effectsCell?.titleColor = .white.withAlphaComponent(node.blendMode == .normal ? 0.45 : 0.88)

        alphaButton.alphaMode = node.alphaMode
        alphaButton.isDimmed = !effective

        dropBorderView.isHidden = newState.dropHighlight != .intoGroup
        insertLine.isHidden = ![.before, .after, .firstChild].contains(newState.dropHighlight)

        let wasEditing = old?.isEditing == true && old?.row.id == row.id
        if newState.isEditing && !wasEditing {
            beginEditing(editName.isEmpty ? node.displayName : editName)
        } else if !newState.isEditing {
            endEditing()
        }

        needsLayout = true
        needsDisplay = true
    }

    private static func dotColor(for layer: MasterRegularLayer) -> NSColor {
        let palette: [NSColor] = [
            NSColor(srgbRed: 0.66, green: 0.33, blue: 0.97, alpha: 1),
            NSColor(srgbRed: 0.13, green: 0.77, blue: 0.37, alpha: 1),
            NSColor(srgbRed: 0.23, green: 0.51, blue: 0.96, alpha: 1),
            NSColor(srgbRed: 0.96, green: 0.25, blue: 0.37, alpha: 1),
            NSColor(srgbRed: 0.08, green: 0.72, blue: 0.65, alpha: 1),
            NSColor(srgbRed: 0.92, green: 0.70, blue: 0.03, alpha: 1),
        ]
        if let deck = layer.source.deckNumber {
            return palette[abs(deck - 1) % palette.count]
        }
        return .white.withAlphaComponent(0.28)
    }

    @objc private func blendChanged() {
        guard !isUpdatingControls, let id = currentID else { return }
        let idx = blendPopup.indexOfSelectedItem
        guard MasterLayerBlendMode.allCases.indices.contains(idx) else { return }
        let mode = MasterLayerBlendMode.allCases[idx]
        blendPopup.effectsCell?.titleColor = .white.withAlphaComponent(mode == .normal ? 0.45 : 0.88)
        onChangeBlendMode(id, mode)
    }

    // MARK: - Inline Rename

    private func beginEditing(_ name: String) {
        renameField.stringValue = name
        nameLabel.isHidden = true
        renameBox.isHidden = false
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state?.isEditing == true else { return }
            self.window?.makeFirstResponder(self.renameField)
            self.renameField.currentEditor()?.selectAll(nil)
        }
    }

    private func endEditing() {
        guard !renameBox.isHidden else { return }
        let wasEditing = renameField.currentEditor() != nil
        renameBox.isHidden = true
        nameLabel.isHidden = false
        if wasEditing { window?.makeFirstResponder(enclosingTable) }
    }

    private var enclosingTable: NSTableView? {
        var view = superview
        while let current = view {
            if let table = current as? NSTableView { return table }
            view = current.superview
        }
        return nil
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard state?.isEditing == true else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onCommitRename(renameField.stringValue)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onCancelRename()
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard state?.isEditing == true else { return }
        onCommitRename(renameField.stringValue)
    }

    // MARK: - Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        needsDisplay = true
    }

    // MARK: - Layout & Drawing

    override func layout() {
        super.layout()
        let width = bounds.width
        let height = bounds.height
        let controlH = FXLook.controlHeight
        let controlY = round((height - controlH) / 2)

        dropBorderView.frame = bounds.insetBy(dx: 4, dy: 1)

        var right = width - Self.trailingPadding
        let alphaBtnW: CGFloat = 18
        alphaButton.frame = NSRect(
            x: right - Self.alphaWidth + round((Self.alphaWidth - alphaBtnW) / 2),
            y: controlY,
            width: alphaBtnW,
            height: controlH
        )
        right -= Self.alphaWidth + Self.controlsGap

        blendPopup.frame = NSRect(x: right - Self.blendWidth, y: controlY, width: Self.blendWidth, height: controlH)
        right -= Self.blendWidth + Self.controlsGap

        opacityControl.frame = NSRect(x: right - Self.sliderWidth, y: controlY, width: Self.sliderWidth, height: controlH)
        right -= Self.sliderWidth + Self.controlsGap

        enabledButton.frame = NSRect(x: right - Self.onOffWidth, y: controlY, width: Self.onOffWidth, height: controlH)
        let identityMaxX = enabledButton.frame.minX - Self.identityGap

        let depth = Self.indentDepth(for: state?.row.depth ?? 0)
        var x: CGFloat = 17 + CGFloat(depth) * Self.indentStep

        if !chevronButton.isHidden {
            chevronButton.frame = NSRect(x: x - 2, y: round((height - 20) / 2), width: 15, height: 20)
            x += 14
        }
        if !folderIcon.isHidden {
            folderIcon.frame = NSRect(x: x, y: round((height - 13) / 2), width: 14, height: 13)
            x += 17
        }
        if !abBadge.isHidden {
            abBadge.frame = NSRect(x: x, y: round((height - 17) / 2), width: 26, height: 17)
            x += 31
        }
        if !colorDot.isHidden {
            colorDot.frame = NSRect(x: x, y: round((height - 7) / 2), width: 7, height: 7)
            x += 12
        }

        let availableIdentity = max(0, identityMaxX - x)
        let unbounded = NSRect(x: 0, y: 0, width: 10_000, height: height)
        let editing = isShowingRenameField

        // Trailing accessories drop out (ungroup first, then the badge) rather than overlap the VIS column.
        let badgeGap: CGFloat = 4
        let removeSlot: CGFloat = 3 + 18
        var badgeWidth: CGFloat = (subBadgeView.isHidden || editing) ? 0 : subBadgeView.preferredWidth
        var showsRemove = !removeButton.isHidden && !editing
        let badgeSlot = { badgeWidth > 0 ? badgeGap + badgeWidth : 0 }
        if showsRemove && Self.minimumNameWidth + badgeSlot() + removeSlot > availableIdentity {
            showsRemove = false
        }
        if badgeWidth > 0 && Self.minimumNameWidth + badgeSlot() > availableIdentity {
            badgeWidth = 0
        }
        let reserved = badgeSlot() + (showsRemove ? removeSlot : 0)

        let nameCellSize = nameLabel.cell?.cellSize(forBounds: unbounded) ?? nameLabel.intrinsicContentSize
        let nameTextWidth = ceil(nameCellSize.width)
        let maxNameWidth = max(0, availableIdentity - reserved)
        let hasTrailing = badgeWidth > 0 || showsRemove || (!mediaLabel.isHidden && !editing)
        let shownNameWidth = (editing || !hasTrailing) ? maxNameWidth : min(nameTextWidth + 4, maxNameWidth)
        let visibleTextWidth = min(nameTextWidth, maxNameWidth)

        let labelH = ceil(nameCellSize.height)
        nameLabel.frame = NSRect(x: x - 2, y: round((height - labelH) / 2), width: shownNameWidth, height: labelH)

        // The rename box spans the identity column and always ends before the VIS button.
        let fieldH = ceil(renameField.intrinsicContentSize.height) + 4
        renameBox.frame = NSRect(x: x - 2, y: round((height - fieldH) / 2), width: max(0, identityMaxX - (x - 2)), height: fieldH)
        renameField.frame = renameBox.bounds.insetBy(dx: 4, dy: 2)

        var cursorX = x + visibleTextWidth
        if badgeWidth > 0 {
            cursorX += badgeGap
            let badgeH: CGFloat = 14
            subBadgeView.frame = NSRect(x: cursorX, y: round((height - badgeH) / 2), width: badgeWidth, height: badgeH)
            cursorX += badgeWidth
        } else {
            subBadgeView.frame = .zero
        }

        if showsRemove {
            cursorX += 3
            removeButton.frame = NSRect(x: cursorX, y: controlY, width: 18, height: controlH)
            cursorX += 18
        } else {
            removeButton.frame = .zero
        }

        if !mediaLabel.isHidden && !editing && identityMaxX - cursorX > 6 {
            cursorX += 6
            let mediaW = max(0, identityMaxX - cursorX)
            let mediaH = ceil((mediaLabel.cell?.cellSize(forBounds: unbounded) ?? mediaLabel.intrinsicContentSize).height)
            mediaLabel.frame = NSRect(x: cursorX, y: round((height - mediaH) / 2), width: mediaW, height: mediaH)
        } else {
            mediaLabel.frame = .zero
        }

        let lineInset = max(6, CGFloat(depth) * Self.indentStep + 6)
        switch state?.dropHighlight {
        case .before:
            insertLine.frame = NSRect(x: lineInset, y: 0, width: max(0, width - lineInset - 6), height: 2)
        case .after:
            insertLine.frame = NSRect(x: lineInset, y: height - 2, width: max(0, width - lineInset - 6), height: 2)
        case .firstChild:
            // One level deeper than the group header: the drop lands inside, above its current first child.
            let childInset = lineInset + Self.indentStep
            insertLine.frame = NSRect(x: childInset, y: height - 2, width: max(0, width - childInset - 6), height: 2)
        default:
            break
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let depth = Self.indentDepth(for: state?.row.depth ?? 0)
        let striped = state?.isStriped == true

        if isHovering {
            NSColor.white.withAlphaComponent(0.055).setFill()
            bounds.fill()
        } else if depth > 0 {
            (striped ? NSColor.white.withAlphaComponent(0.02) : NSColor.black.withAlphaComponent(0.22)).setFill()
            bounds.fill()
        } else if striped {
            FXLook.stripe.setFill()
            bounds.fill()
        }

        NSColor.white.withAlphaComponent(0.28).setFill()
        let top = round(bounds.midY) - 5
        for gx in [6, 10] {
            for gy in [0, 4, 8] {
                NSRect(x: CGFloat(gx), y: top + CGFloat(gy), width: 2, height: 2).fill()
            }
        }

        if depth > 0 {
            NSColor.systemOrange.withAlphaComponent(0.24).setFill()
            for level in 0..<depth {
                let guideX = 17 + CGFloat(level) * Self.indentStep + 5
                NSRect(x: guideX, y: 0, width: 1, height: bounds.height).fill()
            }
        }
    }
}
