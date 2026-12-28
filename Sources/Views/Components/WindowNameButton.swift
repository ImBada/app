import AppKit

/// The name of what a window shows in place of its title, with the menu to change it (#334): a Dashboard
/// profile's, or that of one of several Clips. Not mappable, so without a border.
final class WindowNameButton: ToolbarControlButton {
    static let inset: CGFloat = 6
    private static let gap: CGFloat = 5
    private static let chevronWidth: CGFloat = 8

    var name = "" {
        didSet {
            guard name != oldValue else { return }
            toolTip = name
            needsDisplay = true
        }
    }

    init() { super.init(symbol: nil) }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var label: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.88),
            .paragraphStyle: style,
        ])
    }

    /// Its width with the whole name.
    var fittingWidth: CGFloat { Self.inset * 2 + ceil(label.size().width) + Self.gap + Self.chevronWidth }

    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        let label = label
        let height = ceil(label.size().height)
        // As high as the other windows' titles.
        label.draw(in: NSRect(x: Self.inset, y: (bounds.midY - height / 2).rounded() - PlaylistWindowLayout.toolbarTitleRaise,
                              width: max(bounds.width - Self.inset * 2 - Self.gap - Self.chevronWidth, 0), height: height))
        SymbolImageCache.draw("chevron.down", pointSize: 7, weight: .bold, color: .white.withAlphaComponent(0.5),
                              centeredIn: NSRect(x: bounds.maxX - Self.inset - Self.chevronWidth, y: 0,
                                                 width: Self.chevronWidth, height: bounds.height),
                              scale: window?.backingScaleFactor ?? 2)
    }
}
