import AppKit
import SwiftUI

// MARK: - Floating Child Panel Controller

@MainActor
final class SourcePickerPanelController: ObservableObject {
    @Published private(set) var isPresented = false
    @Published private(set) var isHoveringButton = false

    weak var anchorView: NSView?

    private let renderHub = SourcePreviewRenderHub()
    private var isHoveringPanel = false
    private var panel: SourcePickerPanel?
    private var containerView: HoverTrackingContainerView?
    private var hostingView: NSHostingView<WebBrowserSourcePickerPanelContent>?
    private var closeTask: Task<Void, Never>?
    private var windowObservers: [NSObjectProtocol] = []
    private var outsideClickMonitor: Any?
    private weak var activeTab: WebBrowserTab?

    private static let hoverCloseDelay: Duration = .milliseconds(200)

    func setButtonHovering(_ hovering: Bool, tab: WebBrowserTab, media: WebBrowserDetectedMedia) {
        isHoveringButton = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
            present(tab: tab, media: media)
        } else {
            scheduleCloseIfNotHovered()
        }
    }

    func relayoutIfNeeded(tab: WebBrowserTab, media: WebBrowserDetectedMedia) {
        guard isPresented, let panel, let hostingView else { return }
        let placement = resolvedPlacement(for: tab, expectedCount: media.sourceCount)
        let content = makeContentView(tab: tab, expectedCount: media.sourceCount, opensAbove: placement.opensAbove)
        hostingView.rootView = content
        applyPanelFrame(panel, frame: placement.frame)
    }

    func dismissImmediately() {
        closeTask?.cancel()
        closeTask = nil
        isHoveringPanel = false

        activeTab?.stopDetectedSourcePreview()
        activeTab = nil
        renderHub.stop()

        removeObserversAndMonitors()

        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        if isPresented {
            isPresented = false
        }
    }

    private func present(tab: WebBrowserTab, media: WebBrowserDetectedMedia) {
        guard media.sourceCount > 1,
              let anchorView,
              let parentWindow = anchorView.window else { return }

        let tabChanged = activeTab !== tab
        if tabChanged {
            activeTab?.stopDetectedSourcePreview()
        }
        activeTab = tab

        let placement = resolvedPlacement(for: tab, expectedCount: media.sourceCount)
        let content = makeContentView(tab: tab, expectedCount: media.sourceCount, opensAbove: placement.opensAbove)
        if panel == nil {
            createPanel(content: content)
        } else if let hostingView {
            hostingView.rootView = content
        }

        guard let panel, let containerView else { return }

        applyPanelFrame(panel, frame: placement.frame)

        if !isPresented || tabChanged || panel.parent !== parentWindow {
            panel.parent?.removeChildWindow(panel)
            parentWindow.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
            isPresented = true
            installObserversAndMonitors(for: parentWindow)
        }

        renderHub.start(for: containerView)
        tab.startDetectedSourcePreview()
    }

    private func createPanel(content: WebBrowserSourcePickerPanelContent) {
        let newPanel = SourcePickerPanel(
            contentRect: NSRect(origin: .zero, size: content.preferredPanelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.isReleasedWhenClosed = false
        newPanel.hidesOnDeactivate = true
        newPanel.acceptsMouseMovedEvents = true
        newPanel.ignoresMouseEvents = false

        let hosting = NSHostingView(rootView: content)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        let container = HoverTrackingContainerView(frame: .zero)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.onHoverChange = { [weak self] hovering in
            Task { @MainActor [weak self] in
                self?.setPanelHovering(hovering)
            }
        }
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        newPanel.contentView = container
        self.panel = newPanel
        self.containerView = container
        self.hostingView = hosting
    }

    private func makeContentView(
        tab: WebBrowserTab,
        expectedCount: Int,
        opensAbove: Bool
    ) -> WebBrowserSourcePickerPanelContent {
        WebBrowserSourcePickerPanelContent(
            tab: tab,
            expectedCount: expectedCount,
            opensAbove: opensAbove,
            renderHub: renderHub,
            onSelect: { [weak self] item in
                tab.selectDetectedSource(id: item.id)
                self?.dismissImmediately()
            }
        )
    }

    private func resolvedPlacement(
        for tab: WebBrowserTab,
        expectedCount: Int
    ) -> (frame: NSRect, opensAbove: Bool) {
        let probe = makeContentView(tab: tab, expectedCount: expectedCount, opensAbove: false)
        let size = probe.preferredPanelSize
        guard let anchorView, let parentWindow = anchorView.window, size.width > 0, size.height > 0 else {
            return (.zero, false)
        }

        let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorOnScreen = parentWindow.convertToScreen(anchorInWindow)

        let windowBounds = parentWindow.frame.insetBy(dx: 8, dy: 8)
        let screenBounds = (parentWindow.screen ?? NSScreen.main)?.visibleFrame.insetBy(dx: 8, dy: 8) ?? windowBounds

        // Prefer staying within both the window and the visible screen; never push left edge offscreen.
        let maxRight = min(windowBounds.maxX, screenBounds.maxX)
        let minLeft = max(screenBounds.minX, min(windowBounds.minX, maxRight - size.width))
        let maxOriginX = max(screenBounds.minX, min(maxRight - size.width, screenBounds.maxX - size.width))
        var x = anchorOnScreen.maxX - size.width
        x = min(max(x, minLeft), maxOriginX)

        let availableBelow = anchorOnScreen.minY - screenBounds.minY
        let availableAbove = screenBounds.maxY - anchorOnScreen.maxY
        let opensAbove = availableBelow < size.height && availableAbove > availableBelow
        let y: CGFloat
        if opensAbove {
            y = min(anchorOnScreen.maxY, max(screenBounds.minY, screenBounds.maxY - size.height))
        } else {
            y = max(screenBounds.minY, anchorOnScreen.minY - size.height)
        }
        return (NSRect(origin: NSPoint(x: floor(x), y: floor(y)), size: size), opensAbove)
    }

    private func applyPanelFrame(_ panel: SourcePickerPanel, frame: NSRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
    }

    private func setPanelHovering(_ hovering: Bool) {
        isHoveringPanel = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
        } else {
            scheduleCloseIfNotHovered()
        }
    }

    private func scheduleCloseIfNotHovered() {
        closeTask?.cancel()
        closeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.hoverCloseDelay)
            guard let self, !Task.isCancelled else { return }
            if !self.isHoveringButton && !self.isHoveringPanel {
                self.dismissImmediately()
            }
        }
    }

    private func installObserversAndMonitors(for parentWindow: NSWindow) {
        removeObserversAndMonitors()
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
            NSWindow.willMiniaturizeNotification,
            NSWindow.didResizeNotification,
        ]
        for name in names {
            let obs = center.addObserver(forName: name, object: parentWindow, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.dismissImmediately()
                }
            }
            windowObservers.append(obs)
        }
        let appObs = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismissImmediately()
            }
        }
        windowObservers.append(appObs)

        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            var consumeEvent = false
            MainActor.assumeIsolated {
                guard let self, self.isPresented else { return }
                if event.type == .keyDown {
                    if event.keyCode == 53 { // Escape
                        self.dismissImmediately()
                        consumeEvent = true
                    }
                    return
                }
                if let panel = self.panel, event.window === panel {
                    return
                }
                if let anchorView = self.anchorView,
                   let anchorWindow = anchorView.window,
                   event.window === anchorWindow {
                    let pt = anchorView.convert(event.locationInWindow, from: nil)
                    if anchorView.bounds.contains(pt) {
                        return
                    }
                }
                self.dismissImmediately()
            }
            return consumeEvent ? nil : event
        }
    }

    private func removeObserversAndMonitors() {
        let center = NotificationCenter.default
        for obs in windowObservers {
            center.removeObserver(obs)
        }
        windowObservers.removeAll()

        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    deinit {
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
    }
}

private final class SourcePickerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class HoverTrackingContainerView: NSView {
    var onHoverChange: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChange?(false)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

struct SourcePickerAnchorView: NSViewRepresentable {
    let controller: SourcePickerPanelController

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        controller.anchorView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        controller.anchorView = nsView
    }
}
