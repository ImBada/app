import AppKit
import Combine

/// A button without the system's bezel, on a rounded background that brightens under the pointer.
class RoundedControlButton: NSButton {
    static let defaultSize = NSSize(width: 32, height: 26)

    var onPress: () -> Void = {}
    private(set) var isHovering = false
    private var hoverArea: NSTrackingArea?

    var fillColor: NSColor = .white.withAlphaComponent(0.06) { didSet { needsDisplay = true } }
    var borderColor: NSColor = .white.withAlphaComponent(0.08) { didSet { needsDisplay = true } }
    var borderWidth: CGFloat = 1 { didSet { needsDisplay = true } }
    var cornerRadius: CGFloat = 5 { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        // Disabled buttons dim the way their SwiftUI counterparts did, not the cell's way.
        (cell as? NSButtonCell)?.imageDimsWhenDisabled = false
        focusRingType = .none
        refusesFirstResponder = true
        target = self
        action = #selector(press)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { Self.defaultSize }

    /// SwiftUI strokes a border on the frame's edge, half outside it, so the view reaches
    /// this far past the frame it is placed in to draw that half.
    static let outset: CGFloat = 1

    /// Strokes the border inside the shape, as a SwiftUI `strokeBorder` does, instead of on its edge.
    /// The button then draws nothing past its frame.
    var bordersInside = false {
        didSet { needsDisplay = true }
    }

    private var shapeOutset: CGFloat { bordersInside ? 0 : Self.outset }

    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: shapeOutset, left: shapeOutset, bottom: shapeOutset, right: shapeOutset)
    }

    /// Places the button so its rounded shape fills `rect`, as a SwiftUI frame would.
    func place(in rect: NSRect) {
        frame = rect.insetBy(dx: -shapeOutset, dy: -shapeOutset)
    }

    /// The rounded shape: the frame the button was placed in.
    var shapeRect: NSRect { bounds.insetBy(dx: shapeOutset, dy: shapeOutset) }

    private struct Symbol: Equatable {
        let name: String
        let pointSize: CGFloat
        let weight: NSFont.Weight
    }
    private var symbol: Symbol?

    /// The SF Symbol shown in the middle, if any.
    var symbolName: String? { symbol?.name }

    /// Whether the symbol is centered on its alignment width, as SwiftUI does, or on its
    /// image width, as an AppKit button does.
    var centersSymbolOnAlignmentWidth = true { didSet { needsDisplay = true } }

    /// Whether the symbol dims while the button is held, as a plain SwiftUI button's label does.
    var dimsSymbolWhilePressed = true

    /// Turns the symbol a quarter turn about the button's middle, e.g. `ellipsis` into "⋮".
    var rotatesSymbolQuarterTurn = false { didSet { needsDisplay = true } }

    /// How opaque the button is while disabled: a disabled SwiftUI button draws at half opacity.
    var disabledAlpha: CGFloat = 0.5 {
        didSet { if !isEnabled { alphaValue = disabledAlpha } }
    }

    override var isEnabled: Bool {
        didSet { alphaValue = isEnabled ? 1 : disabledAlpha }
    }

    override var contentTintColor: NSColor? {
        didSet { if symbol != nil { needsDisplay = true } }
    }

    /// Shows an SF Symbol in the middle, in `contentTintColor`. The button draws it itself:
    /// NSButton centers a symbol on its image width, half a point off where SwiftUI puts it.
    func setSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular) {
        let symbol = Symbol(name: name, pointSize: pointSize, weight: weight)
        guard symbol != self.symbol else { return }
        self.symbol = symbol
        image = nil
        imagePosition = .noImage
        title = ""
        needsDisplay = true
    }

    /// Shows text in the middle.
    func setText(_ text: String, font: NSFont, color: NSColor = .labelColor) {
        symbol = nil
        image = nil
        imagePosition = .noImage
        attributedTitle = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    }

    /// Shows two small lines in the middle.
    func setLines(_ first: String, _ second: String, color: NSColor) {
        setText("", font: .systemFont(ofSize: 8))
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        (style.minimumLineHeight, style.maximumLineHeight) = (9, 9)
        (cell as? NSButtonCell)?.wraps = true
        attributedTitle = NSAttributedString(string: first + "\n" + second, attributes: [
            .font: NSFont.systemFont(ofSize: 8, weight: .bold), .foregroundColor: color, .paragraphStyle: style,
        ])
    }

    @objc private func press() {
        pressed()
        // A click can move or hide the button, or run a modal panel that swallows the pointer
        // leaving: none of those tell the button the pointer is gone.
        updateHoverFromPointer()
    }

    /// What a click does; subclasses that act differently override it.
    func pressed() { onPress() }

    /// Called when the hover state changes.
    func hoverDidChange() {}

    /// Reads again whether the pointer is over the button: while a menu tracks the mouse the
    /// button never hears it leave.
    func updateHoverFromPointer() {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        // The visible part alone can reach past the bounds.
        let inside = !isHiddenOrHasHiddenAncestor && bounds.contains(point) && visibleRect.contains(point)
        guard inside != isHovering else { return }
        isHovering = inside
        hoverDidChange()
    }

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
        // A button that moved out from under a still pointer gets no exit from the new area.
        if isHovering { updateHoverFromPointer() }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        hoverDidChange()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        hoverDidChange()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A button removed while hovered never hears the pointer leave.
        if window == nil, isHovering {
            isHovering = false
            hoverDidChange()
        }
    }

    /// Hidden, directly or with an ancestor, the button never hears the pointer leave either.
    override func viewDidHide() {
        super.viewDidHide()
        guard isHovering else { return }
        isHovering = false
        hoverDidChange()
    }

    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        if let symbol {
            let color = (contentTintColor ?? .labelColor).usingColorSpace(.sRGB) ?? .labelColor
            let dims = isHighlighted && dimsSymbolWhilePressed
            let scale = window?.backingScaleFactor ?? 2
            if rotatesSymbolQuarterTurn {
                // About the middle on a device pixel, so the turned symbol stays on pixels.
                let center = NSPoint(x: (bounds.midX * scale).rounded() / scale, y: (bounds.midY * scale).rounded() / scale)
                NSGraphicsContext.saveGraphicsState()
                let turn = NSAffineTransform()
                turn.translateX(by: center.x, yBy: center.y)
                turn.rotate(byDegrees: 90)
                turn.translateX(by: -center.x, yBy: -center.y)
                turn.concat()
            }
            // A turned symbol centers its whole image: an alignment offset would turn into a
            // vertical one off the pixel grid.
            SymbolImageCache.draw(symbol.name, pointSize: symbol.pointSize, weight: symbol.weight,
                                  color: dims ? color.withAlphaComponent(color.alphaComponent * 0.73) : color,
                                  centeredIn: bounds, scale: scale,
                                  onAlignmentWidth: centersSymbolOnAlignmentWidth && !rotatesSymbolQuarterTurn)
            if rotatesSymbolQuarterTurn { NSGraphicsContext.restoreGraphicsState() }
        }
        super.draw(dirtyRect)
    }

    /// The background filling the shape and the border centered on its edge.
    func drawShape() {
        let inset = bordersInside ? borderWidth / 2 : 0
        let path = NSBezierPath(roundedRect: shapeRect.insetBy(dx: inset, dy: inset), xRadius: cornerRadius, yRadius: cornerRadius)
        fillColor.setFill()
        path.fill()
        guard borderWidth > 0 else { return }
        path.lineWidth = borderWidth
        borderColor.setStroke()
        path.stroke()
    }
}

