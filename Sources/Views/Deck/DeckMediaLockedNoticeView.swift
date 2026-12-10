import AppKit

/// "DECK LOCKED" over the scene while a media change is refused: the scene dimmed, and a card
/// with a lock in the middle. It fades and grows in, and shrinks and fades out.
final class DeckMediaLockedNoticeView: NSView {
    private static let duration: TimeInterval = 0.16
    private static let hiddenScale: CGFloat = 0.96
    private static let cardInset = NSSize(width: 14, height: 10)
    private static let iconSpacing: CGFloat = 9
    private static let lineSpacing: CGFloat = 2

    private let icon: NSImage?
    private let title = DeckPassiveLabel("DECK LOCKED", font: DeckMediaLockedNoticeView.roundedBold(11), color: .white)
    private let subtitle = DeckPassiveLabel("Pause playback or unlock to change media",
                                            font: .systemFont(ofSize: 10, weight: .medium),
                                            color: NSColor.white.withAlphaComponent(0.7))
    private var cardRect: NSRect = .zero
    private var isShown = false

    override init(frame frameRect: NSRect) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.systemOrange]))
        icon = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        isHidden = true
        alphaValue = 0
        addSubview(title)
        addSubview(subtitle)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static func roundedBold(_ size: CGFloat) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: .bold)
        guard let rounded = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: rounded, size: size) ?? base
    }

    func setShown(_ shown: Bool, animated: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        guard animated, let layer else {
            layer?.removeAnimation(forKey: "scale")
            isHidden = !shown
            alphaValue = shown ? 1 : 0
            return
        }
        if isHidden { alphaValue = 0 }
        isHidden = false
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        var shrunk = CATransform3DMakeTranslation(center.x, center.y, 0)
        shrunk = CATransform3DScale(shrunk, Self.hiddenScale, Self.hiddenScale, 1)
        shrunk = CATransform3DTranslate(shrunk, -center.x, -center.y, 0)
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = shown ? shrunk : CATransform3DIdentity
        scale.toValue = shown ? CATransform3DIdentity : shrunk
        scale.duration = Self.duration
        scale.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        scale.fillMode = .forwards
        scale.isRemovedOnCompletion = false
        // Both in one group, so it ends when the scaling does.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(scale, forKey: "scale")
            animator().alphaValue = shown ? 1 : 0
        } completionHandler: { [weak self] in
            guard let self, self.isShown == shown else { return }
            self.layer?.removeAnimation(forKey: "scale")
            if !shown { self.isHidden = true }
        }
    }

    override func layout() {
        super.layout()
        let iconSize = icon?.size ?? .zero
        let titleSize = title.textSize
        let subtitleSize = subtitle.textSize
        let textSize = NSSize(width: max(titleSize.width, subtitleSize.width),
                              height: titleSize.height + Self.lineSpacing + subtitleSize.height)
        let contentHeight = max(iconSize.height, textSize.height)
        let cardSize = NSSize(width: Self.cardInset.width * 2 + iconSize.width + Self.iconSpacing + textSize.width,
                              height: Self.cardInset.height * 2 + contentHeight)
        cardRect = DeckLayout.pixelRounded(NSRect(x: (bounds.width - cardSize.width) / 2,
                                                  y: (bounds.height - cardSize.height) / 2,
                                                  width: cardSize.width, height: cardSize.height),
                                           scale: window?.backingScaleFactor ?? 2)
        let textX = cardRect.minX + Self.cardInset.width + iconSize.width + Self.iconSpacing
        let textY = cardRect.minY + Self.cardInset.height + (contentHeight - textSize.height) / 2
        placeLabel(title, textRect: NSRect(x: textX, y: textY, width: titleSize.width, height: titleSize.height))
        placeLabel(subtitle, textRect: NSRect(x: textX, y: textY + titleSize.height + Self.lineSpacing,
                                              width: subtitleSize.width, height: subtitleSize.height))
        needsDisplay = true
    }

    private var iconRect: NSRect {
        let size = icon?.size ?? .zero
        let contentHeight = cardRect.height - Self.cardInset.height * 2
        return DeckLayout.pixelRounded(NSRect(x: cardRect.minX + Self.cardInset.width,
                                              y: cardRect.minY + Self.cardInset.height + (contentHeight - size.height) / 2,
                                              width: size.width, height: size.height),
                                       scale: window?.backingScaleFactor ?? 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.58).setFill()
        bounds.fill()
        let card = NSBezierPath(roundedRect: cardRect, xRadius: 7, yRadius: 7)
        // A SwiftUI shadow radius blurs like an NSShadow of twice that radius.
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.5)
        shadow.shadowBlurRadius = 16
        shadow.shadowOffset = NSSize(width: 0, height: isFlipped ? 3 : -3)
        shadow.set()
        NSColor.black.withAlphaComponent(0.9).setFill()
        card.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.systemOrange.withAlphaComponent(0.7).setStroke()
        card.lineWidth = 1
        card.stroke()
        icon?.draw(in: iconRect)
    }
}
