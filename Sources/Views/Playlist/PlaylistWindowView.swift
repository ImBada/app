import AppKit
import Combine

/// The strip between the sidebar and the playlist that drags the sidebar's width.
final class PlaylistSidebarResizeHandle: NSView {
    static let width: CGFloat = 9
    /// Called with the pointer's x in the window while dragging.
    var onDrag: (CGFloat) -> Void = { _ in }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.06).setFill()
        NSRect(x: 3, y: 0, width: 3, height: bounds.height).fill()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    /// Keeps the press here: passed up, a press at the top would move the window.
    override func mouseDown(with event: NSEvent) {}

    override func mouseDragged(with event: NSEvent) {
        onDrag(event.locationInWindow.x)
    }
}

/// A view that draws but takes no presses: they go to the views under it.
private final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The Playlist window's content: sidebar, resize handle, and either the playlist pane
/// or FastFind. The FastFind pane exists only while it is selected, as its search state
/// (Quick Look, the library popover) belongs to one visit.
final class PlaylistWindowView: NSView {
    let vm: PlaylistViewModel
    let sidebar: PlaylistSidebarView
    let content: PlaylistContentView
    private let resizeHandle = PlaylistSidebarResizeHandle()
    /// The header's color across the whole top, behind the sidebar header, the pane's toolbar
    /// and the hairline under them, as in the Layers and Master Output windows.
    private let headerBackground = NSView()
    /// The hairline under the header, drawn once across the sidebar, the resize handle and the
    /// pane. The panes keep a hidden divider in its place.
    private let headerHairline = PassthroughView()
    private(set) var fastFindView: PlaylistSearchView?
    private(set) var sidebarWidth: CGFloat = 180
    private weak var persistenceAlert: NSAlert?
    private var subscriptions: Set<AnyCancellable> = []
    private var needsReconcile = false
    private var headerDrag = WindowHeaderDrag()

    init(vm: PlaylistViewModel) {
        self.vm = vm
        sidebar = PlaylistSidebarView(vm: vm)
        content = PlaylistContentView(vm: vm)
        super.init(frame: NSRect(x: 0, y: 0, width: 560, height: 500))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(red: 0.09, green: 0.09, blue: 0.11, alpha: 1).cgColor
        resizeHandle.onDrag = { [weak self] x in self?.dragSidebar(to: x) }
        headerBackground.wantsLayer = true
        headerBackground.layer?.backgroundColor = FXLook.background.cgColor
        headerHairline.wantsLayer = true
        headerHairline.layer?.backgroundColor = FXLook.hairline.cgColor
        [headerBackground, sidebar, resizeHandle, content, headerHairline].forEach(addSubview)
        subscribe()
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    // MARK: Window Dragging from the Toolbars

    /// Whether a point is in the toolbars across the top, the sidebar header and the pane's
    /// toolbar, or the divider under them.
    private func isInHeader(_ point: NSPoint) -> Bool {
        point.y < PlaylistWindowLayout.toolbarHeight + 1
    }

    /// Takes presses in the toolbars except on their buttons and the sidebar resize handle:
    /// the title, the sidebar header's spacer and the panes' free space come here, so this
    /// view gets the first click on an inactive window and moves it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard isInHeader(convert(point, from: superview)) else { return hit }
        if hit is PlaylistSidebarResizeHandle { return hit }
        if let control = hit as? NSControl, !((control as? NSTextField).map { !$0.isEditable } ?? false) { return hit }
        return self
    }

