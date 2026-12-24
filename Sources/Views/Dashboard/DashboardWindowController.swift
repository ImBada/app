import AppKit
import Combine

/// The Dashboard window of one profile (#132, #334). Its controls' mappings work whether or not it is
/// open, while the profile is ON (`Dashboards`). `DashboardWindows` has them all.
@MainActor
final class DashboardWindowController: ToolWindowController, LayoutWindowController {
    /// The first profile's keep the names from before there were more.
    nonisolated static func stateKey(_ id: Int) -> String { key("dashboardWindowState", id) }
    nonisolated static func lastFrameKey(_ id: Int) -> String { key("dashboardLastWindowFrame", id) }

    private nonisolated static func key(_ name: String, _ id: Int) -> String {
        id == MIDIMappingStore.dashboardDeck ? name : "\(name)_\(id)"
    }

    let model: DashboardModel
    private let dashboards: Dashboards
    /// The menu of the profile's name in the header.
    var makeProfileMenu: () -> NSMenu = { NSMenu() }
    private var changes: AnyCancellable?
    /// While editing the window has room for the strip too: its frame without that, and with it.
    private var growth: (before: NSRect, during: NSRect)?

    init(model: DashboardModel, dashboards: Dashboards) {
        self.model = model
        self.dashboards = dashboards
        super.init(stateKey: Self.stateKey(model.profile.id), lastFrameKey: Self.lastFrameKey(model.profile.id))
        model.visibleColumns = { [weak self] in
            guard let self, let window = self.window else { return 8 }
            return DashboardWindowView.columns(in: self.savedFrame(of: window).width)
        }
        changes = model.changes.sink { [weak self] in
            guard let self else { return }
            window?.title = model.profile.title
            makeRoomForEditing()
        }
    }

    private var dashboardView: DashboardWindowView? { window?.contentView as? DashboardWindowView }

    override func present(at frame: NSRect?, makeKey: Bool) {
        let window = loadWindow()
        if openWindow == nil {
            place(window, at: frame)
        } else if let frame {
            window.setFrame(Self.atLeastMinimum(frame), display: true)
        }
        dashboards.windowDidOpen(model.profile.id)
        bringForward(window, makeKey: makeKey)
        dashboardView?.updateValues()
        stateRecorder.setNeedsSave()
    }

    override func move(_ window: NSWindow, to frame: NSRect) {
        super.move(window, to: Self.atLeastMinimum(frame))
    }

    /// `frame` with room for the header, from its top left. One saved before the OFF | ON switch can
    /// be narrower, and `setFrame` does not keep to `contentMinSize`.
    static func atLeastMinimum(_ frame: NSRect) -> NSRect {
        let minimum = DashboardWindowView.minimumSize
        let size = NSSize(width: max(frame.width, minimum.width), height: max(frame.height, minimum.height))
        return NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
    }

    override func makeWindow() -> NSWindow {
        let window = WindowChrome.makeToolWindow(title: model.profile.title, contentSize: DashboardWindowView.defaultSize)
        window.contentMinSize = DashboardWindowView.minimumSize
        let view = DashboardWindowView(model: model)
        view.fitWindow = { [weak self] in self?.fitWindow() }
        view.makeProfileMenu = { [weak self] in self?.makeProfileMenu() ?? NSMenu() }
        window.contentView = view
        return window
    }

    override func windowWillClose(_ notification: Notification) {
        // Editing and input mapping belong to the window: closing it ends both.
        dashboardView?.endTyping()
        model.setEditing(false)
        if model.midi.isMappingMode { model.midi.cancelMapping() }
        dashboards.windowDidClose(model.profile.id)
        super.windowWillClose(notification)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        dashboards.windowDidBecomeKey(model.profile.id)
    }

    // MARK: - Taking another's place

    /// Opens this closed window where `other` is, as large as it last was, and closes that one.
    func replace(_ other: DashboardWindowController) {
        // Without the room for its strip.
        other.model.setEditing(false)
        guard let old = other.openWindow else { return showWindow() }
        let window = loadWindow()
        let behaviors = (old.animationBehavior, window.animationBehavior)
        // One turns into the other: neither zooms in or out.
        old.animationBehavior = .none
        window.animationBehavior = .none
        present(at: Self.frame((lastFrame ?? old.frame).size, from: old.frame, in: old.screen), makeKey: true)
        old.close()
        (old.animationBehavior, window.animationBehavior) = behaviors
    }

