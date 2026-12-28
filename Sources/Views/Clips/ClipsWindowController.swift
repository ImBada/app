import AppKit

/// The Clips window. What is open where is followed whether or not the window is open (`ClipsModel`).
@MainActor
final class ClipsWindowController: ToolWindowController, RestorableWindowController {
    nonisolated static let windowTitle = "Clips"
    nonisolated static let stateKey = "clipsWindowState"
    nonisolated static let lastFrameKey = "clipsLastWindowFrame"

    let model: ClipsModel
    private let openLink: ((URL) -> Void)?

    init(model: ClipsModel, openLink: ((URL) -> Void)? = nil) {
        self.model = model
        self.openLink = openLink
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
        window.contentView = ClipsWindowView(model: model, openLink: openLink)
        return window
    }

    override func windowWillClose(_ notification: Notification) {
        super.windowWillClose(notification)
        (window?.contentView as? ClipsWindowView)?.stop()
        model.windowDidClose()
    }
}
