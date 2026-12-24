import AppKit

/// The blend mode of Master Output and of a mini deck, and Master Output's fade length: the current
/// choice in monospaced text on a quiet rounded fill, as wide as the longest so the pill and its
/// chevron hold still. A click opens a menu of the choices with the current one checked. It can't be
/// mapped, so it has no border.
final class ChoicePillControlButton<Choice: Equatable>: ToolbarControlButton {
    private let name: String?
    private let choices: [Choice]
    private let choiceTitle: (Choice) -> String
    private let menuTitle: (Choice) -> String
    private let onSelect: (Choice) -> Void

    var selection: Choice {
        didSet { if selection != oldValue { needsDisplay = true } }
    }

    /// `name` is what is chosen, dimmed before the choice; nil where the choices say it themselves.
    /// `menuTitle` is a choice's title in the menu, where it differs.
    init(name: String? = nil, choices: [Choice], title: @escaping (Choice) -> String,
         menuTitle: ((Choice) -> String)? = nil, selection: Choice, help: String, height: CGFloat,
         onSelect: @escaping (Choice) -> Void) {
        self.name = name
        self.choices = choices
        choiceTitle = title
        self.menuTitle = menuTitle ?? title
        self.selection = selection
        self.onSelect = onSelect
        let nameWidth = name.map { ChoicePillLook.size(of: $0).width + ChoicePillLook.spacing } ?? 0
        let choiceWidth = choices.map { ChoicePillLook.size(of: title($0)).width }.max() ?? 0
        let width = ChoicePillLook.padding * 2 + nameWidth + choiceWidth + ChoicePillLook.spacing + ChoicePillLook.chevronWidth
        super.init(symbol: nil, size: NSSize(width: ceil(width), height: height))
        toolTip = help
        onPress = { [weak self] in
            guard let self else { return }
            self.popUp(self.makeMenu(), at: NSPoint(x: self.shapeRect.minX, y: self.shapeRect.maxY + 4))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for choice in choices {
            let item = NSMenuItem.webBrowserAction(menuTitle(choice)) { [weak self] in self?.onSelect(choice) }
            item.state = choice == selection ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    override func refresh() {
        super.refresh()
        let look = ToolbarButtonLook.self
        fillColor = .white.withAlphaComponent(isHovering && isEnabled ? look.pillHoverFillAlpha : look.pillFillAlpha)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let alpha = isEnabled ? 0.8 : ToolbarButtonLook.disabledIconAlpha
        let shape = shapeRect
        var x = shape.minX + ChoicePillLook.padding
        func draw(_ text: String, alpha: CGFloat) {
            let size = ChoicePillLook.size(of: text)
            (text as NSString).draw(at: NSPoint(x: x, y: shape.midY - size.height / 2), withAttributes: [
                .font: ChoicePillLook.font, .foregroundColor: NSColor.white.withAlphaComponent(alpha),
            ])
            x += size.width + ChoicePillLook.spacing
        }
        if let name { draw(name, alpha: alpha * 0.6) }
        draw(choiceTitle(selection), alpha: alpha)
        let chevron = NSRect(x: shape.maxX - ChoicePillLook.padding - ChoicePillLook.chevronWidth, y: shape.minY,
                             width: ChoicePillLook.chevronWidth, height: shape.height)
        SymbolImageCache.draw(ChoicePillLook.chevron, pointSize: ChoicePillLook.chevronPointSize, weight: .bold,
                              color: .white.withAlphaComponent(alpha), centeredIn: chevron, scale: window?.backingScaleFactor ?? 2)
    }
}

/// The pill's measures, apart from the class, which is generic and can't hold them.
@MainActor
private enum ChoicePillLook {
    static let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
    static let padding: CGFloat = 8
    static let spacing: CGFloat = 5
    static let chevron = "chevron.down"
    static let chevronPointSize: CGFloat = 8
    static let chevronWidth = SymbolImageCache.image(chevron, pointSize: chevronPointSize, weight: .bold)?.alignmentRect.width ?? 0

    /// Its width rounded up to half points, as SwiftUI measures text.
    static func size(of text: String) -> NSSize {
        let size = (text as NSString).size(withAttributes: [.font: font])
        return NSSize(width: ceil(size.width * 2) / 2, height: size.height)
    }
}
