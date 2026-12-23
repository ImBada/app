import AppKit

/// The list's rows, drawn in one view, with the editor under the row it edits. The window view
/// gives it what to show and does what its clicks ask for.
@MainActor
final class CueListTableView: NSView, NSViewToolTipOwner {
    struct Row: Equatable {
        let cue: Cue
        var time: String
        /// The row above has the same time.
        var repeatsTime = false
        var isNext = false
        var isPast = false
        /// The line that shows where the time is goes above it.
        var isFirstToCome = false
        var problem: String?
        var status = Status.none
    }

    enum Status: Equatable {
        case none, ran, failed, skipped, loading, ready

        var text: String {
            switch self {
            case .none: return ""
            case .ran: return "✓"
            case .failed: return "!"
            case .skipped: return "–"
            case .loading: return "Load…"
            case .ready: return "Ready"
            }
        }
    }

    static let headerHeight: CGFloat = 22
    static let rowHeight: CGFloat = 28
    private nonisolated static let gap: CGFloat = 6
    private nonisolated static let checkboxWidth: CGFloat = 22
    private nonisolated static let timeWidth: CGFloat = 82
    private nonisolated static let targetWidth: CGFloat = 60
    private nonisolated static let statusWidth: CGFloat = 36
    /// Narrower than this the NAME column goes.
    nonisolated static let narrowWidth: CGFloat = 430

    /// Each column's left and right edge at a width; no name when narrow.
    struct Columns {
        let checkbox, time, target, action, status: ClosedRange<CGFloat>
        let name: ClosedRange<CGFloat>?

        init(width: CGFloat) {
            func column(_ x: CGFloat, _ width: CGFloat) -> ClosedRange<CGFloat> { x...(x + max(width, 0)) }
            checkbox = column(8, CueListTableView.checkboxWidth)
            time = column(checkbox.upperBound + CueListTableView.gap, CueListTableView.timeWidth)
            target = column(time.upperBound + CueListTableView.gap, CueListTableView.targetWidth)
            status = column(width - 6 - CueListTableView.statusWidth, CueListTableView.statusWidth)
            let left = target.upperBound + CueListTableView.gap
            let room = status.lowerBound - CueListTableView.gap - left
            if width >= CueListTableView.narrowWidth {
                let actionWidth = ((room - CueListTableView.gap) * 0.6).rounded()
                action = column(left, actionWidth)
                name = column(action.upperBound + CueListTableView.gap, room - CueListTableView.gap - actionWidth)
            } else {
                action = column(left, room)
                name = nil
            }
        }
    }

    private(set) var rows: [Row] = []
    /// The line goes under the last row when nothing is to come.
    private var lineAtEnd = false
    private(set) var editedID: UUID?
    private var editor: NSView?
    private var editorHeight: CGFloat = 0
    /// Around the rows, for the edited one to stay where it shows (`keepInPlace`).
    private var roomAbove: CGFloat = 0
    private var roomBelow: CGFloat = 0
    private var hoveredID: UUID? { didSet { if hoveredID != oldValue { needsDisplay = true } } }
    private var isOverStatus = false { didSet { if isOverStatus != oldValue { needsDisplay = true } } }
    private var trackingArea: NSTrackingArea?

    var onToggleOn: (UUID) -> Void = { _ in }
    var onRun: (UUID) -> Void = { _ in }
    var onEdit: (UUID) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    // MARK: Contents

    func show(_ rows: [Row], lineAtEnd: Bool, editing id: UUID?, editor: NSView?, editorHeight: CGFloat) {
        let id = rows.contains { $0.cue.id == id } ? id : nil
        guard rows != self.rows || lineAtEnd != self.lineAtEnd || id != editedID || editorHeight != self.editorHeight else { return }
        self.rows = rows
        self.lineAtEnd = lineAtEnd
        let isSameEdit = id != nil && id == editedID
        if !isSameEdit { removeRoom() }
        editedID = id
        self.editor = editor
        self.editorHeight = editorHeight
        // An editor that lost its problem line would let the list scroll back under the pointer.
        if isSameEdit, visibleRect.minY > 0 { roomBelow = max(roomBelow, visibleRect.maxY - roomAbove - contentHeight) }
        needsDisplay = true
        place()
    }

