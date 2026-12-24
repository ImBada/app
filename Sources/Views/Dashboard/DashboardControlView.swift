import AppKit

/// The Dashboard window's look and measures.
enum DashboardLook {
    /// From one cell to the next, and how much of it the control takes.
    static let pitch: CGFloat = 54
    static let gap: CGFloat = 4
    /// Around the cells.
    static let padding: CGFloat = 8
    static let cornerRadius: CGFloat = 7

    static let cyan = BeatClockLook.cyan
    /// Selecting and linking.
    static let purple = NSColor(srgbRed: 191 / 255, green: 90 / 255, blue: 242 / 255, alpha: 1)
    static let selection = NSColor(srgbRed: 205 / 255, green: 120 / 255, blue: 1, alpha: 0.95)
    static let paleLink = NSColor(srgbRed: 226 / 255, green: 182 / 255, blue: 1, alpha: 1)
    static let text = NSColor.white.withAlphaComponent(0.82)
    static let dimText = NSColor.white.withAlphaComponent(0.4)

    static func frame(of place: DashboardPlace) -> NSRect {
        NSRect(x: padding + CGFloat(place.x) * pitch, y: padding + CGFloat(place.y) * pitch,
               width: CGFloat(place.width) * pitch - gap, height: CGFloat(place.height) * pitch - gap)
    }

    /// The size of that many cells with the padding around them.
    static func size(columns: Int, rows: Int) -> NSSize {
        NSSize(width: CGFloat(columns) * pitch - gap + padding * 2, height: CGFloat(rows) * pitch - gap + padding * 2)
    }

    static func cell(at point: NSPoint) -> (x: Int, y: Int) {
        (Int(((point.x - padding + gap / 2) / pitch).rounded(.down)), Int(((point.y - padding + gap / 2) / pitch).rounded(.down)))
    }

    static func blend(_ tint: NSColor, _ fraction: CGFloat) -> NSColor {
        FXLook.background.blended(withFraction: fraction, of: tint) ?? tint
    }
}

/// A knob, fader or button of the Dashboard. In mapping mode a click picks it for the next input;
/// in edit mode the grid takes the pointer.
@MainActor
final class DashboardControlView: NSView {
    /// What it draws.
    struct Look: Equatable {
        enum Mapping: Equatable {
            case unmapped
            case waiting
            case mapped(String)
        }

        var kind: DashboardControl.Kind
        var title: String
        /// In place of the title where that does not fit.
        var shortTitle: String?
        /// None of what it links to is there, or it links to nothing.
        var isIdle = false
        /// A knob's or fader's position.
        var value: Float = 0
        var isOn = false
        /// In place of the title while it turns.
        var readout: String?
        var isEditing = false
        var isSelected = false
        var isHovered = false
        /// Nil outside mapping mode.
        var mapping: Mapping?
    }

    private(set) var control: DashboardControl
    private let model: DashboardModel
    private(set) var look: Look

    /// A knob's whole way, in points of the drag.
    private static let knobTravel: CGFloat = 140
    private enum Press {
        case knob(from: NSPoint, value: Float)
        case fader
        case button
    }
    private var press: Press?
    private var hoverArea: NSTrackingArea?
    private var isHovering = false { didSet { if isHovering != oldValue { update() } } }

