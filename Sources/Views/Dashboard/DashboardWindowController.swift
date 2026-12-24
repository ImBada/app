import AppKit
import Combine

/// The Dashboard window (#132). Its controls' mappings work whether or not it is open
/// (`DashboardModel`).
@MainActor
final class DashboardWindowController: ToolWindowController, RestorableWindowController {
    nonisolated static let windowTitle = "Dashboard"
    nonisolated static let stateKey = "dashboardWindowState"
    nonisolated static let lastFrameKey = "dashboardLastWindowFrame"

    let model: DashboardModel
    private var changes: AnyCancellable?
    /// While editing the window has room for the strip too: its frame without that, and with it.
    private var growth: (before: NSRect, during: NSRect)?

    init(model: DashboardModel) {
        self.model = model
        super.init(stateKey: Self.stateKey, lastFrameKey: Self.lastFrameKey)
        model.showWindow = { [weak self] in self?.showWindow() }
        model.visibleColumns = { [weak self] in
            guard let self, let window = self.window else { return 8 }
            return DashboardWindowView.columns(in: self.savedFrame(of: window).width)
        }
        changes = model.changes.sink { [weak self] in self?.makeRoomForEditing() }
    }

    private var dashboardView: DashboardWindowView? { window?.contentView as? DashboardWindowView }

    override func present(at frame: NSRect?, makeKey: Bool) {
        let window = loadWindow()
        if openWindow == nil {
            place(window, at: frame)
        } else if let frame {
            window.setFrame(frame, display: true)
        }
        bringForward(window, makeKey: makeKey)
        dashboardView?.updateValues()
        stateRecorder.setNeedsSave()
    }

    override func makeWindow() -> NSWindow {
        let window = WindowChrome.makeToolWindow(title: Self.windowTitle, contentSize: DashboardWindowView.defaultSize)
        window.contentMinSize = DashboardWindowView.minimumSize
        let view = DashboardWindowView(model: model)
        view.fitWindow = { [weak self] in self?.fitWindow() }
        window.contentView = view
        return window
    }

    override func windowWillClose(_ notification: Notification) {
        // Editing and input mapping belong to the window: closing it ends both.
        dashboardView?.endTyping()
        model.setEditing(false)
        if model.midi.isMappingMode { model.midi.cancelMapping() }
        super.windowWillClose(notification)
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
        var size = DashboardWindowView.size(for: DashboardLook.size(columns: max(extent.columns, 4), rows: max(extent.rows, 2)))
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