    var contentHeight: CGFloat {
        rows.isEmpty ? 84 : CGFloat(rows.count) * Self.rowHeight + (editedID == nil ? 0 : editorHeight) + 2
    }

    /// As tall as its rows, and at least as what shows of it.
    func place() {
        let shown = enclosingScrollView?.contentSize ?? bounds.size
        let size = NSSize(width: shown.width, height: max(roomAbove + contentHeight + roomBelow, shown.height))
        if frame.size != size {
            setFrameSize(size)
            needsDisplay = true
        }
        if let editor {
            if let index = editedID.flatMap(index(of:)) {
                editor.frame = NSRect(x: 0, y: rowRect(index).maxY, width: size.width, height: editorHeight)
                editor.isHidden = false
            } else {
                editor.isHidden = true
            }
        }
        removeAllToolTips()
        for index in rows.indices { addToolTip(rowRect(index), owner: self, userData: nil) }
        window?.invalidateCursorRects(for: self)
    }

    private func toolTip(at index: Int) -> String? {
        let row = rows[index]
        return row.problem ?? (row.cue.name.isEmpty ? nil : row.cue.name)
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let index = index(at: point) else { return "" }
        if Columns(width: bounds.width).status.contains(point.x), rows[index].problem == nil { return "Run now" }
        return toolTip(at: index) ?? ""
    }

    private func index(of id: UUID) -> Int? { rows.firstIndex { $0.cue.id == id } }

    func rowRect(_ index: Int) -> NSRect {
        let above = editedID.flatMap(self.index(of:)).map { index > $0 ? editorHeight : 0 } ?? 0
        return NSRect(x: 0, y: roomAbove + CGFloat(index) * Self.rowHeight + above, width: bounds.width, height: Self.rowHeight)
    }

    private func index(at point: NSPoint) -> Int? { rows.indices.first { rowRect($0).contains(point) } }

    func isShown(_ id: UUID) -> Bool { index(of: id).map { visibleRect.intersects(rowRect($0)) } ?? false }

    /// Brings the row into view with its editor, or with the next row.
    func reveal(_ id: UUID) {
        guard let index = index(of: id) else { return }
        var rect = rowRect(index)
        rect.size.height += editedID == id ? editorHeight : Self.rowHeight
        scrollToVisible(rect)
    }

    /// Scrolls so that the edited row shows where it did before `change` moved it in the list: the
    /// pointer stays on the button that was pressed, for another press.
    func keepInPlace(_ id: UUID, during change: () -> Void) {
        let before = index(of: id).map { rowRect($0).minY - visibleRect.minY }
        change()
        guard let before, editedID == id, let index = index(of: id) else { return }
        let top = CGFloat(index) * Self.rowHeight
        roomAbove = max(before - top, 0)
        let y = roomAbove + top - before
        roomBelow = max(y + visibleRect.height - roomAbove - contentHeight, 0)
        needsDisplay = true
        place()
        scroll(NSPoint(x: 0, y: y))
    }

    /// The rows stay where they show, as far as the list scrolls without the room.
    func removeRoom() {
        guard roomAbove > 0 || roomBelow > 0 else { return }
        let y = max(visibleRect.minY - roomAbove, 0)
        (roomAbove, roomBelow) = (0, 0)
        needsDisplay = true
        place()
        scroll(NSPoint(x: 0, y: y))
    }

    /// Lights up cues that just ran.
    func flash(_ ids: Set<UUID>) {
        guard window != nil else { return }
        for index in rows.indices where ids.contains(rows[index].cue.id) {
            let light = CALayer()
            light.frame = rowRect(index)
            light.backgroundColor = BeatClockLook.cyan.cgColor
            light.opacity = 0
            layer?.addSublayer(light)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.55
            fade.toValue = 0
            fade.duration = 0.9
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            CATransaction.begin()
            CATransaction.setCompletionBlock { light.removeFromSuperlayer() }
            light.add(fade, forKey: "flash")
            CATransaction.commit()
        }
    }

    // MARK: Drawing

    private static let checkFont = NSFont.systemFont(ofSize: 9, weight: .heavy)
    private static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private static let targetFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
    private static let textFont = NSFont.systemFont(ofSize: 11)