    init(control: DashboardControl, model: DashboardModel) {
        self.control = control
        self.model = model
        look = Look(kind: control.kind, title: control.title)
        super.init(frame: DashboardLook.frame(of: control.place))
        update()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// Played from another of the app's windows with the first click, as a controller would be.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { NSApp.isActive }

    // MARK: State

    func show(_ control: DashboardControl) {
        self.control = control
        update()
        updateToolTip()
    }

    /// Whether the pointer is over it in edit mode, where the grid follows it.
    var isHoveredInEditing = false { didSet { if isHoveredInEditing != oldValue { update() } } }

    /// Reads what it shows again, and redraws if that changed.
    func update() {
        // A knob's value changes in the store while the edits stay the same.
        let control = model.profile.control(control.id) ?? control
        self.control = control
        // In mapping mode its input stands below.
        var look = Look(kind: control.kind, title: model.midi.isMappingMode ? control.title : model.title(of: control))
        if !model.midi.isMappingMode { look.shortTitle = model.shortTitle(of: control) }
        look.isIdle = !control.links.contains { model.reach.isThere($0.target) }
        if control.kind == .button {
            look.isOn = model.isOn(control)
        } else {
            look.value = model.shownValue(of: control)
            if isTurning { look.readout = readout(control, look.value) }
        }
        look.isEditing = model.isEditing
        look.isSelected = model.selection.contains(control.id)
        look.isHovered = model.isEditing ? isHoveredInEditing : isHovering
        if model.midi.isMappingMode {
            let maps = model.midi.store.mappings(for: .dashboard(control.mappingTarget))
            look.mapping = model.midi.store.pendingDashboard == control.mappingTarget ? .waiting
                : maps.isEmpty ? .unmapped : .mapped(maps.map(\.shortInput).joined(separator: " / "))
        }
        guard look != self.look else { return }
        self.look = look
        needsDisplay = true
    }

    private var isTurning: Bool {
        switch press {
        case .knob?, .fader?: return true
        case .button?, nil: return false
        }
    }

    /// The linked control's own value with one link, else how far it is turned.
    private func readout(_ control: DashboardControl, _ value: Float) -> String {
        if control.links.count == 1, let link = control.links.first, let now = model.reach.value(of: link.target) {
            return link.target.text(for: now)
        }
        return "\(Int((value * 100).rounded()))%"
    }

    private func updateToolTip() {
        let store = model.midi.store
        let target = MappingTarget.dashboard(control.mappingTarget)
        let text: String
        if store.isMappingMode {
            text = store.pendingDashboard == control.mappingTarget
                ? (control.kind == .button ? "Press a MIDI button, OSC control, or keyboard key to assign..."
                    : "Move a MIDI knob or fader, or an OSC control, to assign...")
                : "Click to assign \(control.kind == .button ? "MIDI/OSC/Key" : "MIDI/OSC") → \(control.title)"
                    + (store.displayString(for: target).map { "\nAssigned: \($0)" } ?? "")
        } else {
            text = ([control.title] + control.links.map(\.target.title)
                + [store.displayString(for: target)].compactMap { $0 }).joined(separator: "\n")
        }
        if toolTip != text { toolTip = text }
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func mouseDown(with event: NSEvent) {
        if model.midi.isMappingMode {
            model.midi.selectDashboardForMapping(control.mappingTarget)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        switch control.kind {
        case .knob:
            press = .knob(from: point, value: model.shownValue(of: control))
            update()
        case .fader:
            press = .fader
            slide(to: point)
        case .button:
            press = .button
            model.press(control.id, from: .pointer)
            update()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch press {
        case .knob(let from, let value)?:
            // Up and right turn it up. Past an end it turns back at once.
            let moved = Float((from.y - point.y + point.x - from.x) / Self.knobTravel)
            let next = value + moved
            if next < 0 || next > 1 { press = .knob(from: point, value: min(max(next, 0), 1)) }
            model.turn(control.id, to: next)
        case .fader?:
            slide(to: point)
        case .button?, nil:
            return
        }
        update()
    }

    override func mouseUp(with event: NSEvent) { endPress() }

    /// Gone while pressed, it may not hear the mouse come up.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endPress() }
    }

    private func endPress() {
        guard let press else { return }
        self.press = nil
        if case .button = press { model.release(control.id, from: .pointer) }
        update()
    }

    private func slide(to point: NSPoint) {
        let track = track
        let value = isHorizontal ? (point.x - track.minX) / track.width : (track.maxY - point.y) / track.height
        model.turn(control.id, to: Float(value))
        update()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        (superview as? DashboardGridView)?.menu(for: event)
    }

    // MARK: Drawing

    private var isHorizontal: Bool { control.place.width > control.place.height }

    /// Where a fader's thumb goes, middle to middle.
    private var track: NSRect {
        isHorizontal
            ? NSRect(x: 8, y: 4, width: max(bounds.width - 16, 1), height: bounds.height - 20)
            : NSRect(x: 0, y: 9, width: bounds.width, height: max(bounds.height - 28, 1))
    }

    override func draw(_ dirtyRect: NSRect) {
        if let mapping = look.mapping {
            drawMapping(mapping)
            return
        }
        if look.isEditing {
            (look.isSelected ? NSColor(srgbRed: 0.2, green: 0.125, blue: 0.247, alpha: 1)
                : look.isHovered ? NSColor(srgbRed: 0.125, green: 0.125, blue: 0.153, alpha: 1)
                : NSColor(srgbRed: 0.09, green: 0.09, blue: 0.114, alpha: 1)).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: DashboardLook.cornerRadius, yRadius: DashboardLook.cornerRadius).fill()
        }
        switch look.kind {
        case .knob: drawKnob()
        case .fader: drawFader()
        case .button: drawButton()
        }
    }

    private func drawTitle() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        let height = ceil(font.ascender - font.descender)
        let isTooLong = ceil((look.title as NSString).size(withAttributes: [.font: font]).width) > bounds.width
        ((look.readout ?? (isTooLong ? look.shortTitle : nil) ?? look.title) as NSString).draw(
            with: NSRect(x: 0, y: bounds.height - height, width: bounds.width, height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: look.isIdle ? DashboardLook.dimText : DashboardLook.text, .paragraphStyle: style])
    }

    private func drawKnob() {
        let diameter = max(min(bounds.width, bounds.height - 12), 10)
        let scale = diameter / 30
        let center = NSPoint(x: bounds.midX, y: diameter / 2)
        let alpha: CGFloat = look.isIdle ? 0.45 : 1
        // Degrees from the top, clockwise. The view is flipped, so growing angles turn clockwise.
        let angle = CGFloat(-135 + 270 * look.value)
        func point(_ radius: CGFloat) -> NSPoint {
            NSPoint(x: center.x + radius * scale * sin(angle * .pi / 180), y: center.y - radius * scale * cos(angle * .pi / 180))
        }
        func arc(to end: CGFloat, _ color: NSColor) {
            let path = NSBezierPath()
            path.appendArc(withCenter: center, radius: 11 * scale, startAngle: -225, endAngle: end - 90, clockwise: false)
            path.lineWidth = 2.2 * scale
            path.lineCapStyle = .round
            color.setStroke()
            path.stroke()
        }
        NSColor.white.withAlphaComponent(0.09 * alpha).setFill()
        let radius = 8.3 * scale
        NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)).fill()
        arc(to: 135, .white.withAlphaComponent(0.16 * alpha))
        if look.value > 0.004 { arc(to: angle, DashboardLook.cyan.withAlphaComponent(alpha)) }
        let pointer = NSBezierPath()
        pointer.move(to: point(3.5))
        pointer.line(to: point(7.8))
        pointer.lineWidth = 1.8 * scale
        pointer.lineCapStyle = .round
        NSColor.white.withAlphaComponent(alpha).setStroke()
        pointer.stroke()
        drawTitle()
    }

    private func drawFader() {
        let track = track
        let alpha: CGFloat = look.isIdle ? 0.45 : 1
        let value = CGFloat(look.value)
        let groove, fill, thumb, line: NSRect
        if isHorizontal {
            let x = track.minX + track.width * value
            groove = NSRect(x: track.minX, y: track.midY - 2, width: track.width, height: 4)
            fill = NSRect(x: track.minX, y: groove.minY, width: x - track.minX, height: 4)
            thumb = NSRect(x: x - 5.5, y: track.midY - 12, width: 11, height: 24)
            line = NSRect(x: thumb.midX - 0.5, y: thumb.minY + 3, width: 1, height: 18)
        } else {
            let y = track.maxY - track.height * value
            groove = NSRect(x: track.midX - 2, y: track.minY, width: 4, height: track.height)
            fill = NSRect(x: groove.minX, y: y, width: 4, height: track.maxY - y)
            thumb = NSRect(x: track.midX - 12, y: y - 5.5, width: 24, height: 11)
            line = NSRect(x: thumb.minX + 3, y: thumb.midY - 0.5, width: 18, height: 1)
        }
        NSColor.white.withAlphaComponent(0.15 * alpha).setFill()
        NSBezierPath(roundedRect: groove, xRadius: 2, yRadius: 2).fill()
        DashboardLook.cyan.withAlphaComponent(alpha).setFill()
        NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
        // Opaque, so the groove does not run through it.
        let shape = NSBezierPath(roundedRect: thumb, xRadius: 2.5, yRadius: 2.5)
        NSColor(white: look.isIdle ? 0.5 : 0.95, alpha: 1).setFill()
        shape.fill()
        NSColor.black.withAlphaComponent(0.5).setStroke()
        shape.lineWidth = 0.5
        shape.stroke()
        NSColor.black.withAlphaComponent(0.45).setFill()
        line.fill()
        drawTitle()
    }

    private func drawButton() {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        if look.isOn {
            DashboardLook.cyan.withAlphaComponent(0.3).setFill()
            DashboardLook.cyan.withAlphaComponent(0.85).setStroke()
        } else {
            NSColor.white.withAlphaComponent(look.isHovered && !look.isEditing ? 0.1 : 0.06).setFill()
            NSColor.white.withAlphaComponent(0.14).setStroke()
        }
        shape.fill()
        shape.stroke()
        let font = NSFont.systemFont(ofSize: bounds.width > DashboardLook.pitch ? 12 : 10.5, weight: .semibold)
        let area = bounds.insetBy(dx: 4, dy: 3)
        let isTooLong = height(of: look.title, font: font, width: area.width) > area.height
        drawCentered((isTooLong ? look.shortTitle : nil) ?? look.title, font: font,
                     color: look.isOn ? .white : look.isIdle ? DashboardLook.dimText : .white.withAlphaComponent(0.86), in: area)
    }

    /// Of all the lines it takes.
    private func height(of text: String, font: NSFont, width: CGFloat) -> CGFloat {
        ceil((text as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                             options: .usesLineFragmentOrigin, attributes: [.font: font]).height)
    }

    /// Text on as many lines as fit, in the middle.
    private func drawCentered(_ text: String, font: NSFont, color: NSColor, in rect: NSRect) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byWordWrapping
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        let height = min(ceil((text as NSString).boundingRect(with: rect.size, options: options, attributes: attributes).height), rect.height)
        (text as NSString).draw(with: NSRect(x: rect.minX, y: (rect.midY - height / 2).rounded(), width: rect.width, height: height),
                                options: options, attributes: attributes)
    }

    /// Its name and its input, in the mapping markers' colors.
    private func drawMapping(_ mapping: Look.Mapping) {
        let fill: NSColor, border: NSColor, detail: String
        switch mapping {
        case .waiting:
            (fill, border, detail) = (DashboardLook.blend(.systemOrange, 0.3), .systemOrange, "Waiting…")
        case .mapped(let input):
            (fill, border, detail) = (DashboardLook.blend(.systemGreen, look.isHovered ? 0.22 : 0.13), .systemGreen.withAlphaComponent(0.6), input)
        case .unmapped:
            (fill, border, detail) = (DashboardLook.blend(.systemOrange, look.isHovered ? 0.17 : 0.09), .systemOrange.withAlphaComponent(0.4), "–")
        }
        let width: CGFloat = mapping == .waiting ? 2 : 1
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: width / 2, dy: width / 2), xRadius: 6, yRadius: 6)
        fill.setFill()
        shape.fill()
        border.setStroke()
        shape.lineWidth = width
        shape.stroke()
        let half = NSRect(x: 3, y: bounds.midY - 15, width: bounds.width - 6, height: 15)
        drawCentered(look.title, font: .systemFont(ofSize: 9.5, weight: .semibold), color: .white.withAlphaComponent(0.9), in: half)
        drawCentered(detail, font: .systemFont(ofSize: 9, weight: .medium), color: .white.withAlphaComponent(0.7),
                     in: half.offsetBy(dx: 0, dy: 15))
    }
}

extension MIDIMap {
    /// The input without its device: "CC 21 (Ch1)", "Key Cmd+A" or "OSC /pad/1".
    var fullInput: String { isOSC ? "OSC \(inputDisplayString)" : inputDisplayString }

    /// The input in a few letters, for a control one cell wide: "CC 21", "Note 36", "Cmd+A" or the
    /// end of an OSC address.
    var shortInput: String {
        switch kind {
        case .midi: return "\(isCC ? "CC" : "Note") \(noteOrCC)"
        case .keyboard: return String(inputDisplayString.dropFirst("Key ".count))
        case .osc: return oscAddress?.split(separator: "/").last.map { "/\($0)" } ?? "OSC"
        }
    }
}
