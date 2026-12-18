import SwiftUI

struct WindowDragArea<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .background(WindowDragNSView())
    }
}

private struct WindowDragNSView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = DraggableView()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private class DraggableView: NSView {
    private var drag = WindowHeaderDrag()

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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

    override var mouseDownCanMoveWindow: Bool { true }
}
