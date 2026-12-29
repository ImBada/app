import AppKit

enum ClipsLook {
    static let background = NSColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 1)
    static let cyan = BeatClockLook.cyan
    static let orange = BeatClockLook.orange
    /// Selecting and dropping.
    static let blue = NSColor(srgbRed: 52 / 255, green: 120 / 255, blue: 246 / 255, alpha: 1)
    static let nameFont = NSFont.systemFont(ofSize: 10)

    /// One line in the middle of `rect`, cut off at its end.
    static func draw(_ text: String, font: NSFont, color: NSColor, in rect: NSRect, alignment: NSTextAlignment = .center) {
        // The tiles of a long row in a small window have no room for it.
        guard rect.width > 0 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        let height = ceil(font.ascender - font.descender)
        (text as NSString).draw(in: NSRect(x: rect.minX, y: (rect.midY - height / 2).rounded(), width: rect.width, height: height),
                                withAttributes: attributes)
    }
}

/// What a place, a tab or a deck shows while inputs are mapped.
enum ClipMappingMark: Equatable {
    case unmapped
    case mapped(String)
    case waiting

    @MainActor
    init(_ target: ClipMappingTarget, in store: MIDIMappingStore) {
        let maps = store.mappings(for: .clip(target))
        self = store.pendingClip == target ? .waiting
            : maps.isEmpty ? .unmapped : .mapped(maps.map(\.shortInput).joined(separator: " / "))
    }

    func draw(in rect: NSRect, radius: CGFloat, isHovering: Bool, font: NSFont) {
        let color: NSColor
        let text: String
        var fill: CGFloat = isHovering ? 0.22 : 0.09
        var line = (alpha: CGFloat(0.4), width: CGFloat(1))
        switch self {
        case .unmapped: (color, text) = (ClipsLook.orange, "–")
        case .mapped(let input): (color, text, fill, line.alpha) = (.systemGreen, input, isHovering ? 0.27 : 0.14, 0.6)
        case .waiting: (color, text, fill, line) = (ClipsLook.orange, "Waiting…", 0.31, (1, 2))
        }
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: line.width / 2, dy: line.width / 2), xRadius: radius, yRadius: radius)
        ClipsLook.background.withAlphaComponent(0.77).setFill()
        path.fill()
        color.withAlphaComponent(fill).setFill()
        path.fill()
        color.withAlphaComponent(line.alpha).setStroke()
        path.lineWidth = line.width
        path.stroke()
        ClipsLook.draw(text, font: font, color: .white.withAlphaComponent(self == .unmapped ? 0.66 : 1), in: rect.insetBy(dx: 3, dy: 0))
    }
}

/// A clip in the Clips window: its picture, which plays it on the press already, and its name, which
/// selects, drags and renames it. Also the place for the next one, and an empty one, of a Matrix or while
/// inputs are mapped.
@MainActor
final class ClipTileView: NSView {
    static let nameHeight: CGFloat = 15
    private static let radius: CGFloat = 4

    struct Tag: Equatable {
        let text: String
        var isOnMaster = false
        /// Of a kind of clip, not a deck.
        var isQuiet = false
    }

    struct Content: Equatable {
        enum Kind: Equatable { case clip, add, empty }
        var kind = Kind.clip
        var name = ""
        var isSelected = false
        var presence = ClipsModel.Presence.none
        var tags: [Tag] = []
        var state = ClipsModel.State.ready
        var hasNoPicture = false
        var mark: ClipMappingMark?
        var drop: Drop?
        var help: String?
    }

    /// Something dragged goes here. `text`: what that does to the clip there.
    struct Drop: Equatable { var text: String? }

    private(set) var content = Content()
    private let pictureView = NSView()
    private let overlay = Overlay()
    private let progressView = NSView()
    /// 0–1; nil without a line.
    var progress: Double? { didSet { if progress != oldValue { placeProgress() } } }

    var onPress: () -> Void = {}
    /// The name was pressed: selects.
    var onName: () -> Void = {}
    var onRename: () -> Void = {}
    var onDrag: (NSEvent) -> Void = { _ in }
    /// Where across the picture the pointer is, 0–1; nil once it is gone.
    var onHover: (Double?) -> Void = { _ in }
    var makeMenu: () -> NSMenu? = { nil }

