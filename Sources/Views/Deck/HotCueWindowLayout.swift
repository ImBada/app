import SwiftUI
import QuartzCore

struct HotCueRevealView: View {
    @ObservedObject var presentation: HotCuePresentation
    let player: PlayerViewModel
    let midi: MIDIViewModel
    let labelWidth: CGFloat
    let isExpanded: Bool

    var body: some View {
        if isExpanded || presentation.revealHeight > 0 {
            DeckHotCueReveal(player: player, midi: midi, presentation: presentation,
                             labelWidth: labelWidth, isExpanded: isExpanded)
                .frame(height: presentation.revealHeight)
        }
    }
}

/// Hosts the AppKit hot cue row until the deck itself moves to AppKit.
private struct DeckHotCueReveal: NSViewRepresentable {
    let player: PlayerViewModel
    let midi: MIDIViewModel
    let presentation: HotCuePresentation
    let labelWidth: CGFloat
    let isExpanded: Bool

    func makeNSView(context: Context) -> DeckHotCueRevealView {
        DeckHotCueRevealView(player: player, midi: midi, presentation: presentation)
    }

    func updateNSView(_ view: DeckHotCueRevealView, context: Context) {
        view.isExpanded = isExpanded
        view.row.labelWidth = labelWidth
        view.needsLayout = true
    }
}

/// Grow downwards by exactly one row, preserving the preview and waveform sizes.
struct HotCueWindowLayout: NSViewRepresentable {
    static let expandedHeight = HotCuePresentation.expandedHeight
    let isExpanded: Bool
    let presentation: HotCuePresentation
    @Binding var panelHeight: CGFloat?
    @Binding var minimumHeight: CGFloat

    func makeNSView(context: Context) -> LayoutView { LayoutView() }

    func updateNSView(_ view: LayoutView, context: Context) {
        let targetChanged = view.isExpanded != isExpanded
        view.isExpanded = isExpanded
        view.onRevealHeightChange = { presentation.reveal(to: $0) }
        view.onPanelHeightChange = { panelHeight = $0 }
        view.onMinimumHeightChange = { minimumHeight = $0 }
        // Window resizing already triggers layout. Don't enqueue a second
        // main-thread update for every display frame of the same transition.
        guard targetChanged || !view.isAnimating else { return }
        DispatchQueue.main.async { [weak view] in
            view?.applyLayout()
            view?.refreshPanelHeightIfIdle()
        }
    }

    static func dismantleNSView(_ view: LayoutView, coordinator: ()) {
        view.stopAnimation()
        view.onRevealHeightChange = nil
        view.onPanelHeightChange = nil
        view.onMinimumHeightChange = nil
    }

    final class LayoutView: NSView {
        var isExpanded = false
        var onRevealHeightChange: ((CGFloat) -> Void)?
        var onPanelHeightChange: ((CGFloat) -> Void)?
        var onMinimumHeightChange: ((CGFloat) -> Void)?
        private var appliedExpansion = false
        private var revealHeight: CGFloat = 0
        private var panelHeight: CGFloat?
        private var transitionPanelBaseline: CGFloat = 0
        private let expansion = DeckWindowGeometry.HotCueExpansion()
        private var windowExpansionHeight: CGFloat {
            get { expansion.height }
            set { expansion.height = newValue }
        }
        private var animationDisplayLink: CADisplayLink?
        private var animationStep: ((CFTimeInterval) -> Void)?
        private var fullScreenObservers: [NSObjectProtocol] = []
        private var panelRefreshScheduled = false

        var isAnimating: Bool { animationDisplayLink != nil }

        @MainActor
        private final class DisplayLinkTarget: NSObject {
            weak var view: LayoutView?

            init(view: LayoutView) { self.view = view }

            @objc func update(_ link: CADisplayLink) {
                guard let view, view.animationDisplayLink === link else { return }
                view.animationStep?(max(CACurrentMediaTime(), link.targetTimestamp))
            }
        }

        deinit {
            animationDisplayLink?.invalidate()
            for observer in fullScreenObservers { NotificationCenter.default.removeObserver(observer) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for observer in fullScreenObservers { NotificationCenter.default.removeObserver(observer) }
            fullScreenObservers.removeAll()
            if window == nil { stopAnimation() }
            else if let window {
                DeckWindowGeometry.register(expansion, for: window)
                if !window.styleMask.contains(.fullScreen) { expansion.normalFrame = window.frame }
                fullScreenObservers.append(NotificationCenter.default.addObserver(
                    forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main
                ) { [weak self, weak window] _ in
                    guard let self, let window else { return }
                    self.expansion.normalFrame = window.frame
                })
                fullScreenObservers.append(NotificationCenter.default.addObserver(
                    forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main
                ) { [weak self] _ in
                    self?.applyLayout(reconcileWindow: true)
                })
                DispatchQueue.main.async { [weak self] in self?.applyLayout() }
            }
        }

        func stopAnimation() {
            animationDisplayLink?.invalidate()
            animationDisplayLink = nil
            animationStep = nil
        }

        override func layout() {
            super.layout()
            // Follow manual resizing only after AppKit has laid out the final
            // bounds. Animated intermediate window sizes must never feed back
            // into the fixed main-panel height.
            guard !isAnimating, appliedExpansion == isExpanded, !panelRefreshScheduled else { return }
            panelRefreshScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.panelRefreshScheduled = false
                self.refreshPanelHeightIfIdle()
            }
        }