    /// Opens this closed window where it last was, or on `frame`, and further down to the right while
    /// one of `others` has its corner there. Up or to the left where the screen ends: AppKit moves a
    /// window it opens inside the screen, which could put it on top of the other.
    func showWindow(near frame: NSRect, beside others: [NSRect]) {
        var frame = lastFrame ?? frame
        func area(_ rect: NSRect) -> CGFloat { rect.width * rect.height }
        let visible = NSScreen.screens.map(\.visibleFrame).filter { $0.intersects(frame) }
            .max { area($0.intersection(frame)) < area($1.intersection(frame)) } ?? .infinite
        frame.origin.x = max(min(frame.minX, visible.maxX - frame.width), visible.minX)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        let step = NSSize(width: frame.maxX + 30 > visible.maxX ? -30 : 30, height: frame.minY - 30 < visible.minY ? 30 : -30)
        while others.contains(where: { abs($0.minX - frame.minX) < 15 && abs($0.maxY - frame.maxY) < 15 }) {
            frame.origin.x += step.width
            frame.origin.y = min(frame.minY + step.height, visible.maxY - frame.height)
        }
        present(at: frame, makeKey: true)
    }

    // MARK: - Room for editing

    /// Grows the window by the strip as editing starts, so the controls keep their room, and
    /// takes that away again after.
    private func makeRoomForEditing() {
        guard let window = openWindow, model.isEditing != (growth != nil) else { return }
        let minimum = DashboardWindowView.minimumSize
        if model.isEditing {
            let before = window.frame
            let size = NSSize(width: max(before.width, DashboardWindowView.editingWidth), height: before.height + DashboardStripView.height)
            let during = Self.frame(size, from: before, in: window.screen)
            growth = (before, during)
            window.contentMinSize = NSSize(width: DashboardWindowView.editingWidth, height: minimum.height + DashboardStripView.height)
            dashboardView?.reconcile()
            window.setFrame(during, display: true)
            // AppKit makes it no taller than the screen.
            growth = (before, window.frame)
            dashboardView?.endTyping()
        } else {
            let frame = savedFrame(of: window)
            growth = nil
            window.contentMinSize = minimum
            dashboardView?.reconcile()
            window.setFrame(frame, display: true)
        }
    }

    /// Without the room for editing.
    override func savedFrame(of window: NSWindow) -> NSRect {
        guard let growth else { return window.frame }
        let frame = window.frame
        guard frame != growth.during else { return growth.before }
        let size = NSSize(width: frame.width - (growth.during.width - growth.before.width),
                          height: frame.height - (growth.during.height - growth.before.height))
        return NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
    }

    var layoutFrame: NSRect? { openWindow.map(savedFrame) }

    /// `size` with the top left of `frame`, moved up as far as it takes to show its bottom, where
    /// the strip is, and to the left to reach no further over that edge than `frame` does.
    private static func frame(_ size: NSSize, from frame: NSRect, in screen: NSScreen?) -> NSRect {
        var result = NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
        guard let visible = screen?.visibleFrame else { return result }
        result.origin.x = max(min(result.minX, max(visible.maxX, frame.maxX) - size.width), min(visible.minX, frame.minX))
        result.origin.y = min(max(result.minY, visible.minY), max(visible.maxY, frame.maxY) - size.height)
        return result
    }

    // MARK: - Fitting the controls

    /// The window around all the controls, from its top left.
    private func fittingFrame(for window: NSWindow, isEditing: Bool) -> NSRect {
        let extent = model.controls.extent
        var size = DashboardWindowView.size(for: DashboardLook.size(columns: max(extent.columns, 5), rows: max(extent.rows, 2)))
        if isEditing {
            size.width = max(size.width, DashboardWindowView.editingWidth)
            size.height += DashboardStripView.height
        }
        if let visible = window.screen?.visibleFrame {
            size = NSSize(width: min(size.width, visible.width), height: min(size.height, visible.height))
        }
        return Self.frame(window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size, from: window.frame, in: window.screen)
    }

    private func fitWindow() {
        guard let window = openWindow else { return }
        let without = fittingFrame(for: window, isEditing: false)
        window.setFrame(growth == nil ? without : fittingFrame(for: window, isEditing: true), display: true)
        // It still fits once the strip is gone.
        if growth != nil { growth = (without, window.frame) }
    }

    /// A double-click on the header makes it as large as the controls, where the system zooms
    /// windows with it.
    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        fitWindow()
        return false
    }
}
