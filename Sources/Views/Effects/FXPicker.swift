import AppKit
import Carbon.HIToolbox

/// The Add popover: every effect as a preview on the same sample image, in a
/// section per category. Focus stays in the search field: the arrows move the
/// selection, Return adds it, Escape clears the search and then closes, and
/// ⌘1–⌘7 pick a category chip. An effect that moves plays a short loop. The
/// sections scroll under the search field and the chips.
final class FXPicker: NSViewController, NSSearchFieldDelegate {
    enum Filter: Equatable {
        case all
        case category(FXDefinition.Category)
    }

    static let width: CGFloat = 600
    static let columns = 6
    private static let margin: CGFloat = 12
    private static let tileGap: CGFloat = 6
    private static let sectionGap: CGFloat = 9
    private static let headerHeight: CGFloat = 16
    private static let headerGap: CGFloat = 4
    private static let bottomGap: CGFloat = 8
    /// The most the popover shows of the sections before they scroll. It ends
    /// partway through a row, so that the list looks like it goes on.
    static let maxListHeight: CGFloat = 445
    static var tileWidth: CGFloat {
        floor((width - 2 * margin - CGFloat(columns - 1) * tileGap) / CGFloat(columns))
    }

    private let search = NSSearchField()
    private let scroll = NSScrollView()
    private let body = FXPickerBody()
    private let empty = NSTextField(labelWithString: "No matching effects")
    private let footer = NSTextField(labelWithString: "")
    private let footerLine = NSView()
    private(set) var chips: [(filter: Filter, chip: FXPickerChip)] = []
    private var headers: [FXDefinition.Category: FXPickerHeader] = [:]
    private(set) var tiles: [String: FXPickerTile] = [:]
    private let counts: [String: Int]
    private let choose: (FXDefinition) -> Void
    private let dismiss: () -> Void
    private(set) var filter: Filter = .all
    /// In the order shown.
    private(set) var visible: [FXDefinition] = []
    private(set) var selected: FXDefinition?
    private var motionFrames: [String: [CGImage]] = [:]
    /// After an arrow key, until the pointer moves or scrolls the list: the
    /// list scrolling under a resting pointer must not take the selection.
    private var ignoresRestingPointer = false
    private var scrollObserver: NSObjectProtocol?

    /// `chain` gives each effect's "×n" count.
    init(chain: FXChain, choose: @escaping (FXDefinition) -> Void, dismiss: @escaping () -> Void) {
        var counts: [String: Int] = [:]
        for effect in chain.effects { counts[effect.kindID, default: 0] += 1 }
        self.counts = counts
        self.choose = choose
        self.dismiss = dismiss
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
    }

