import AppKit

/// Over a Matrix: a button for each column, which plays its clips together, and one that adds a
/// column. They move sideways with the clips and stay when those go up and down.
@MainActor
final class ClipsColumnHeads: NSView {
    static let height: CGFloat = 32
    private static let buttonHeight: CGFloat = 20
    private static let top: CGFloat = 7
    private static let addWidth: CGFloat = 30

    let model: ClipsModel
    private weak var grid: ClipsGridView?
    /// Before a press does anything.
    var willPress: () -> Void = {}
    var makeMenu: (Int) -> NSMenu? = { _ in nil }
    var makePlaceMenu: (ClipMappingTarget) -> NSMenu? = { _ in nil }

    private enum Part: Equatable {
        case column(Int)
        case add
    }
    private var hovered: Part? { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var hoverArea: NSTrackingArea?

    init(model: ClipsModel, grid: ClipsGridView) {
        self.model = model
        self.grid = grid
        super.init(frame: .zero)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { NSApp.isActive }

    private var pitch: CGFloat { (grid?.tileSize.width ?? 0) + ClipsGridView.gap }
    private var offset: CGFloat { grid?.scrollView.contentView.bounds.minX ?? 0 }

    func rect(of column: Int) -> NSRect {
        NSRect(x: CGFloat(column) * pitch - offset, y: Self.top, width: pitch - ClipsGridView.gap, height: Self.buttonHeight)
    }

    var addRect: NSRect {
        var rect = rect(of: model.library.selected.columns)
        rect.size.width = Self.addWidth
        return rect
    }

    private func part(at point: NSPoint) -> Part? {
        if addRect.contains(point) { return .add }
        let column = Int(((point.x + offset) / pitch).rounded(.down))
        guard (0..<model.library.selected.columns).contains(column), rect(of: column).contains(point) else { return nil }
        return .column(column)
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    private func point(of event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }

    override func mouseMoved(with event: NSEvent) {
        hovered = part(at: point(of: event))
        toolTip = switch hovered {
        case .column(let column)?: "Play Column \(column + 1)"
        case .add?: "Add Column"
        case nil: nil
        }
    }

    override func mouseExited(with event: NSEvent) { hovered = nil }

    /// Plays on the press already, as a clip does.
    override func mouseDown(with event: NSEvent) {
        willPress()
        if event.opensContextMenu { return rightMouseDown(with: event) }
        switch part(at: point(of: event)) {
        case .column(let column)?:
            if model.midi.isMappingMode { model.midi.selectClipForMapping(.column(column)) } else { model.pressColumn(column) }
        case .add?:
            model.library.addColumn(to: model.library.selectedID)
            // Once the clips have room for it.
            DispatchQueue.main.async { [weak grid] in
                grid?.update()
                grid?.scrollToEnd()
            }
        case nil: break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard case .column(let column)? = part(at: point(of: event)),
              let menu = model.midi.isMappingMode ? makePlaceMenu(.column(column)) : makeMenu(column) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func scrollWheel(with event: NSEvent) { grid?.scrollView.scrollWheel(with: event) }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let tab = model.library.selected
        guard tab.kind == .matrix, pitch > ClipsGridView.gap else { return }
        let scale = window?.backingScaleFactor ?? 2
        func box(_ rect: NSRect, _ part: Part, isDimmed: Bool) -> NSColor {
            let isHovered = hovered == part
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
            NSColor.white.withAlphaComponent(isDimmed ? 0.02 : isHovered ? 0.14 : 0.06).setFill()
            path.fill()
            // Only what can be mapped has a border.
            if part != .add {
                NSColor.white.withAlphaComponent(isDimmed ? 0.05 : 0.11).setStroke()
                path.stroke()
            }
            return .white.withAlphaComponent(isDimmed ? 0.3 : isHovered ? 1 : 0.72)
        }
        let first = max(Int(offset / pitch), 0)
        for column in first..<max(tab.columns, first) {
            let rect = rect(of: column)
            guard rect.minX < bounds.maxX else { break }
            let isEmpty = !tab.rows.contains { $0.clips[column] != nil }
            let color = box(rect, .column(column), isDimmed: isEmpty)
            if model.midi.isMappingMode {
                ClipMappingMark(.column(column), in: model.midi.store)
                    .draw(in: rect, radius: 5, isHovering: hovered == .column(column), font: .systemFont(ofSize: 9, weight: .semibold))
                continue
            }
            SymbolImageCache.draw("play.fill", pointSize: 7.5, color: color,
                                  centeredIn: NSRect(x: rect.midX - 14, y: rect.minY, width: 12, height: rect.height), scale: scale)
            ClipsLook.draw("\(column + 1)", font: .systemFont(ofSize: 11, weight: .bold), color: color,
                           in: NSRect(x: rect.midX, y: rect.minY, width: 24, height: rect.height), alignment: .left)
        }
        let color = box(addRect, .add, isDimmed: false)
        SymbolImageCache.draw("plus", pointSize: 9.5, weight: .semibold, color: color, centeredIn: addRect, scale: scale)
    }
}
