import AppKit
import Combine

/// A still image's controls in place of the waveform: rotation speed, a horizontal flip and zoom.
final class DeckStillImageControlsView: DeckModelView {
    private let player: PlayerViewModel
    let rotation = DeckStillImageSliderSection(symbol: "rotate.right", title: "ROTATE",
                                               range: 0.5...30, step: 0.5, help: "Rotation time per 360° turn")
    let zoom = DeckStillImageSliderSection(symbol: "magnifyingglass", title: "ZOOM",
                                           range: 25...300, step: 5, help: "Image zoom percentage")
    let flipButton = DeckStillImageFlipButton()
    private var dividerRects: [NSRect] = []
    private let background = DeckPanelBackgroundView(cornerRadius: 6, fill: .black.withAlphaComponent(0.22),
                                                     border: .white.withAlphaComponent(0.07))

    init(player: PlayerViewModel) {
        self.player = player
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        rotation.onChange = { [weak player] in player?.setStillImageRotationPeriod($0) }
        zoom.onChange = { [weak player] in player?.setStillImageZoomPercent($0) }
        flipButton.onPress = { [weak player] in player?.toggleStillImageMirror() }
        for view in [background, rotation, flipButton, zoom] as [NSView] { addSubview(view) }

        observe(player.$stillImageRotationPeriod)
        observe(player.$stillImageZoomPercent)
        observe(player.$stillImageIsMirrored)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func reconcile() {
        super.reconcile()
        let period = player.stillImageRotationPeriod
        rotation.setValue(period, text: String(format: "%.1f s/turn", period))
        let zoomPercent = player.stillImageZoomPercent
        zoom.setValue(zoomPercent, text: "\(Int(zoomPercent.rounded()))%")
        flipButton.isMirrored = player.stillImageIsMirrored
    }

    /// The narrowest the panel can be: both sections at their minimum width.
    static let minimumWidth: CGFloat = {
        // Typed one by one: Xcode 16's type checker gives up on the literal sum.
        let padding: CGFloat = 10 * 2
        let sections: CGFloat = 90 * 2
        let flip: CGFloat = 38
        let dividers: CGFloat = 1 * 2
        let spacing: CGFloat = 10 * 4
        return padding + sections + flip + dividers + spacing
    }()

    override func layout() {
        super.layout()
        background.frame = bounds
        let content = bounds.insetBy(dx: 10, dy: 5)
        let spacing: CGFloat = 10
        let flipWidth: CGFloat = 38
        let dividerWidth: CGFloat = 1
        let sectionWidth = max(90, (content.width - flipWidth - dividerWidth * 2 - spacing * 4) / 2)
        // Each section is centered on its own height, as in a SwiftUI HStack.
        func sectionFrame(_ section: DeckStillImageSliderSection, x: CGFloat) -> NSRect {
            let height = section.fittingHeight
            return NSRect(x: x, y: content.minY + (content.height - height) / 2, width: sectionWidth, height: height)
        }
        var x = content.minX
        rotation.frame = sectionFrame(rotation, x: x)
        x += sectionWidth + spacing
        dividerRects = [NSRect(x: x, y: content.minY, width: dividerWidth, height: content.height)]
        x += dividerWidth + spacing
        flipButton.frame = NSRect(x: x, y: content.minY, width: flipWidth, height: content.height)
        x += flipWidth + spacing
        dividerRects.append(NSRect(x: x, y: content.minY, width: dividerWidth, height: content.height))
        x += dividerWidth + spacing
        zoom.frame = sectionFrame(zoom, x: x)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // A SwiftUI Divider with a faint white line laid over it.
        for rect in dividerRects {
            NSColor.separatorColor.setFill()
            rect.fill(using: .sourceOver)
            NSColor.white.withAlphaComponent(0.08).setFill()
            rect.fill(using: .sourceOver)
        }
    }
}

/// A labelled mini slider: an icon and title with the value at the trailing edge, the slider below.
final class DeckStillImageSliderSection: NSView {
    private let icon = NSImageView()
    let titleLabel: DeckPassiveLabel
    let valueLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 9, weight: .medium),
                                              color: .systemCyan.withAlphaComponent(0.9))
    let slider = NSSlider()
    private let step: Double
    var onChange: (Double) -> Void = { _ in }

    init(symbol: String, title: String, range: ClosedRange<Double>, step: Double, help: String) {
        self.step = step
        titleLabel = DeckPassiveLabel(title, font: .systemFont(ofSize: 9, weight: .semibold),
                                      color: .white.withAlphaComponent(0.55))
        super.init(frame: .zero)
        // In a narrow deck the title gives way to the value.
        titleLabel.lineBreakMode = .byTruncatingTail
        icon.image = SymbolImageCache.image(symbol, pointSize: 9, weight: .semibold)
        icon.contentTintColor = .white.withAlphaComponent(0.55)
        slider.controlSize = .mini
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.isContinuous = true
        // A SwiftUI slider with a step shows a tick mark per step and stops on them.
        slider.numberOfTickMarks = Int(((range.upperBound - range.lowerBound) / step).rounded()) + 1
        slider.tickMarkPosition = .below
        slider.allowsTickMarkValuesOnly = true
        slider.trackFillColor = .systemCyan
        slider.target = self
        slider.action = #selector(slid)
        slider.toolTip = help
        slider.refusesFirstResponder = true
        for view in [icon, titleLabel, valueLabel, slider] as [NSView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func setValue(_ value: Double, text: String) {
        if slider.doubleValue != value { slider.doubleValue = value }
        if valueLabel.stringValue != text {
            valueLabel.stringValue = text
            needsLayout = true
        }
    }

    @objc private func slid() {
        let snapped = min(slider.maxValue, max(slider.minValue, (slider.doubleValue / step).rounded() * step))
        onChange(snapped)
    }

    /// The header row is as tall as its tallest item, the icon included.
    private var headerHeight: CGFloat {
        max(titleLabel.textSize.height, valueLabel.textSize.height, icon.image?.size.height ?? 0)
    }

    var fittingHeight: CGFloat { headerHeight + 3 + slider.fittingSize.height }

    override func layout() {
        super.layout()
        let header = headerHeight
        let iconSize = icon.image?.size ?? .zero
        // SwiftUI lays a symbol out by its alignment rectangle's width and draws it that far left.
        let alignment = icon.image?.alignmentRect ?? .zero
        icon.frame = NSRect(x: -alignment.minX, y: ((header - iconSize.height) / 2).rounded(),
                            width: iconSize.width, height: iconSize.height)
        let value = valueLabel.textSize
        let valueX = bounds.width - value.width
        placeLabel(valueLabel, textRect: NSRect(x: valueX, y: (header - value.height) / 2,
                                                width: value.width, height: value.height))
        let title = titleLabel.textSize
        let titleX = alignment.width + 4
        placeLabel(titleLabel, textRect: NSRect(x: titleX, y: (header - title.height) / 2,
                                                width: max(0, min(title.width, valueX - 2 - titleX)), height: title.height))
        let sliderHeight = slider.fittingSize.height
        slider.frame = NSRect(x: 0, y: header + 3, width: bounds.width, height: sliderHeight)
    }
}

/// Flips a still image horizontally; cyan while flipped.
final class DeckStillImageFlipButton: RoundedControlButton {
    var isMirrored = false {
        didSet { if isMirrored != oldValue { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = .clear
        borderColor = .clear
        borderWidth = 0
        toolTip = "Flip horizontally"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor = isMirrored ? .systemCyan : .white.withAlphaComponent(0.65)
        let image = SymbolImageCache.tinted("arrow.left.and.right.righttriangle.left.righttriangle.right",
                                            pointSize: 14, weight: .medium, color: color.withAlphaComponent(1))
        let text = NSAttributedString(string: "FLIP", attributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: color,
        ])
        let textSize = text.size()
        let height = image.size.height + 3 + textSize.height
        var y = bounds.midY - height / 2
        let x = SymbolImageCache.centeredOrigin(of: image, in: bounds, scale: window?.backingScaleFactor ?? 2).x
        image.draw(in: NSRect(x: x, y: y, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: color.alphaComponent, respectFlipped: true, hints: nil)
        y += image.size.height + 3
        text.draw(at: NSPoint(x: bounds.midX - textSize.width / 2, y: y))
    }
}