    /// Like the title bar, the toolbars take the first click on an inactive window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return isInHeader(convert(event.locationInWindow, from: nil))
    }

    /// A Command-press moves the window without bringing it forward, as the title bar does.
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    /// The toolbars' free space moves the window as the title bar does, and a double-click
    /// there runs the system's title-bar action.
    override func mouseDown(with event: NSEvent) {
        guard let window, isInHeader(convert(event.locationInWindow, from: nil)) else {
            headerDrag.cancel()
            return super.mouseDown(with: event)
        }
        headerDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, headerDrag.mouseDragged(with: event, in: window) else { return super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard headerDrag.mouseUp() else { return super.mouseUp(with: event) }
    }

    // MARK: Layout

    /// The widest the sidebar may be at the current window width.
    private var maxSidebarWidth: CGFloat { min(300, bounds.width - 320) }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // The content starts at the top edge, so the header lines up with the Layers and
        // Master Output windows'.
        let top: CGFloat = 0
        let height = max(0, bounds.height - top)
        let hairlineY = PlaylistWindowLayout.toolbarHeight
        headerBackground.frame = NSRect(x: 0, y: 0, width: bounds.width, height: hairlineY + 1)
        headerHairline.frame = NSRect(x: 0, y: hairlineY, width: bounds.width, height: 1)
        var x: CGFloat = 0
        if vm.isSidebarVisible {
            let width = max(0, min(sidebarWidth, maxSidebarWidth))
            sidebar.frame = NSRect(x: 0, y: top, width: width, height: height)
            resizeHandle.frame = NSRect(x: width, y: top, width: PlaylistSidebarResizeHandle.width, height: height)
            x = resizeHandle.frame.maxX
        }
        let mainFrame = NSRect(x: x, y: top, width: max(0, bounds.width - x), height: height)
        content.frame = mainFrame
        fastFindView?.frame = mainFrame
    }

    private func dragSidebar(to x: CGFloat) {
        sidebarWidth = max(PlaylistWindowLayout.minSidebarWidth, min(maxSidebarWidth, x))
        needsLayout = true
    }

    // MARK: View model

    private func subscribe() {
        let refresh: (Any) -> Void = { [weak self] _ in self?.setNeedsReconcile() }
        vm.$isSidebarVisible.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$selectedPlaylistID.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$persistenceErrorMessage.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
    }

    private func setNeedsReconcile() {
        guard !needsReconcile else { return }
        needsReconcile = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconcile else { return }
            self.reconcile()
        }
    }

    func reconcile() {
        needsReconcile = false
        let showsSidebar = vm.isSidebarVisible
        if sidebar.isHidden == showsSidebar {
            // A rename in the sidebar is kept, as clicking elsewhere would keep it.
            if !showsSidebar { sidebar.commitPendingEdit() }
            sidebar.isHidden = !showsSidebar
            resizeHandle.isHidden = !showsSidebar
            needsLayout = true
        }
        updateFastFind()
        updatePersistenceAlert()
    }

    private func updateFastFind() {
        let showsFastFind = vm.isFastFindSelected
        if showsFastFind, fastFindView == nil {
            let pane = PlaylistSearchView(model: vm.fastFind, playlist: vm)
            fastFindView = pane
            addSubview(pane, positioned: .below, relativeTo: headerHairline)
            needsLayout = true
        } else if !showsFastFind, let pane = fastFindView {
            removeFastFind(pane)
        }
        content.isHidden = showsFastFind
    }

    /// Closes Quick Look and the library popover, and saves the search.
    private func removeFastFind(_ pane: PlaylistSearchView) {
        pane.detach()
        pane.removeFromSuperview()
        fastFindView = nil
    }

    /// The window is closing: keep edits in progress and close FastFind.
    func windowWillClose() {
        content.windowWillClose()
        sidebar.commitPendingEdit()
        if let pane = fastFindView { removeFastFind(pane) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { reconcile() }
    }

    // MARK: Persistence alert

    private func updatePersistenceAlert() {
        guard let message = vm.persistenceErrorMessage else {
            if let alert = persistenceAlert { window?.endSheet(alert.window) }
            return
        }
        guard persistenceAlert == nil, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Playlist Library Is Read-Only"
        alert.informativeText = message
        let hasBackup = vm.recoveryBackupURL != nil
        if hasBackup {
            alert.addButton(withTitle: "Reveal Backup")
            alert.addButton(withTitle: "Start New Library").hasDestructiveAction = true
            alert.addButton(withTitle: "Keep Read Only").keyEquivalent = "\u{1b}"
        } else {
            alert.addButton(withTitle: "OK")
        }
        persistenceAlert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.persistenceAlert = nil
            let vm = self.vm
            // Dismissed first: starting a new library can fail with a new message,
            // which then gets its own alert instead of being cleared with this one.
            vm.dismissPersistenceError()
            if hasBackup {
                switch response {
                case .alertFirstButtonReturn:
                    if let url = vm.recoveryBackupURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                case .alertSecondButtonReturn: vm.startNewLibraryAfterRecovery()
                default: break
                }
            }
        }
    }
}