/// The borderless toolbar button's look, one set of numbers for the Web Browser's SwiftUI
/// toolbar (`WebBrowserToolbarButtonStyle`) and the deck's AppKit title row (`ToolbarControlButton`).
enum ToolbarButtonLook {
    static let width: CGFloat = 28
    /// The gap between neighboring buttons.
    static let spacing: CGFloat = 2
    /// Also the Web Browser chrome's corner radius, for its address bar and tabs.
    static let cornerRadius: CGFloat = 8
    /// White icon opacity: enabled and disabled. An active button's icon takes its active color.
    static let iconAlpha: CGFloat = 0.86
    static let disabledIconAlpha: CGFloat = 0.28
    /// White highlight opacity under the pointer, and while pressed or its menu is open.
    static let hoverFillAlpha: CGFloat = 0.10
    static let pressedFillAlpha: CGFloat = 0.18
    /// Active color highlight opacity, at rest and under the pointer.
    static let activeFillAlpha: CGFloat = 0.16
    static let activeHoverFillAlpha: CGFloat = 0.24
    /// White fill opacity of a control whose label is text (a pill), at rest and under the pointer.
    static let pillFillAlpha: CGFloat = 0.06
    static let pillHoverFillAlpha: CGFloat = 0.12
}

/// A borderless icon button, as in the Web Browser's toolbar: nothing behind the icon at rest,
/// a rounded highlight under the pointer and while pressed or its menu or popover is open, and
/// the active color while on. For buttons that can't be mapped to MIDI, OSC or keys; mappable
/// ones keep their bordered look.
class ToolbarControlButton: RoundedControlButton, NSMenuDelegate, NSPopoverDelegate {
    /// The deck's size; the Playlist window uses smaller ones.
    static let size = NSSize(width: ToolbarButtonLook.width, height: 26)
    /// Its owner lays it out again when a subclass changes this.
    var size: NSSize {
        didSet { if size != oldValue { invalidateIntrinsicContentSize() } }
    }

