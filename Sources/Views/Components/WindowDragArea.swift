import SwiftUI

/// SwiftUI content whose free space moves the window, as `WindowDragBackground` does.
struct WindowDragArea<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .background(WindowDragBackground())
    }
}

/// Background for a SwiftUI header's free space (Settings, the Web Browser's toolbar, tab
/// strip and routing row, Master Output's title row): drags the window and snaps it, and a
/// double-click runs the system's title-bar action, through `WindowHeaderDrag`. It takes the
/// first click, so a drag coming from another app moves the window at once, as the title bar
/// did.
struct WindowDragBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowDragBackgroundView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class WindowDragBackgroundView: NSView {
    private var drag = WindowHeaderDrag()

    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        drag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        _ = drag.mouseDragged(with: event, in: window)
    }

    override func mouseUp(with event: NSEvent) {
        _ = drag.mouseUp()
    }
}
