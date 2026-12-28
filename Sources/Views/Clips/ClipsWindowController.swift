import AppKit
import Combine

/// The window of one Clips. What is open where is followed whether or not it is open (`ClipsModel`).
/// `ClipsWindows` has them all.
@MainActor
final class ClipsWindowController: ProfileWindowController {
    nonisolated static func stateKey(_ id: Int) -> String { ClipLibrary.key("clipsWindowState", id) }
    nonisolated static func lastFrameKey(_ id: Int) -> String { ClipLibrary.key("clipsLastWindowFrame", id) }

    let model: ClipsModel
    private let recent: RecentProfiles
    private let openLink: ((URL) -> Void)?
    private let miniDeck: (Int) -> MiniDeckController?
    private let showDeck: (Int) -> Void
    private var changes: AnyCancellable?

    /// `showDeck` shows the window of a deck or mini deck, which opens if it was closed.
    init(model: ClipsModel, recent: RecentProfiles, openLink: ((URL) -> Void)? = nil, miniDeck: @escaping (Int) -> MiniDeckController? = { _ in nil },
         showDeck: @escaping (Int) -> Void = { _ in }) {
        self.model = model
        self.recent = recent
        self.openLink = openLink
        self.miniDeck = miniDeck
        self.showDeck = showDeck
        super.init(stateKey: Self.stateKey(model.library.id), lastFrameKey: Self.lastFrameKey(model.library.id))
        changes = model.changes.sink { [weak self] in
            guard let self, let window, window.title != self.model.library.title else { return }
            window.title = self.model.library.title
        }
    }

    override var minimumSize: NSSize { ClipsWindowView.minimumSize }

    override func present(at frame: NSRect?, makeKey: Bool) {
        let window = loadWindow()
        (window.contentView as? ClipsWindowView)?.start()
        if openWindow == nil {
            place(window, at: frame)
        } else if let frame {
            window.setFrame(atLeastMinimum(frame), display: true)
        }
        recent.windowDidOpen(model.library.id)
        bringForward(window, makeKey: makeKey)
        model.windowDidOpen()
        stateRecorder.setNeedsSave()
    }

    override func makeWindow() -> NSWindow {
        let window = WindowChrome.makeToolWindow(title: model.library.title, contentSize: ClipsWindowView.defaultSize)
        window.contentMinSize = minimumSize
        let view = ClipsWindowView(model: model, openLink: openLink, miniDeck: miniDeck, showDeck: showDeck)
        view.makeNameMenu = { [weak self] in self?.makeProfileMenu() ?? NSMenu() }
        window.contentView = view
        return window
    }

    override func windowWillClose(_ notification: Notification) {
        super.windowWillClose(notification)
        (window?.contentView as? ClipsWindowView)?.stop()
        model.windowDidClose()
        recent.windowDidClose(model.library.id)
    }

    func windowDidBecomeKey(_ notification: Notification) { recent.windowDidBecomeKey(model.library.id) }
}