    var activeColor: NSColor = .systemCyan {
        didSet { if activeColor != oldValue { refresh() } }
    }
    var isActive = false {
        didSet { if isActive != oldValue { refresh() } }
    }
    /// The icon's color while enabled and not active, in place of the toolbar's white, e.g. red for a delete.
    var restingTint: NSColor? {
        didSet { if restingTint != oldValue { refresh() } }
    }
    /// Keeps the pressed highlight while the button's menu or popover is open.
    private var isOpen = false {
        didSet { needsDisplay = true }
    }

    /// With no `symbol`, a subclass draws its own content over the toolbar look.
    init(symbol: String?, pointSize: CGFloat = 13, weight: NSFont.Weight = .regular, size: NSSize = ToolbarControlButton.size) {
        self.size = size
        super.init(frame: NSRect(origin: .zero, size: size))
        bordersInside = true
        borderWidth = 0
        borderColor = .clear
        cornerRadius = ToolbarButtonLook.cornerRadius
        // The disabled look comes from the icon's color, as in the Web Browser.
        disabledAlpha = 1
        dimsSymbolWhilePressed = false
        if let symbol { setSymbol(symbol, pointSize: pointSize, weight: weight) }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { size }

    override var isEnabled: Bool {
        didSet { if isEnabled != oldValue { refresh() } }
    }

    override func hoverDidChange() { refresh() }

    func refresh() {
        let look = ToolbarButtonLook.self
        if !isEnabled {
            contentTintColor = .white.withAlphaComponent(look.disabledIconAlpha)
            fillColor = .clear
        } else if isActive {
            contentTintColor = activeColor
            fillColor = activeColor.withAlphaComponent(isHovering ? look.activeHoverFillAlpha : look.activeFillAlpha)
        } else {
            contentTintColor = restingTint ?? .white.withAlphaComponent(look.iconAlpha)
            fillColor = isHovering ? .white.withAlphaComponent(look.hoverFillAlpha) : .clear
        }
    }

    override func drawShape() {
        guard isEnabled, isHighlighted || isOpen else { return super.drawShape() }
        NSColor.white.withAlphaComponent(ToolbarButtonLook.pressedFillAlpha).setFill()
        NSBezierPath(roundedRect: shapeRect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
    }

    /// Pops up `menu` with its top-left corner at `point`, lit until it closes. The menu may
    /// return only after its item's action, e.g. a modal open panel, so closing ends the light.
    func popUp(_ menu: NSMenu, at point: NSPoint) {
        isOpen = true
        displayIfNeeded()
        menu.delegate = self
        menu.popUp(positioning: nil, at: point, in: self)
        menuDidClose(menu)
    }

    func menuDidClose(_ menu: NSMenu) { close() }

    /// Shows `popover` from the button, lit until it closes.
    func show(_ popover: NSPopover, preferredEdge: NSRectEdge) {
        isOpen = true
        popover.delegate = self
        popover.show(relativeTo: bounds, of: self, preferredEdge: preferredEdge)
    }

    func popoverDidClose(_ notification: Notification) { close() }

    private func close() {
        guard isOpen else { return }
        isOpen = false
        updateHoverFromPointer()
    }
}

/// The input mapping (🔗) button that ends every window's toolbar: borderless like any
/// unmappable button, orange while `midi` is in mapping mode, and a press toggles that mode.
final class InputMappingButton: ToolbarControlButton {
    static let defaultHelp = "Input Mapping (MIDI, OSC, keys)"

    let midi: MIDIViewModel
    /// Runs after a press has toggled mapping mode, for views that update with it right away.
    var onToggle: () -> Void = {}
    private var subscription: AnyCancellable?

    init(midi: MIDIViewModel, help: String = InputMappingButton.defaultHelp, pointSize: CGFloat = 13,
         weight: NSFont.Weight = .regular, size: NSSize = ToolbarControlButton.size) {
        self.midi = midi
        super.init(symbol: "link", pointSize: pointSize, weight: weight, size: size)
        activeColor = .systemOrange
        toolTip = help
        onPress = { [weak self] in
            guard let self else { return }
            self.midi.toggleMappingMode()
            self.onToggle()
        }
        subscription = midi.mappingModeChanges.sink { [weak self] in self?.isActive = $0 }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A bordered button that can be mapped. Normally runs `perform`; in input mapping
/// mode a click picks what the button does for the next MIDI, OSC or key input.
/// It follows the mapping store's `@Published` values and redraws on the next turn.
final class MappableControlButton: RoundedControlButton {
    /// An action, or something of the Clips window.
    let mappingTarget: MappingTarget
    var mappingAction: MIDIAction? { mappingTarget.action }
    let midi: MIDIViewModel
    var perform: () -> Void
    var isActive = false {
        didSet { if isActive != oldValue { refresh() } }
    }
    var activeBorderColor: NSColor = .systemCyan {
        didSet { if activeBorderColor != oldValue { refresh() } }
    }
    /// Over the video, at rest it takes the volume fader's dark backing and edge so it reads on bright frames.
    var isOverVideo = false {
        didSet { if isOverVideo != oldValue { refresh() } }
    }
    /// The tooltip outside input mapping mode, in place of the action's name and mapping.
    var help: String? {
        didSet { if help != oldValue { refresh() } }
    }
    private var subscriptions: Set<AnyCancellable> = []
    private var needsRefresh = false

    convenience init(action: MIDIAction, midi: MIDIViewModel, perform: @escaping () -> Void) {
        self.init(target: .action(action), midi: midi, perform: perform)
    }

    convenience init(clip: ClipMappingTarget, midi: MIDIViewModel, perform: @escaping () -> Void) {
        self.init(target: .clip(clip), midi: midi, perform: perform)
    }

    private init(target: MappingTarget, midi: MIDIViewModel, perform: @escaping () -> Void) {
        mappingTarget = target
        self.midi = midi
        self.perform = perform
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        contentTintColor = .labelColor
        midi.mappingChanges
            .sink { [weak self] in self?.setNeedsRefresh() }
            .store(in: &subscriptions)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func pressed() {
        if !midi.isMappingMode {
            perform()
        } else if let action = mappingTarget.action {
            midi.selectActionForMapping(action)
        } else if let clip = mappingTarget.clip {
            midi.selectClipForMapping(clip)
        }
        refresh()
    }

    override func hoverDidChange() { refresh() }

    /// `@Published` sends before the value is stored, so the redraw reads it on the next turn.
    private func setNeedsRefresh() {
        guard !needsRefresh else { return }
        needsRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsRefresh else { return }
            self.refresh()
        }
    }

    func refresh() {
        needsRefresh = false
        let store = midi.store
        let isMappingMode = store.isMappingMode
        let isPending = store.pendingTarget == mappingTarget
        let hasMapping = store.hasMapping(for: mappingTarget)
        let name = mappingTarget.clip?.name ?? mappingTarget.title

        if isPending {
            fillColor = .systemOrange.withAlphaComponent(0.3)
        } else if isMappingMode && hasMapping {
            fillColor = .systemGreen.withAlphaComponent(isHovering ? 0.25 : 0.12)
        } else if isMappingMode {
            fillColor = .systemOrange.withAlphaComponent(isHovering ? 0.15 : 0.08)
        } else if isActive {
            fillColor = .black.withAlphaComponent(isHovering ? 0.82 : 0.72)
        } else if isOverVideo {
            fillColor = .black.withAlphaComponent(isHovering ? 0.65 : 0.5)
        } else {
            fillColor = .white.withAlphaComponent(isHovering ? 0.12 : 0.06)
        }

        if isPending {
            borderColor = .systemOrange
        } else if isMappingMode && hasMapping {
            borderColor = .systemGreen.withAlphaComponent(0.6)
        } else if isMappingMode {
            borderColor = .systemOrange.withAlphaComponent(0.4)
        } else if isActive {
            borderColor = activeBorderColor.withAlphaComponent(isHovering ? 0.95 : 0.75)
        } else {
            borderColor = .white.withAlphaComponent(isOverVideo ? 0.15 : 0.08)
        }
        borderWidth = isPending ? 2 : 1

        let text: String
        if isPending {
            text = "Press a MIDI button, OSC control, or keyboard key to assign..."
        } else if isMappingMode {
            text = "Click to assign MIDI/OSC/Key → \(name)"
        } else if let help = self.help {
            text = help
        } else if let displayString = store.displayString(for: mappingTarget) {
            text = "\(name) — \(displayString)"
        } else {
            text = name
        }
        if toolTip != text { toolTip = text }
    }
}

extension MIDIViewModel {
    /// Whether mapping mode is on. It sends the new value, and a replaced store its own, so no
    /// next-turn read.
    var mappingModeChanges: AnyPublisher<Bool, Never> {
        $store
            .map { $0.$isMappingMode }
            .switchToLatest()
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Sent when the mappings, mapping mode or what waits for input changes, and
    /// when the store is replaced. Like `@Published`, it sends before the value is stored.
    var mappingChanges: AnyPublisher<Void, Never> {
        $store
            .map { store in
                Publishers.Merge4(
                    store.$mappings.map { _ in () },
                    store.$isMappingMode.map { _ in () },
                    store.$pendingAction.map { _ in () },
                    store.$pendingClip.dropFirst().map { _ in () }
                )
            }
            .switchToLatest()
            .eraseToAnyPublisher()
    }
}

/// SF Symbol images are made once per symbol and size; cells and buttons share them.
enum SymbolImageCache {
    private struct Key: Hashable {
        let name: String
        let pointSize: CGFloat
        let weight: CGFloat
    }
    @MainActor private static var images: [Key: NSImage] = [:]

    @MainActor
    static func image(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = Key(name: name, pointSize: pointSize, weight: weight.rawValue)
        if let image = images[key] { return image }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight))
        images[key] = image
        return image
    }

    /// Draws the symbol in `color` centered in `rect` on device pixels, as SwiftUI places it.
    /// The color's alpha is applied while drawing: a translucent palette color comes out darker.
    @MainActor
    static func draw(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, color: NSColor,
                     centeredIn rect: NSRect, scale: CGFloat, onAlignmentWidth: Bool = true) {
        // Resolved first, so a system color's alpha in this appearance is the one applied.
        let color = color.usingColorSpace(.sRGB) ?? color
        let image = tinted(name, pointSize: pointSize, weight: weight, color: color.withAlphaComponent(1))
        let origin = centeredOrigin(of: image, in: rect, scale: scale, onAlignmentWidth: onAlignmentWidth)
        image.draw(in: NSRect(origin: origin, size: image.size),
                   from: .zero, operation: .sourceOver, fraction: color.alphaComponent, respectFlipped: true, hints: nil)
    }

    /// Where SwiftUI draws an image centered in `rect`: across, it centers the symbol's
    /// alignment width, which can be half a point narrower than the image; down, the image.
    /// Both round to device pixels, a half pixel toward the trailing and bottom edges.
    static func centeredOrigin(of image: NSImage, in rect: NSRect, scale: CGFloat,
                               onAlignmentWidth: Bool = true) -> NSPoint {
        let alignment = onAlignmentWidth && image.alignmentRect.width > 0
            ? image.alignmentRect : NSRect(origin: .zero, size: image.size)
        return NSPoint(x: ((rect.midX - alignment.width / 2) * scale).rounded() / scale - alignment.minX,
                       y: ((rect.midY - image.size.height / 2) * scale).rounded() / scale)
    }

    /// The symbol drawn in one color. The size and the color go in one configuration:
    /// configuring a sized symbol again with only a color drops its size.
    @MainActor
    static func tinted(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) -> NSImage {
        let key = TintedKey(name: name, pointSize: pointSize, weight: weight.rawValue, color: color)
        if let image = tintedImages[key] { return image }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(.init(paletteColors: [color]))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage()
        if tintedImages.count > 256 { tintedImages.removeAll() }
        tintedImages[key] = image
        return image
    }

    private struct TintedKey: Hashable {
        let name: String
        let pointSize: CGFloat
        let weight: CGFloat
        let color: NSColor
    }
    @MainActor private static var tintedImages: [TintedKey: NSImage] = [:]
}
