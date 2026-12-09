import AppKit
import Combine

/// A borderless button on a rounded background that brightens under the pointer:
/// the AppKit counterpart of the SwiftUI `MappableButton` and `DarkButton` look.
class RoundedControlButton: NSButton {
    static let defaultSize = NSSize(width: 32, height: 26)

    var onPress: () -> Void = {}
    private(set) var isHovering = false
    private var hoverArea: NSTrackingArea?

    var fillColor: NSColor = .white.withAlphaComponent(0.06) { didSet { needsDisplay = true } }
    var borderColor: NSColor = .white.withAlphaComponent(0.08) { didSet { needsDisplay = true } }
    var borderWidth: CGFloat = 1 { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        focusRingType = .none
        refusesFirstResponder = true
        target = self
        action = #selector(press)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { Self.defaultSize }

    /// Shows an SF Symbol in the middle.
    func setSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular) {
        image = SymbolImageCache.image(name, pointSize: pointSize, weight: weight)
        imagePosition = .imageOnly
        title = ""
    }

    /// Shows text in the middle.
    func setText(_ text: String, font: NSFont, color: NSColor = .labelColor) {
        image = nil
        imagePosition = .noImage
        attributedTitle = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    }

    @objc private func press() { pressed() }

    /// What a click does; subclasses that act differently override it.
    func pressed() { onPress() }

    /// Called when the hover state changes.
    func hoverDidChange() {}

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

    override func draw(_ dirtyRect: NSRect) {
        let inset = borderWidth / 2
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: 5, yRadius: 5)
        fillColor.setFill()
        path.fill()
        path.lineWidth = borderWidth
        borderColor.setStroke()
        path.stroke()
        super.draw(dirtyRect)
    }
}

/// The SwiftUI `DarkButton` in AppKit: an icon that turns a color while active.
final class DarkControlButton: RoundedControlButton {
    private let activeColor: NSColor
    var isActive = false {
        didSet { if isActive != oldValue { refresh() } }
    }

    init(symbol: String, activeColor: NSColor = .systemCyan, onPress: @escaping () -> Void = {}) {
        self.activeColor = activeColor
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        setSymbol(symbol, pointSize: 13, weight: .medium)
        self.onPress = onPress
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hoverDidChange() { refresh() }

    private func refresh() {
        contentTintColor = isActive ? activeColor : .white.withAlphaComponent(0.8)
        fillColor = .white.withAlphaComponent(isHovering ? 0.12 : 0.06)
        borderColor = isActive ? activeColor.withAlphaComponent(0.4) : .white.withAlphaComponent(0.08)
    }
}

/// The SwiftUI `MappableButton` in AppKit. Normally runs `perform`; in input mapping
/// mode a click picks the button's action for the next MIDI, OSC or key input.
/// It follows the mapping store's `@Published` values and redraws on the next turn.
final class MappableControlButton: RoundedControlButton {
    let mappingAction: MIDIAction
    let midi: MIDIViewModel
    var perform: () -> Void
    var isActive = false {
        didSet { if isActive != oldValue { refresh() } }
    }
    var activeBorderColor: NSColor = .systemCyan {
        didSet { refresh() }
    }
    private var subscriptions: Set<AnyCancellable> = []
    private var needsRefresh = false

    init(action: MIDIAction, midi: MIDIViewModel, perform: @escaping () -> Void) {
        mappingAction = action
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
        if midi.isMappingMode {
            midi.selectActionForMapping(mappingAction)
        } else {
            perform()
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
        let isPending = store.pendingAction == mappingAction
        let hasMapping = store.hasMapping(for: mappingAction)

        if isPending {
            fillColor = .systemOrange.withAlphaComponent(0.3)
        } else if isMappingMode && hasMapping {
            fillColor = .systemGreen.withAlphaComponent(isHovering ? 0.25 : 0.12)
        } else if isMappingMode {
            fillColor = .systemOrange.withAlphaComponent(isHovering ? 0.15 : 0.08)
        } else if isActive {
            fillColor = .black.withAlphaComponent(isHovering ? 0.82 : 0.72)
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
            borderColor = .white.withAlphaComponent(0.08)
        }
        borderWidth = isPending ? 2 : 1

        let help: String
        if isPending {
            help = "Press a MIDI button, OSC control, or keyboard key to assign..."
        } else if isMappingMode {
            help = "Click to assign MIDI/OSC/Key → \(mappingAction.rawValue)"
        } else if let displayString = store.displayString(for: mappingAction) {
            help = "\(mappingAction.rawValue) — \(displayString)"
        } else {
            help = mappingAction.rawValue
        }
        if toolTip != help { toolTip = help }
    }
}

extension MIDIViewModel {
    /// Sent when the mappings, mapping mode or the action waiting for input changes, and
    /// when the store is replaced. Like `@Published`, it sends before the value is stored.
    var mappingChanges: AnyPublisher<Void, Never> {
        $store
            .map { store in
                Publishers.Merge3(
                    store.$mappings.map { _ in () },
                    store.$isMappingMode.map { _ in () },
                    store.$pendingAction.map { _ in () }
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
}