    private var hoverArea: NSTrackingArea?
    private var isPictureHovered = false { didSet { if isPictureHovered != oldValue { redraw() } } }
    private var isNameHovered = false { didSet { if isNameHovered != oldValue { redraw() } } }
    /// Where the name was pressed, until it is let go or dragged.
    private var namePress: NSPoint?

    init() {
        super.init(frame: .zero)
        for view in [pictureView, progressView] {
            view.wantsLayer = true
            view.layerContentsRedrawPolicy = .never
        }
        pictureView.layer?.contentsGravity = .resizeAspect
        pictureView.layer?.cornerRadius = Self.radius
        pictureView.layer?.masksToBounds = true
        overlay.owner = self
        for view in [pictureView, overlay, progressView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    var pictureRect: NSRect { NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height - Self.nameHeight, 0)) }
    var nameRect: NSRect { NSRect(x: 0, y: bounds.height - Self.nameHeight, width: bounds.width, height: Self.nameHeight) }

    func show(_ content: Content, picture: CGImage?) {
        let layer = pictureView.layer
        if layer?.contents as! CGImage? !== picture { layer?.contents = picture }
        guard content != self.content else { return }
        self.content = content
        toolTip = content.help
        if content.kind != .clip { progress = nil }
        layer?.backgroundColor = content.kind == .clip ? .black : nil
        let isDimmed = content.state == .missing
        layer?.opacity = isDimmed ? 0.3 : 1
        placeProgress()
        redraw()
    }

    /// For another clip: nothing of the last one stays.
    func reset() {
        progress = nil
        namePress = nil
        isPictureHovered = false
        isNameHovered = false
    }

    private func redraw() { overlay.needsDisplay = true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pictureView.frame = pictureRect
        overlay.frame = bounds
        placeProgress()
        CATransaction.commit()
        redraw()
    }

    private func placeProgress() {
        var value = progress
        var color = content.presence == .onMaster ? ClipsLook.cyan : .white.withAlphaComponent(0.7)
        if case .downloading(let fraction?) = content.state { (value, color) = (fraction, .white.withAlphaComponent(0.7)) }
        guard let value, content.mark == nil else { return progressView.isHidden = true }
        progressView.isHidden = false
        progressView.layer?.backgroundColor = color.cgColor
        let picture = pictureRect
        progressView.frame = NSRect(x: 2, y: picture.maxY - 5, width: max((picture.width - 4) * value, 0), height: 3)
    }

    // MARK: Pointer

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { NSApp.isActive }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    private func point(of event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        let point = point(of: event)
        let wasHovered = isPictureHovered
        isPictureHovered = pictureRect.contains(point)
        isNameHovered = content.kind == .clip && nameRect.contains(point)
        if isPictureHovered {
            onHover(min(max(point.x / max(bounds.width, 1), 0), 1))
        } else if wasHovered {
            onHover(nil)
        }
    }

    override func mouseExited(with event: NSEvent) {
        isPictureHovered = false
        isNameHovered = false
        onHover(nil)
    }

    override func mouseDown(with event: NSEvent) {
        namePress = nil
        if event.opensContextMenu { return showMenu(event) }
        let point = point(of: event)
        if pictureRect.contains(point) { return onPress() }
        guard content.kind == .clip else { return }
        onName()
        if event.clickCount == 2 { onRename() } else { namePress = point }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let namePress else { return }
        let point = point(of: event)
        guard hypot(point.x - namePress.x, point.y - namePress.y) >= 4 else { return }
        self.namePress = nil
        onDrag(event)
    }

    override func mouseUp(with event: NSEvent) { namePress = nil }
    override func rightMouseDown(with event: NSEvent) { showMenu(event) }

    private func showMenu(_ event: NSEvent) {
        guard let menu = makeMenu() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// As it looks, to drag.
    var dragImage: NSImage? {
        guard let picture = pictureView.layer?.contents else { return nil }
        return NSImage(cgImage: picture as! CGImage, size: .zero)
    }

    // MARK: Drawing

    private final class Overlay: NSView {
        weak var owner: ClipTileView?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) { owner?.drawOverlay() }
    }

