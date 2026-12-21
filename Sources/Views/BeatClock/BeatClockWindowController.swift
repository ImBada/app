import AppKit

/// The BPM Clock window: open, closed and where, saved for launch and layouts. The clock and its
/// mappings work whether or not the window is open (`BeatClockModel`).
@MainActor
final class BeatClockWindowController: NSObject, NSWindowDelegate, RestorableWindowController {
    nonisolated static let windowTitle = "BPM Clock"
    nonisolated static let stateKey = "bpmClockWindowState"
    nonisolated static let lastFrameKey = "bpmClockLastWindowFrame"

    let model: BeatClockModel
    private let showDisplayTiming: () -> Void
    private var window: NSWindow?
    private lazy var stateRecorder = WindowStateRecorder(
        matching: { [weak self] in $0 === self?.window },
        save: { [weak self] in self?.saveState() }
    )
    /// Where the window was when it last closed, to open there again.
    private var lastClosedFrame: NSRect?

    /// `showDisplayTiming` opens Settings at Display Timing, from the header's settings button.
    init(model: BeatClockModel, showDisplayTiming: @escaping () -> Void = {}) {
        self.model = model
        self.showDisplayTiming = showDisplayTiming
        super.init()
    }

    var openWindow: NSWindow? { window.flatMap { $0.isVisible || $0.isMiniaturized ? $0 : nil } }
    private var clockView: BeatClockWindowView? { window?.contentView as? BeatClockWindowView }

    /// Opens the window, or brings it forward.
    func showWindow() {
        present(at: nil, makeKey: true)
    }

    /// Reopened at launch in front without becoming key: keys keep going to the window launch made key.
    func restoreWindow(at frame: NSRect?) {
        present(at: frame, makeKey: false)
    }

    private func present(at frame: NSRect?, makeKey: Bool) {
        if let window, window.isVisible || window.isMiniaturized {
            if let frame {
                window.setFrame(frame, display: true)
                clockView?.setActive(true)
            }
            if window.isMiniaturized { window.deminiaturize(nil) }
            if makeKey { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
            return
        }
        let target = window ?? makeWindow()
        window = target
        if let frame {
            target.setFrame(frame, display: false)
        } else if let frame = lastClosedFrame ?? SavedWindowFrame.load(forKey: Self.lastFrameKey),
                  SavedWindowFrame.isOnScreen(frame) {
            target.setFrame(frame, display: false)
        } else if !SavedWindowFrame.isOnScreen(target.frame) {
            target.center()
        }
        clockView?.setActive(true)
        if makeKey { target.makeKeyAndOrderFront(nil) } else { target.orderFront(nil) }
        stateRecorder.setNeedsSave()
    }

    private func makeWindow() -> NSWindow {
        let showsDecks = !model.status.tiles.isEmpty
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: BeatClockWindowView.defaultWidth,
                                height: BeatClockWindowView.contentHeight(showsDecks: showsDecks)),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        // The name shows in the header; the title stays set, hidden, for the Window menu.
        window.title = Self.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(window)
        WindowChrome.hideZoomButton(window)
        window.appearance = NSAppearance(named: .darkAqua)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = BeatClockWindowView(model: model, showDisplayTiming: showDisplayTiming)
        window.delegate = self
        window.center()
        return window
    }

    /// A frame set from outside, as by a layout, keeps the height the rows need.
    func windowDidResize(_ notification: Notification) {
        clockView?.applyWindowHeight()
    }

    func windowWillClose(_ notification: Notification) {
        if let frame = window?.frame {
            lastClosedFrame = frame
            SavedWindowFrame.store(frame, forKey: Self.lastFrameKey)
        }
        // Still visible inside `windowWillClose`: clear the open-window entry directly. Not when
        // quitting: AppKit closes every window after the save at quit (`AppTermination`).
        if !AppTermination.hasBegun {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
        }
        // Input mapping belongs to the window: closing it ends mapping mode.
        if let midi = model.midi, midi.isMappingMode { midi.cancelMapping() }
        clockView?.setActive(false)
    }

    /// Whether the window is open and where: saved at quit and whenever it changes (`stateRecorder`).
    func saveState() {
        guard let window, window.isVisible || window.isMiniaturized else {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
            return
        }
        SavedWindowFrame.store(window.frame, forKey: Self.stateKey)
        SavedWindowFrame.store(window.frame, forKey: Self.lastFrameKey)
    }
}
