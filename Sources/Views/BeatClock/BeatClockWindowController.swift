import AppKit

/// The BPM Clock window. The clock and its mappings work whether or not the window is open
/// (`BeatClockModel`).
@MainActor
final class BeatClockWindowController: ToolWindowController, RestorableWindowController {
    nonisolated static let windowTitle = "BPM Clock"
    nonisolated static let stateKey = "bpmClockWindowState"
    nonisolated static let lastFrameKey = "bpmClockLastWindowFrame"

    let model: BeatClockModel
    private let showDisplayTiming: () -> Void

    /// `showDisplayTiming` opens Settings at Display Timing, from the header's settings button.
    init(model: BeatClockModel, showDisplayTiming: @escaping () -> Void = {}) {
        self.model = model
        self.showDisplayTiming = showDisplayTiming
        super.init(stateKey: Self.stateKey, lastFrameKey: Self.lastFrameKey)
    }

    private var clockView: BeatClockWindowView? { window?.contentView as? BeatClockWindowView }

    override func present(at frame: NSRect?, makeKey: Bool) {
        if let window = openWindow {
            if let frame {
                window.setFrame(frame, display: true)
                clockView?.setActive(true)
            }
            bringForward(window, makeKey: makeKey)
            return
        }
        let window = loadWindow()
        place(window, at: frame)
        clockView?.setActive(true)
        bringForward(window, makeKey: makeKey)
        stateRecorder.setNeedsSave()
    }

    override func makeWindow() -> NSWindow {
        let height = BeatClockWindowView.contentHeight(showsDecks: !model.status.tiles.isEmpty)
        let window = WindowChrome.makeToolWindow(
            title: Self.windowTitle, contentSize: NSSize(width: BeatClockWindowView.defaultWidth, height: height)
        )
        window.contentView = BeatClockWindowView(model: model, showDisplayTiming: showDisplayTiming)
        return window
    }

    /// A frame set from outside, as by a layout, keeps the height the rows need.
    @objc func windowDidResize(_ notification: Notification) {
        clockView?.applyWindowHeight()
    }

    override func windowWillClose(_ notification: Notification) {
        super.windowWillClose(notification)
        // Input mapping belongs to the window: closing it ends mapping mode.
        if let midi = model.midi, midi.isMappingMode { midi.cancelMapping() }
        clockView?.setActive(false)
    }
}