    override func loadView() {
        let root = FXPickerRoot()
        root.onCommandDigit = { [weak self] digit in self?.pickChip(digit - 1) ?? false }
        view = root
        search.placeholderString = "Search effects"
        search.controlSize = .small
        search.font = .systemFont(ofSize: 11)
        search.delegate = self
        empty.font = .systemFont(ofSize: 12, weight: .medium)
        empty.textColor = .white.withAlphaComponent(0.4)
        empty.alignment = .center
        footerLine.wantsLayer = true
        footerLine.layer?.backgroundColor = FXLook.hairline.cgColor
        footer.font = .systemFont(ofSize: 10)
        footer.textColor = .white.withAlphaComponent(0.45)
        footer.stringValue = "←→↑↓ Move     ↩ Add     ⌘1–⌘\(FXDefinition.Category.allCases.count + 1) Filter     ×1 Already in this chain"
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = body
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification, object: scroll, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.ignoresRestingPointer = false }
        }
        [search, scroll, footerLine, footer].forEach { root.addSubview($0) }
        body.addSubview(empty)

        let filters: [Filter] = [.all] + FXDefinition.Category.allCases.map(Filter.category)
        chips = filters.map { filter in
            let chip = FXPickerChip(title: Self.title(of: filter))
            chip.onPress = { [weak self] in self?.setFilter(filter) }
            root.addSubview(chip)
            return (filter, chip)
        }
        for category in FXDefinition.Category.allCases {
            let header = FXPickerHeader(title: category.rawValue)
            headers[category] = header
            body.addSubview(header)
        }
        for definition in FXDefinition.all {
            let tile = FXPickerTile(name: definition.displayName, count: counts[definition.id] ?? 0,
                                    image: NSImage(named: Self.previewName(of: definition)))
            tile.onHover = { [weak self] moved in self?.hover(definition, moved: moved) }
            tile.onPress = { [weak self] in self?.choose(definition) }
            tiles[definition.id] = tile
            body.addSubview(tile)
        }
        // The popover keeps the size of the full list, so typing never moves it.
        root.frame.size = NSSize(width: Self.width, height: layout(fullHeight: true))
        preferredContentSize = root.frame.size
        update()
        FXPreviewMotions.load { [weak self] frames in self?.show(motions: frames) }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(search)
        // Loops decoded for an earlier picker started before the popover
        // showed. Start them again in their window.
        playMotions()
        scroll.flashScrollers()
    }

    /// The asset catalog's name for an effect's preview. FXPreviewsTests draws them.
    nonisolated static func previewName(of definition: FXDefinition) -> String { "FXPreview-\(definition.id)" }

    /// The asset catalog's name for an animated effect's `previewLoop`, its frames side by
    /// side from the left. FXPreviewsTests draws them.
    nonisolated static func motionName(of definition: FXDefinition) -> String { "FXPreviewMotion-\(definition.id)" }

    /// The loops' frames, by ID.
    func show(motions frames: [String: [CGImage]]) {
        motionFrames = frames
        playMotions()
    }

    private func playMotions() {
        for (id, frames) in motionFrames {
            guard let loop = FXDefinition.byID[id]?.previewLoop else { continue }
            tiles[id]?.playMotion(frames, duration: loop.duration)
        }
    }

    #if VJDECK_TESTING
    var searchField: NSSearchField { search }
    #endif

    // MARK: - Filtering

    private static func title(of filter: Filter) -> String {
        switch filter {
        case .all: return "All"
        case .category(let category): return category.rawValue
        }
    }

    /// Not localized: the names are English, whatever the system language.
    static let matching: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    private var query: String { search.stringValue.trimmingCharacters(in: .whitespaces) }

    private func matches(_ definition: FXDefinition) -> Bool {
        query.isEmpty || definition.displayName.range(of: query, options: Self.matching) != nil
    }

    func setFilter(_ filter: Filter) {
        self.filter = filter
        update()
    }

    private func pickChip(_ index: Int) -> Bool {
        guard chips.indices.contains(index) else { return false }
        setFilter(chips[index].filter)
        return true
    }

    private func update() {
        let found = FXDefinition.all.filter(matches)
        for (filter, chip) in chips {
            let count = found.count(where: { definition in
                if case .category(let category) = filter { return definition.category == category }
                return true
            })
            chip.set(count: count, isOn: filter == self.filter)
        }
        visible = found.filter { definition in
            if case .category(let category) = filter { return definition.category == category }
            return true
        }
        for definition in FXDefinition.all {
            tiles[definition.id]?.set(match: visible.contains { $0.id == definition.id } ? query : nil)
        }
        if let selected, visible.contains(where: { $0.id == selected.id }) {
            select(selected)
        } else {
            select(visible.first)
        }
        _ = layout(fullHeight: false)
        revealSelection()
    }

    // MARK: - Layout

    /// Lays out the shown sections and returns the popover's height. With
    /// `fullHeight`, it measures every effect instead, unfiltered.
    private func layout(fullHeight: Bool) -> CGFloat {
        let width = Self.width
        let margin = Self.margin
        search.frame = NSRect(x: margin, y: 10, width: width - 2 * margin, height: 22)
        var x = margin
        for (_, chip) in chips {
            chip.frame = NSRect(x: x, y: 40, width: chip.fittingWidth, height: 20)
            x = chip.frame.maxX + 6
        }
        let shown = fullHeight ? FXDefinition.all : visible
        let tileWidth = Self.tileWidth
        var y: CGFloat = 0
        for category in FXDefinition.Category.allCases {
            let members = shown.filter { $0.category == category }
            let header = headers[category]
            header?.isHidden = members.isEmpty
            guard !members.isEmpty else { continue }
            if y > 0 { y += Self.sectionGap }
            header?.set(count: members.count)
            header?.frame = NSRect(x: margin, y: y, width: width - 2 * margin, height: Self.headerHeight)
            y += Self.headerHeight + Self.headerGap
            for (index, definition) in members.enumerated() {
                let column = index % Self.columns
                if index > 0 && column == 0 { y += FXPickerTile.height + Self.tileGap }
                tiles[definition.id]?.frame = NSRect(x: margin + CGFloat(column) * (tileWidth + Self.tileGap), y: y,
                                                     width: tileWidth, height: FXPickerTile.height)
            }
            y += FXPickerTile.height
        }
        if !fullHeight {
            let ids = Set(shown.map(\.id))
            for (id, tile) in tiles { tile.isHidden = !ids.contains(id) }
        }
        y += Self.bottomGap
        let listTop: CGFloat = 68
        let listHeight = fullHeight ? min(y, Self.maxListHeight) : scroll.frame.height
        scroll.frame = NSRect(x: 0, y: listTop, width: width, height: listHeight)
        body.frame = NSRect(x: 0, y: 0, width: width, height: max(y, listHeight))
        empty.isHidden = !shown.isEmpty
        empty.frame = NSRect(x: 0, y: listHeight / 2 - 10, width: width, height: 20)
        let footerTop = listTop + listHeight
        footerLine.frame = NSRect(x: margin, y: footerTop, width: width - 2 * margin, height: 1)
        footer.frame = NSRect(x: margin, y: footerTop + 8, width: width - 2 * margin, height: 14)
        return footer.frame.maxY + 8
    }

    // MARK: - Selection

    private func select(_ definition: FXDefinition?) {
        selected = definition
        for (id, tile) in tiles { tile.isSelected = id == definition?.id }
    }

    /// `moved` is false when the pointer only came to be over the tile, as
    /// when the list scrolls.
    private func hover(_ definition: FXDefinition, moved: Bool) {
        if moved { ignoresRestingPointer = false }
        guard !ignoresRestingPointer, selected?.id != definition.id else { return }
        select(definition)
    }

    /// Scrolls just enough to show the selected tile, with room above it for
    /// its category's header.
    private func revealSelection() {
        guard let selected, let frame = tiles[selected.id]?.frame else { return }
        let above = Self.headerHeight + Self.headerGap
        body.scrollToVisible(NSRect(x: frame.minX, y: frame.minY - above, width: frame.width,
                                    height: above + frame.height + Self.bottomGap))
    }

    private enum Direction { case left, right, up, down }

    private func move(_ direction: Direction) {
        ignoresRestingPointer = true
        defer { revealSelection() }
        guard let current = selected, let index = visible.firstIndex(where: { $0.id == current.id }),
              let frame = tiles[current.id]?.frame else { return select(visible.first) }
        switch direction {
        case .left: select(visible[max(0, index - 1)])
        case .right: select(visible[min(visible.count - 1, index + 1)])
        case .up, .down:
            // The nearest row above or below, then the tile closest in x.
            let rows = visible.compactMap { definition in tiles[definition.id].map { (definition, $0.frame) } }
            let candidates = rows.filter { direction == .down ? $0.1.minY > frame.minY : $0.1.minY < frame.minY }
            let rowY = direction == .down ? candidates.map(\.1.minY).min() : candidates.map(\.1.minY).max()
            guard let rowY else { return }
            let row = candidates.filter { $0.1.minY == rowY }
            if let nearest = row.min(by: { abs($0.1.midX - frame.midX) < abs($1.1.midX - frame.midX) }) {
                select(nearest.0)
            }
        }
    }

    // MARK: - Search field

    func controlTextDidChange(_ obj: Notification) { update() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            if let selected { choose(selected) }
        case #selector(NSResponder.moveLeft(_:)): move(.left)
        case #selector(NSResponder.moveRight(_:)): move(.right)
        case #selector(NSResponder.moveUp(_:)): move(.up)
        case #selector(NSResponder.moveDown(_:)): move(.down)
        case #selector(NSResponder.cancelOperation(_:)):
            if search.stringValue.isEmpty {
                dismiss()
            } else {
                search.stringValue = ""
                update()
            }
        default:
            return false
        }
        return true
    }
}