        func refreshPanelHeightIfIdle() {
            guard window != nil, !isAnimating,
                  appliedExpansion == isExpanded, bounds.height > 0 else { return }
            updatePanelHeight(max(0, bounds.height - 20 - revealHeight))
        }

        private func updatePanelHeight(_ height: CGFloat) {
            guard panelHeight != height else { return }
            panelHeight = height
            onPanelHeightChange?(height)
        }

        func applyLayout(reconcileWindow: Bool = false) {
            guard let window, appliedExpansion != isExpanded || reconcileWindow else { return }
            let isRetargeting = isAnimating && !reconcileWindow
            stopAnimation()
            appliedExpansion = isExpanded
            let startHeight = revealHeight
            let measuredPanelHeight = max(0, bounds.height - 20 - startHeight)
            let startPanelHeight = reconcileWindow ? measuredPanelHeight : (panelHeight ?? measuredPanelHeight)
            updatePanelHeight(startPanelHeight)
            let targetHeight: CGFloat = isExpanded ? HotCueWindowLayout.expandedHeight : 0
            let startContribution = windowExpansionHeight
            if !isRetargeting {
                transitionPanelBaseline = startPanelHeight + startHeight - startContribution
            }
            let startFrame = window.frame
            let resizeWindow = !window.styleMask.contains(.fullScreen)
            var targetFrame = startFrame
            if resizeWindow {
                let baseHeight = max(AppDelegate.deckMinHeight, startFrame.height - startContribution)
                targetFrame.size.height = baseHeight + targetHeight
                if let screen = window.screen {
                    targetFrame.size.height = min(targetFrame.height, screen.visibleFrame.height)
                }
                targetFrame.origin.y = startFrame.maxY - targetFrame.height
                if let screen = window.screen {
                    targetFrame.origin.y = min(
                        max(targetFrame.minY, screen.visibleFrame.minY),
                        screen.visibleFrame.maxY - targetFrame.height
                    )
                }
            }

            // Raising the minimum before the animation would snap a small window
            // straight to its final size. Apply the expanded minimum at the end.
            onMinimumHeightChange?(0)
            window.minSize = NSSize(width: AppDelegate.deckMinWidth, height: AppDelegate.deckMinHeight)
            // Retain this baseline across reversals. AppKit rounds intermediate
            // frames to pixels; treating that rounding as panel compression
            // would make the whole UI shift each time the direction changes.
            let targetContribution = startContribution + targetFrame.height - startFrame.height
            let targetPanelHeight = max(0, transitionPanelBaseline + targetContribution - targetHeight)
            let panelHeightDelta = targetPanelHeight - startPanelHeight
            let startTime = CACurrentMediaTime()
            let distance = max(abs(targetHeight - startHeight), abs(targetFrame.height - startFrame.height))
            let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || distance == 0
                ? 0.0 : max(0.05, 0.14 * min(1, Double(distance / HotCueWindowLayout.expandedHeight)))
            let tick: (CFTimeInterval) -> Void = { [weak self, weak window] now in
                guard let self, let window else { return }
                let progress = duration == 0 ? 1 : max(0, min(1, (now - startTime) / duration))
                // Respond immediately, then settle quickly without a slow
                // acceleration phase or a spring that keeps the window moving.
                let remaining = 1 - progress
                let eased = CGFloat(1 - remaining * remaining * remaining)
                self.revealHeight = startHeight + (targetHeight - startHeight) * eased

                // For a normal +/-36pt resize, panelHeightDelta is exactly zero.
                // Only lack of screen space/fullscreen should resize the panel.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    self.updatePanelHeight(max(0, startPanelHeight + panelHeightDelta * eased))
                    self.onRevealHeightChange?(self.revealHeight)
                    if resizeWindow && !window.styleMask.contains(.fullScreen) {
                        let frame = NSRect(
                            x: startFrame.minX + (targetFrame.minX - startFrame.minX) * eased,
                            y: startFrame.minY + (targetFrame.minY - startFrame.minY) * eased,
                            width: startFrame.width,
                            height: startFrame.height + (targetFrame.height - startFrame.height) * eased
                        )
                        // Let AppKit draw in its normal display pass, after the
                        // SwiftUI reveal has caught up, rather than forcing an
                        // intermediate redraw here.
                        window.setFrame(frame, display: false)
                        self.windowExpansionHeight = startContribution + window.frame.height - startFrame.height
                        self.expansion.normalFrame = window.frame
                    }
                }

                if progress >= 1 {
                    self.stopAnimation()
                    self.onMinimumHeightChange?(targetHeight)
                    window.minSize = NSSize(
                        width: AppDelegate.deckMinWidth,
                        height: AppDelegate.deckMinHeight + targetHeight
                    )
                    DispatchQueue.main.async { [weak self] in self?.refreshPanelHeightIfIdle() }
                }
            }
            if duration == 0 {
                tick(startTime)
            } else {
                animationStep = tick
                let link = displayLink(
                    target: DisplayLinkTarget(view: self),
                    selector: #selector(DisplayLinkTarget.update(_:))
                )
                let maximumFPS = Float(max(30, window.screen?.maximumFramesPerSecond ?? 60))
                link.preferredFrameRateRange = CAFrameRateRange(
                    minimum: min(60, maximumFPS), maximum: maximumFPS, preferred: maximumFPS
                )
                animationDisplayLink = link
                link.add(to: .main, forMode: .common)
            }
        }
    }
}