    override func draw(_ dirtyRect: NSRect) {
        guard !rows.isEmpty else {
            let empty = "No cues\n+ adds one at the current time"
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineSpacing = 3
            (empty as NSString).draw(in: NSRect(x: 16, y: 26, width: bounds.width - 32, height: 40), withAttributes: [
                .font: Self.textFont, .foregroundColor: NSColor.white.withAlphaComponent(0.4), .paragraphStyle: style,
            ])
            return
        }
        let columns = Columns(width: bounds.width)
        for index in rows.indices where rowRect(index).insetBy(dx: 0, dy: -2).intersects(dirtyRect) {
            draw(rows[index], at: index, columns)
        }
        // Over the rows it is between.
        CueListLook.position.setFill()
        if let index = rows.firstIndex(where: \.isFirstToCome) {
            NSRect(x: 0, y: max(rowRect(index).minY - 1, 0), width: bounds.width, height: 2).fill()
        } else if lineAtEnd {
            let last = rowRect(rows.count - 1).maxY + (editedID == rows.last?.cue.id ? editorHeight : 0)
            NSRect(x: 0, y: last, width: bounds.width, height: 2).fill()
        }
    }

    private func draw(_ row: Row, at index: Int, _ columns: Columns) {
        let rect = rowRect(index)
        let isHovered = hoveredID == row.cue.id
        if row.isNext {
            BeatClockLook.cyan.withAlphaComponent(0.13).setFill()
            rect.fill()
        } else if isHovered {
            NSColor.white.withAlphaComponent(0.06).setFill()
            rect.fill(using: .sourceOver)
        } else if index % 2 == 1 {
            FXLook.stripe.setFill()
            rect.fill(using: .sourceOver)
        }

        // The checkbox.
        let box = NSRect(x: columns.checkbox.lowerBound, y: rect.midY - 6.5, width: 13, height: 13)
        let path = NSBezierPath(roundedRect: row.cue.isOn ? box : box.insetBy(dx: 0.5, dy: 0.5), xRadius: 3.5, yRadius: 3.5)
        if row.cue.isOn {
            BeatClockLook.cyan.withAlphaComponent(row.isPast ? 0.4 : 1).setFill()
            path.fill()
            text("✓", font: Self.checkFont, color: NSColor(srgbRed: 0.04, green: 0.1, blue: 0.13, alpha: 1),
                 in: box.minX...box.maxX, rect, alignment: .center)
        } else {
            NSColor.white.withAlphaComponent(0.28).setStroke()
            path.stroke()
        }

        let dim: CGFloat = row.cue.isOn ? (row.isPast ? 0.42 : 1) : 0.3
        let timeColor: NSColor = row.repeatsTime ? .white.withAlphaComponent(0.3)
            : row.isNext ? BeatClockLook.cyan : .white.withAlphaComponent(0.88)
        text(row.time, font: Self.timeFont, color: timeColor, dim: dim, in: columns.time, rect)

        let hasProblem = row.problem != nil
        let targetWidth = min(ceil((row.cue.target.title as NSString).size(withAttributes: [.font: Self.targetFont]).width) + 10,
                              columns.target.upperBound - columns.target.lowerBound)
        let chip = NSRect(x: columns.target.lowerBound, y: rect.midY - 8, width: targetWidth, height: 16)
        (hasProblem ? CueListLook.problem.withAlphaComponent(0.18 * dim) : NSColor.white.withAlphaComponent(0.09 * dim)).setFill()
        NSBezierPath(roundedRect: chip, xRadius: 4, yRadius: 4).fill()
        text(row.cue.target.title, font: Self.targetFont,
             color: hasProblem ? CueListLook.problem : .white.withAlphaComponent(0.7), dim: dim,
             in: (chip.minX + 5)...max(chip.maxX - 4, chip.minX + 5), rect)

        let action = NSMutableAttributedString(string: row.cue.actionTitle, attributes: [
            .foregroundColor: NSColor.white.withAlphaComponent(0.88 * dim),
        ])
        if let value = row.cue.valueTitle {
            action.append(NSAttributedString(string: " " + value, attributes: [.foregroundColor: NSColor.white.withAlphaComponent(0.5 * dim)]))
        }
        action.addAttribute(.font, value: Self.textFont, range: NSRange(location: 0, length: action.length))
        draw(action, in: columns.action, rect)
        if let name = columns.name {
            text(row.problem ?? row.cue.name, font: Self.textFont,
                 color: hasProblem ? CueListLook.problem : .white.withAlphaComponent(0.5), dim: dim, in: name, rect)
        }

        // The status; under the pointer, ▶ runs the cue now.
        let button = NSRect(x: columns.status.lowerBound, y: rect.midY - 10, width: Self.statusWidth, height: 20)
        if isHovered {
            if isOverStatus {
                NSColor.white.withAlphaComponent(0.12).setFill()
                NSBezierPath(roundedRect: button, xRadius: 6, yRadius: 6).fill()
            }
            SymbolImageCache.draw("play.fill", pointSize: 9, weight: .medium, color: .white.withAlphaComponent(isOverStatus ? 1 : 0.45),
                                  centeredIn: button, scale: window?.backingScaleFactor ?? 2)
            return
        }
        let fails = hasProblem || row.status == .failed
        let isFile = row.status == .loading || row.status == .ready
        text(fails ? Status.failed.text : row.status.text,
             font: fails ? .systemFont(ofSize: 10, weight: .heavy) : isFile ? .systemFont(ofSize: 9, weight: .semibold) : .systemFont(ofSize: 10),
             color: fails ? CueListLook.problem : isFile ? BeatClockLook.cyan : .white.withAlphaComponent(0.45),
             in: button.minX...button.maxX, rect, alignment: .center)
    }