/// Takes ⌘1–⌘9 before the menu bar does, while the popover is key.
private final class FXPickerRoot: NSView {
    var onCommandDigit: (Int) -> Bool = { _ in false }
    override var isFlipped: Bool { true }

    /// The number row by key, so that layouts which type symbols there
    /// without Shift, like AZERTY, work too. The keypad types digits anywhere.
    private static let numberRow: [Int: Int] = [
        kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3, kVK_ANSI_4: 4, kVK_ANSI_5: 5,
        kVK_ANSI_6: 6, kVK_ANSI_7: 7, kVK_ANSI_8: 8, kVK_ANSI_9: 9,
    ]

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Caps Lock and the keypad leave the shortcut alone.
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           let digit = Self.numberRow[Int(event.keyCode)] ?? event.charactersIgnoringModifiers.flatMap(Int.init),
           (1...9).contains(digit), onCommandDigit(digit) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class FXPickerBody: NSView {
    override var isFlipped: Bool { true }
}

/// A category filter: a pill with the category and how many effects match.
final class FXPickerChip: RoundedControlButton {
    private let name: String
    private(set) var count = 0
    private(set) var isOn = false

    init(title: String) {
        name = title
        super.init(frame: .zero)
        bordersInside = true
        borderWidth = 0
        borderColor = .clear
        cornerRadius = 10
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    var fittingWidth: CGFloat { ceil(attributedTitle.size().width) + 20 }

    func set(count: Int, isOn: Bool) {
        guard count != self.count || isOn != self.isOn || attributedTitle.length == 0 else { return }
        self.count = count
        self.isOn = isOn
        refresh()
    }

    override func hoverDidChange() { refresh() }

    private func refresh() {
        let dim = count == 0 && !isOn
        let title = NSMutableAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: isOn ? .semibold : .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(dim ? 0.3 : isOn ? 1 : 0.75),
        ])
        title.append(NSAttributedString(string: "  \(count)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(dim ? 0.2 : 0.45),
        ]))
        attributedTitle = title
        if isOn {
            fillColor = NSColor.systemCyan.withAlphaComponent(0.22)
        } else {
            fillColor = .white.withAlphaComponent(isHovering && !dim ? 0.10 : 0.06)
        }
    }
}

