import AppKit

/// The Clips window. What is open where is followed whether or not the window is open (`ClipsModel`).
@MainActor
final class ClipsWindowController: ToolWindowController, RestorableWindowController {
    nonisolated static let windowTitle = "Clips"
    nonisolated static let stateKey = "clipsWindowState"
    nonisolated static let lastFrameKey = "clipsLastWindowFrame"

    let model: ClipsModel
    private let openLink: ((URL) -> Void)?
    private let miniDeck: (Int) -> MiniDeckController?
    private let showDeck: (Int) -> Void

    /// `showDeck` shows the window of a deck or mini deck, which opens if it was closed.
    init(model: ClipsModel, openLink: ((URL) -> Void)? = nil, miniDeck: @escaping (Int) -> MiniDeckController? = { _ in nil },
         showDeck: @escaping (Int) -> Void = { _ in }) {
        self.model = model
        self.openLink = openLink
        self.miniDeck = miniDeck
        self.showDeck = showDeck
        super.init(stateKey: Self.stateKey, lastFrameKey: Self.lastFrameKey)
    }

    override func present(at frame: NSRect?, makeKey: Bool) {
        let window = loadWindow()
        if openWindow == nil {
            place(window, at: frame)
        } else if let frame {
            window.setFrame(frame, display: true)
        }
        bringForward(window, makeKey: makeKey)
        model.windowDidOpen()
        stateRecorder.setNeedsSave()
    }

    override func makeWindow() -> NSWindow {
        let window = WindowChrome.makeToolWindow(title: Self.windowTitle, contentSize: ClipsWindowView.defaultSize)
        window.contentMinSize = ClipsWindowView.minimumSize
        window.contentView = ClipsWindowView(model: model, openLink: openLink, miniDeck: miniDeck, showDeck: showDeck)
        return window
    }

    override func windowWillClose(_ notification: Notification) {
        super.windowWillClose(notification)
        (window?.contentView as? ClipsWindowView)?.stop()
        model.windowDidClose()
    }
}