    private func outline(_ color: NSColor, width: CGFloat) {
        let path = NSBezierPath(roundedRect: pictureRect.insetBy(dx: width / 2, dy: width / 2), xRadius: Self.radius, yRadius: Self.radius)
        path.lineWidth = width
        color.setStroke()
        path.stroke()
    }

    private func drawOverlay() {
        let picture = pictureRect
        switch content.kind {
        case .empty:
            if content.mark == nil {
                NSColor.white.withAlphaComponent(isPictureHovered ? 0.06 : 0.025).setFill()
                NSBezierPath(roundedRect: picture, xRadius: Self.radius, yRadius: Self.radius).fill()
            }
            if content.isSelected { outline(ClipsLook.blue, width: 1.5) } else { outline(.white.withAlphaComponent(0.07), width: 1) }
        case .add:
            outline(.white.withAlphaComponent(isPictureHovered ? 0.25 : 0.11), width: 1)
            SymbolImageCache.draw("plus", pointSize: 13, weight: .medium, color: .white.withAlphaComponent(isPictureHovered ? 1 : 0.38),
                                  centeredIn: picture, scale: window?.backingScaleFactor ?? 2)
        case .clip:
            drawName()
            guard content.mark == nil else { break }
            drawState(in: picture)
            drawTags(in: picture)
            switch content.presence {
            case .none: outline(.white.withAlphaComponent(isPictureHovered ? 0.3 : 0.1), width: 1)
            case .open: outline(.white, width: 1.5)
            case .onMaster: outline(ClipsLook.cyan, width: 2)
            }
        }
        content.mark?.draw(in: picture, radius: Self.radius, isHovering: isPictureHovered, font: .systemFont(ofSize: 9.5, weight: .semibold))
        guard let drop = content.drop else { return }
        if let text = drop.text {
            NSColor(srgbRed: 0.08, green: 0.2, blue: 0.48, alpha: 0.8).setFill()
            NSBezierPath(roundedRect: picture, xRadius: Self.radius, yRadius: Self.radius).fill()
            ClipsLook.draw(text, font: .systemFont(ofSize: 11, weight: .bold), color: .white, in: picture)
        }
        outline(ClipsLook.blue, width: 2)
    }

    private func drawState(in rect: NSRect) {
        let text: String
        switch content.state {
        case .ready:
            guard content.hasNoPicture else { return }
            text = "No Picture"
        case .missing: text = "Missing"
        case .downloading(let fraction): text = fraction.map { "\(Int($0 * 100))%" } ?? "Downloading…"
        case .failed: text = "Failed"
        }
        ClipsLook.draw(text, font: .systemFont(ofSize: 11, weight: .semibold), color: .white.withAlphaComponent(0.82), in: rect.insetBy(dx: 4, dy: 0))
    }

    private func drawTags(in rect: NSRect) {
        var x = rect.minX + 4
        for tag in content.tags {
            let font = NSFont.systemFont(ofSize: 9.5, weight: .heavy)
            let width = ceil((tag.text as NSString).size(withAttributes: [.font: font]).width) + 8
            guard x + width <= rect.maxX - 4 else { return }
            let box = NSRect(x: x, y: rect.minY + 4, width: width, height: 14)
            (tag.isQuiet ? NSColor.black.withAlphaComponent(0.67) : tag.isOnMaster ? ClipsLook.cyan : NSColor(white: 0.89, alpha: 1)).setFill()
            NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
            ClipsLook.draw(tag.text, font: font, color: tag.isQuiet ? .white.withAlphaComponent(0.78) : NSColor(white: 0.07, alpha: 1), in: box)
            x += width + 3
        }
    }

    private func drawName() {
        let rect = nameRect
        if content.isSelected || isNameHovered {
            (content.isSelected ? ClipsLook.blue : .white.withAlphaComponent(0.09)).setFill()
            NSBezierPath(roundedRect: rect.offsetBy(dx: 0, dy: 1), xRadius: 3, yRadius: 3).fill()
        }
        let isBright = content.isSelected || isNameHovered || content.presence != .none
        ClipsLook.draw(content.name, font: ClipsLook.nameFont, color: .white.withAlphaComponent(isBright ? 1 : 0.63),
                       in: rect.insetBy(dx: 2, dy: 0).offsetBy(dx: 0, dy: 1), alignment: .left)
    }
}