/// A category's title and count, then a hairline to the right edge.
private final class FXPickerHeader: NSView {
    private let label = NSTextField(labelWithString: "")
    private let line = NSView()
    private let title: String

    init(title: String) {
        self.title = title
        super.init(frame: .zero)
        line.wantsLayer = true
        line.layer?.backgroundColor = FXLook.hairline.cgColor
        addSubview(label)
        addSubview(line)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(count: Int) {
        let text = NSMutableAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.72),
        ])
        text.append(NSAttributedString(string: "  \(count)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.45),
        ]))
        label.attributedStringValue = text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = ceil(label.attributedStringValue.size().width) + 4
        label.frame = NSRect(x: 2, y: 0, width: width, height: bounds.height)
        line.frame = NSRect(x: label.frame.maxX + 6, y: floor(bounds.midY), width: max(0, bounds.width - label.frame.maxX - 6), height: 1)
    }
}

/// One effect: its preview, name and how many the chain already has. Without
/// a preview, it shows a dark placeholder.
final class FXPickerTile: NSView {
    static let height: CGFloat = 72
    private static let inset: CGFloat = 3

    /// With whether the pointer itself moved.
    var onHover: (Bool) -> Void = { _ in }
    var onPress: () -> Void = {}
    let image: NSImage?
    var isSelected = false {
        didSet { if isSelected != oldValue { refresh() } }
    }
    private let name: String
    private let preview = FXPickerPreview()
    private let label = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private var hoverArea: NSTrackingArea?
    override var isFlipped: Bool { true }

    init(name: String, count: Int, image: NSImage?) {
        self.name = name
        self.image = image
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        preview.tile = self
        label.lineBreakMode = .byTruncatingTail
        badge.isHidden = count == 0
        badge.stringValue = "×\(count)"
        badge.font = .systemFont(ofSize: 9, weight: .bold)
        badge.textColor = .white
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        badge.layer?.cornerRadius = 4
        [preview, label, badge].forEach { addSubview($0) }
        set(match: nil)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    #if VJDECK_TESTING
    var badgeText: String? { badge.isHidden ? nil : badge.stringValue }
    var isPlayingMotion: Bool { preview.isPlaying }
    #endif

    func playMotion(_ frames: [CGImage], duration: TimeInterval) { preview.play(frames, duration: duration) }

    /// Highlights the part of the name that matches the search.
    func set(match query: String?) {
        let text = NSMutableAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.white.withAlphaComponent(0.88),
        ])
        if let query, !query.isEmpty,
           let range = name.range(of: query, options: FXPicker.matching) {
            text.addAttributes([.foregroundColor: NSColor.systemCyan, .font: NSFont.systemFont(ofSize: 11, weight: .bold)],
                               range: NSRange(range, in: name))
        }
        label.attributedStringValue = text
    }

    override func layout() {
        super.layout()
        let inset = Self.inset
        let width = bounds.width - 2 * inset
        preview.frame = NSRect(x: inset, y: inset, width: width, height: round(width * 9 / 16))
        label.frame = NSRect(x: inset + 1, y: preview.frame.maxY + 4, width: width - 2, height: 14)
        let badgeWidth = ceil(badge.attributedStringValue.size().width) + 8
        badge.frame = NSRect(x: preview.frame.maxX - badgeWidth - 3, y: preview.frame.minY + 3, width: badgeWidth, height: 13)
    }

    private func refresh() {
        layer?.backgroundColor = isSelected ? NSColor.systemCyan.withAlphaComponent(0.16).cgColor : nil
        layer?.borderWidth = isSelected ? 1.5 : 0
        layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.75).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    /// A hidden tile keeps its tracking area and its old place under the shown ones.
    override func mouseEntered(with event: NSEvent) {
        if !isHidden { onHover(false) }
    }
    override func mouseMoved(with event: NSEvent) {
        if !isHidden { onHover(true) }
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        // Not the part of the tile scrolled out of the list, under the footer or the chips.
        if visibleRect.contains(convert(event.locationInWindow, from: nil)) { onPress() }
    }
}