    private func text(_ string: String, font: NSFont, color: NSColor, dim: CGFloat = 1, in column: ClosedRange<CGFloat>, _ row: NSRect,
                      alignment: NSTextAlignment = .left) {
        draw(NSAttributedString(string: string, attributes: [
            .font: font, .foregroundColor: color.withAlphaComponent(color.alphaComponent * dim),
        ]), in: column, row, alignment: alignment)
    }

    private func draw(_ string: NSAttributedString, in column: ClosedRange<CGFloat>, _ row: NSRect, alignment: NSTextAlignment = .left) {
        guard string.length > 0, column.upperBound > column.lowerBound else { return }
        let line = NSMutableAttributedString(attributedString: string)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
        let height = ceil(line.size().height)
        line.draw(with: NSRect(x: column.lowerBound, y: (row.midY - height / 2).rounded(), width: column.upperBound - column.lowerBound, height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self)
        trackingArea = area
        addTrackingArea(area)
    }

    override func mouseMoved(with event: NSEvent) { hover(at: event) }
    override func mouseEntered(with event: NSEvent) { hover(at: event) }
    override func mouseExited(with event: NSEvent) { hoveredID = nil }
    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        hover(at: event)
    }

    private func hover(at event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hoveredID = visibleRect.contains(point) ? index(at: point).map { rows[$0].cue.id } : nil
        isOverStatus = Columns(width: bounds.width).status.contains(point.x)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if index(at: point) == nil { super.mouseDown(with: event) } else { click(at: point) }
    }

    func click(at point: NSPoint) {
        guard let index = index(at: point) else { return }
        let id = rows[index].cue.id
        let columns = Columns(width: bounds.width)
        if point.x < columns.time.lowerBound - Self.gap / 2 {
            onToggleOn(id)
        } else if point.x >= columns.status.lowerBound {
            onRun(id)
        } else {
            onEdit(id)
        }
    }
}

/// The columns' names over the rows.
final class CueListColumnsView: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.16).setFill()
        bounds.fill(using: .sourceOver)
        FXLook.hairline.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill(using: .sourceOver)
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
        let columns = CueListTableView.Columns(width: bounds.width)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.38),
        ]
        for (title, column) in [("TIME", columns.time), ("TARGET", columns.target), ("ACTION", columns.action), ("NAME", columns.name)] {
            guard let column else { continue }
            let height = (title as NSString).size(withAttributes: attributes).height
            (title as NSString).draw(at: NSPoint(x: column.lowerBound, y: ((bounds.height - height) / 2).rounded()), withAttributes: attributes)
        }
    }
}