/// A checkerboard under the preview, for effects that make it transparent,
/// with the preview scaled to fill.
private final class FXPickerPreview: NSView {
    weak var tile: FXPickerTile?
    /// Over the still, once its loop plays. Core Animation steps the frames.
    private var motion: CALayer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    private(set) var isPlaying = false

    func play(_ frames: [CGImage], duration: TimeInterval) {
        guard let host = layer, let first = frames.first else { return }
        let motion = self.motion ?? CALayer()
        if self.motion == nil {
            motion.contentsGravity = .resize
            motion.cornerRadius = 4
            motion.masksToBounds = true
            host.addSublayer(motion)
            self.motion = motion
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        motion.frame = bounds
        motion.contents = first
        CATransaction.commit()
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = frames
        animation.keyTimes = (0...frames.count).map { NSNumber(value: Double($0) / Double(frames.count)) }
        animation.calculationMode = .discrete
        animation.duration = duration
        animation.repeatCount = .infinity
        motion.add(animation, forKey: "motion")
        isPlaying = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        motion?.frame = bounds
        CATransaction.commit()
    }
    private static let checker: NSColor = {
        let size = 8
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSColor(white: 0.2, alpha: 1).setFill()
            rect.fill()
            NSColor(white: 0.32, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: size / 2, height: size / 2).fill()
            NSRect(x: size / 2, y: size / 2, width: size / 2, height: size / 2).fill()
            return true
        }
        return NSColor(patternImage: image)
    }()

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
        path.addClip()
        guard let image = tile?.image else {
            NSColor.white.withAlphaComponent(0.06).setFill()
            bounds.fill()
            return
        }
        Self.checker.setFill()
        bounds.fill()
        NSGraphicsContext.current?.cgContext.interpolationQuality = .high
        image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
    }
}

/// Each moving effect's preview loop, decoded off the main thread when a
/// picker first opens, then kept for the next one.
@MainActor
enum FXPreviewMotions {
    private static var frames: [String: [CGImage]]?
    private static var waiting: [([String: [CGImage]]) -> Void] = []

    /// Calls `ready` with the loops by ID, at once if they are decoded.
    static func load(_ ready: @escaping ([String: [CGImage]]) -> Void) {
        if let frames { return ready(frames) }
        waiting.append(ready)
        guard waiting.count == 1 else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = decode()
            Task { @MainActor in
                frames = loaded
                let callbacks = waiting
                waiting = []
                for ready in callbacks { ready(loaded) }
            }
        }
    }

    nonisolated private static func decode() -> [String: [CGImage]] {
        var loaded: [String: [CGImage]] = [:]
        for definition in FXDefinition.all {
            guard let loop = definition.previewLoop,
                  let strip = NSImage(named: FXPicker.motionName(of: definition))?
                      .cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let width = strip.width / loop.frames
            let frames = (0..<loop.frames).compactMap { index in
                strip.cropping(to: CGRect(x: index * width, y: 0, width: width, height: strip.height)).flatMap(decoded)
            }
            if frames.count == loop.frames { loaded[definition.id] = frames }
        }
        return loaded
    }

    /// Drawn into memory once, so that Core Animation never decodes a frame
    /// on the main thread.
    nonisolated private static func decoded(_ image: CGImage) -> CGImage? {
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}
