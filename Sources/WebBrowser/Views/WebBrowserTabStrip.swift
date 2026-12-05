import SwiftUI

/// Chrome-style tab strip. The tabs share its width and keep narrowing as more open, instead of
/// scrolling, and a thin separator stands between two tabs when neither is selected or hovered.
struct WebBrowserTabStrip: View {
    @ObservedObject var viewModel: WebBrowserViewModel
    /// Side inset of the strip.
    let inset: CGFloat
    let tabHeight: CGFloat

    /// Owned here rather than by each tab: a separator depends on both of its neighbors.
    @State private var hoveredTabID: UUID?
    /// The tabs on screen: the view model's tabs plus the closed ones still shrinking away.
    @State private var slots: [TabSlot] = []
    /// The tab being dragged along the strip and the place it would drop into.
    @State private var drag: TabDrag?
    /// How far the dragged tab has moved from its place, following the pointer.
    @State private var dragTranslation: CGFloat = 0
    /// Tabs sliding aside for a dragged tab, or into place after a drop. Driven by the strip's
    /// timeline like opening and closing: SwiftUI animations don't move tabs placed by
    /// `TabStripLayout`, so they would jump.
    @State private var slides: [UUID: TabSlide] = [:]
    /// A dropped tab still settling into place, kept above the tabs it overlaps.
    @State private var settlingTabID: UUID?
    /// The tab whose drag gesture is in progress. Resets when the gesture ends or the system
    /// cancels it (which skips `onEnded`).
    @GestureState private var gestureTabID: UUID?
    /// A drag ended early because tabs opened or closed; its gesture is ignored until released.
    @State private var abandonedTabID: UUID?

    static let spacing: CGFloat = 4
    static let maxTabWidth: CGFloat = 200
    private static let separatorHeight: CGFloat = 14
    /// How long a tab takes to open or close.
    fileprivate static let openCloseDuration: TimeInterval = 0.18
    /// How long a tab takes to slide aside for, or settle after, a dragged tab.
    fileprivate static let slideDuration: TimeInterval = 0.15

    var body: some View {
        GeometryReader { geo in
            let shown = slots.isEmpty ? viewModel.tabs.map(TabSlot.init(openTab:)) : slots
            let liveIDs = viewModel.tabs.map(\.id)
            let liveWidths = Self.tabWidths(available: geo.size.width - 2 * inset, count: liveIDs.count)
            let targetWidths = Dictionary(uniqueKeysWithValues: zip(liveIDs, liveWidths))
            let metrics = TabStripMetrics(width: geo.size.width - 2 * inset + Self.spacing, count: liveIDs.count)
            let order = visualOrder(of: liveIDs)
            let raisedTabID = drag?.tabID ?? settlingTabID
            // Runs only while a tab opens, closes or is dragged.
            let isIdle = !shown.contains(where: \.isAnimating) && drag == nil && slides.isEmpty
            TimelineView(.animation(paused: isIdle)) { context in
                TabStripLayout(maxSlotWidth: Self.maxTabWidth + Self.spacing) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, slot in
                        // Every tab leads with its separator (hidden on the first), so a tab opens
                        // and closes together with its gap.
                        HStack(spacing: 0) {
                            separator(isVisible: showsSeparator(before: slot, at: index, in: shown, order: order))
                            tabItem(slot.tab, width: targetWidths[slot.id] ?? liveWidths.first ?? Self.maxTabWidth)
                                // The selected tab's fill is translucent; while dragged it covers
                                // the tabs it passes, like Chrome's.
                                .background {
                                    if slot.id == raisedTabID {
                                        WebBrowserChromePalette.shape.fill(WebBrowserChromePalette.background)
                                    }
                                }
                                .simultaneousGesture(dragGesture(for: slot.id, liveIDs: liveIDs, metrics: metrics))
                        }
                        .clipped()
                        .offset(x: dragOffset(for: slot, liveIDs: liveIDs, order: order, metrics: metrics, at: context.date))
                        .zIndex(slot.id == raisedTabID ? 1 : 0)
                        .allowsHitTesting(!slot.isClosing)
                        .layoutValue(key: TabOpenFraction.self, value: slot.fraction(at: context.date))
                    }
                }
            }
            .padding(.leading, inset - Self.spacing)
            .padding(.trailing, inset)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            // Empty strip space drags the window.
            .background(WebBrowserTitlebarDragArea())
        }
        .frame(height: tabHeight)
        .onAppear { slots = viewModel.tabs.map(TabSlot.init(openTab:)) }
        .onChange(of: viewModel.tabs.map(\.id)) { syncSlots() }
        .onChange(of: gestureTabID) { _, active in
            guard active == nil else { return }
            abandonedTabID = nil
            // Still set only when the system cancelled the gesture.
            if drag != nil { cancelDrag() }
        }
    }

    /// Starts closed tabs shrinking where they stand and opens new ones next to the tab before
    /// them. A tab that changes direction mid-way continues from how far open it is.
    private func syncSlots() {
        let now = Date()
        let tabs = viewModel.tabs
        let liveIDs = Set(tabs.map(\.id))
        // Opening or closing a tab mid-drag changes every place the drag worked out.
        if let drag, Set(drag.liveIDs) != liveIDs {
            abandonedTabID = drag.tabID
            cancelDrag()
        }
        var result = slots.map { slot -> TabSlot in
            let isLive = liveIDs.contains(slot.id)
            guard isLive == slot.isClosing else { return slot }
            return TabSlot(tab: slot.tab, isClosing: !isLive, from: slot.fraction(at: now), startedAt: now)
        }
        for (index, tab) in tabs.enumerated() where !result.contains(where: { $0.id == tab.id }) {
            let position = index == 0 ? 0 : (result.firstIndex { $0.id == tabs[index - 1].id }).map { $0 + 1 } ?? result.count
            result.insert(TabSlot(tab: tab, isClosing: false, from: 0, startedAt: now), at: position)
        }
        // Open tabs follow the view model's order (a tab may have been dragged to a new place);
        // closing ones keep shrinking where they stand.
        let livePositions = result.indices.filter { !result[$0].isClosing }
        let liveSlots = Dictionary(livePositions.map { (result[$0].id, result[$0]) }, uniquingKeysWith: { first, _ in first })
        for (position, slot) in zip(livePositions, tabs.compactMap({ liveSlots[$0.id] })) {
            result[position] = slot
        }
        slots = result
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.openCloseDuration + 0.02))
            settleSlots()
        }
    }

    /// Drops closed tabs that have shrunk away and marks finished openings as open.
    private func settleSlots() {
        let now = Date()
        slots = slots.compactMap { slot in
            guard let start = slot.startedAt, now.timeIntervalSince(start) >= Self.openCloseDuration else { return slot }
            return slot.isClosing ? nil : TabSlot(openTab: slot.tab)
        }
    }

    private func tabItem(_ tab: WebBrowserTab, width: CGFloat) -> some View {
        WebBrowserTabItemView(
            tab: tab,
            isSelected: tab.id == viewModel.selectedTabID,
            // Tabs sliding under the pointer during a drag don't light up.
            isHovering: drag == nil && tab.id == hoveredTabID,
            width: width,
            height: tabHeight,
            routedDecks: viewModel.deckNumbers(for: tab.id),
            canClose: viewModel.tabs.count > 1,
            onHover: { hovering in
                // Moving between tabs can report the new tab before the old one leaves.
                if hovering {
                    hoveredTabID = tab.id
                } else if hoveredTabID == tab.id {
                    hoveredTabID = nil
                }
            },
            onSelect: { viewModel.selectTab(tab.id) },
            onClose: { _ = viewModel.closeTab(tab.id) },
            onDuplicate: { _ = viewModel.duplicateTab(tab.id) },
            onReload: { viewModel.reloadTab(tab.id) },
            onCloseOthers: { viewModel.closeOtherTabs(keeping: tab.id) }
        )
    }

    /// Fills the gap between two tabs, so the tabs keep their spacing whether it shows or not.
    private func separator(isVisible: Bool) -> some View {
        Rectangle()
            .fill(Color.white.opacity(isVisible ? 0.16 : 0))
            .frame(width: 1, height: Self.separatorHeight)
            .frame(width: Self.spacing)
    }

    /// A tab's leading separator, judged by the tab before it on screen, which during a drag is
    /// the order the tabs slide into rather than the view model's.
    private func showsSeparator(before slot: TabSlot, at index: Int, in shown: [TabSlot], order: [UUID]) -> Bool {
        guard drag != nil else {
            return index > 0 && showsSeparator(between: shown[index - 1].id, and: slot.id)
        }
        guard !slot.isClosing, let position = order.firstIndex(of: slot.id), position > 0 else { return false }
        return showsSeparator(between: order[position - 1], and: slot.id)
    }

    private func showsSeparator(between leading: UUID, and trailing: UUID) -> Bool {
        let highlighted: Set<UUID?> = [viewModel.selectedTabID, hoveredTabID]
        return !highlighted.contains(leading) && !highlighted.contains(trailing)
    }

    /// Tabs share the strip like Chrome's, up to a maximum width and with no minimum: past the
    /// point where titles fit, tabs show only their icon (or, selected, their close button).
    /// Widths stay whole points; while the tabs are narrower than the maximum, the points left
    /// over go one each to the first tabs, so the last tab always ends at the strip's inset.
    static func tabWidths(available: CGFloat, count: Int) -> [CGFloat] {
        guard count > 0 else { return [] }
        let total = max(0, available - spacing * CGFloat(count - 1))
        let fitted = total / CGFloat(count)
        guard fitted < maxTabWidth else { return Array(repeating: maxTabWidth, count: count) }
        let base = fitted.rounded(.down)
        let remainder = Int((total - base * CGFloat(count)).rounded(.down))
        return (0..<count).map { base + ($0 < remainder ? 1 : 0) }
    }
}

// MARK: - Dragging

extension WebBrowserTabStrip {
    /// Holding a tab and moving it slides it along the strip, like Chrome: the tabs it passes
    /// slide aside, and on release it settles into the gap and the tab order changes.
    fileprivate func dragGesture(for id: UUID, liveIDs: [UUID], metrics: TabStripMetrics) -> some Gesture {
        // Chrome's tabs stay put for the first 10 points, so a click that wobbles doesn't drag.
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($gestureTabID) { _, state, _ in state = id }
            .onChanged { value in
                guard abandonedTabID != id, let from = liveIDs.firstIndex(of: id) else { return }
                let now = Date()
                if drag?.tabID != id {
                    viewModel.selectTab(id)
                    drag = TabDrag(tabID: id, liveIDs: liveIDs, metrics: metrics, targetIndex: from)
                    slides[id] = nil
                }
                // The strip may have been resized since the last move.
                drag?.metrics = metrics
                let translation = metrics.clampedTranslation(value.translation.width, from: from)
                dragTranslation = translation
                let target = metrics.index(at: metrics.start(of: from) + translation, current: drag?.targetIndex ?? from)
                guard target != drag?.targetIndex else { return }
                // Each tab whose place changes slides there from wherever it shows now.
                let oldOrder = visualOrder(of: liveIDs)
                drag?.targetIndex = target
                let newOrder = visualOrder(of: liveIDs)
                for (index, tabID) in liveIDs.enumerated() where tabID != id {
                    guard let oldPosition = oldOrder.firstIndex(of: tabID),
                          let newPosition = newOrder.firstIndex(of: tabID),
                          oldPosition != newPosition else { continue }
                    let shown = slides[tabID]?.offset(at: now) ?? metrics.start(of: oldPosition) - metrics.start(of: index)
                    slides[tabID] = TabSlide(from: shown, to: metrics.start(of: newPosition) - metrics.start(of: index), startedAt: now)
                }
            }
            .onEnded { _ in
                guard let drag, drag.tabID == id else { return }
                let order = visualOrder(of: drag.liveIDs)
                // After the move each tab sits at its new place with no offset; it slides there
                // from where it shows now.
                let settling = settlingSlides(for: drag, at: Date()) { index, position in
                    drag.metrics.start(of: position) - drag.metrics.start(of: index)
                }
                if let target = order.firstIndex(of: id) {
                    viewModel.moveTab(id, to: target)
                }
                syncSlots()
                finishDrag(settling: settling)
            }
    }

    /// Ends a drag without moving any tab: each slides back to its place.
    fileprivate func cancelDrag() {
        guard let drag else { return }
        finishDrag(settling: settlingSlides(for: drag, at: Date()) { _, _ in 0 })
    }

    /// Slides that take each tab from where it shows now to `restingOffset`, given its index and
    /// its place in the drag's order, then on to zero.
    private func settlingSlides(
        for drag: TabDrag,
        at now: Date,
        restingOffset: (_ index: Int, _ position: Int) -> CGFloat
    ) -> [UUID: TabSlide] {
        let order = visualOrder(of: drag.liveIDs)
        var settling: [UUID: TabSlide] = [:]
        for (index, tabID) in drag.liveIDs.enumerated() {
            guard let position = order.firstIndex(of: tabID) else { continue }
            let shown: CGFloat
            if tabID == drag.tabID {
                shown = dragTranslation
            } else {
                shown = slides[tabID]?.offset(at: now) ?? drag.metrics.start(of: position) - drag.metrics.start(of: index)
            }
            let remaining = shown - restingOffset(index, position)
            if abs(remaining) >= 0.5 {
                settling[tabID] = TabSlide(from: remaining, to: 0, startedAt: now)
            }
        }
        return settling
    }

    /// Clears the drag and lets the tabs settle, keeping the dragged one on top until it has.
    private func finishDrag(settling: [UUID: TabSlide]) {
        let draggedID = drag?.tabID
        drag = nil
        dragTranslation = 0
        slides = settling
        settlingTabID = draggedID
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.slideDuration + 0.02))
            let now = Date()
            slides = slides.filter { !$0.value.isFinished(at: now) }
            if let draggedID, settlingTabID == draggedID, slides[draggedID] == nil {
                settlingTabID = nil
            }
        }
    }

    /// The order the tabs show in: the view model's, with the dragged tab moved to where it
    /// would drop.
    fileprivate func visualOrder(of liveIDs: [UUID]) -> [UUID] {
        guard let drag, let from = liveIDs.firstIndex(of: drag.tabID) else { return liveIDs }
        var order = liveIDs
        let dragged = order.remove(at: from)
        order.insert(dragged, at: min(max(0, drag.targetIndex), order.count))
        return order
    }

    /// The dragged tab follows the pointer; the others shift to their place in `order`, sliding
    /// there when it changes.
    fileprivate func dragOffset(for slot: TabSlot, liveIDs: [UUID], order: [UUID], metrics: TabStripMetrics, at date: Date) -> CGFloat {
        guard !slot.isClosing else { return 0 }
        if slot.id == drag?.tabID { return dragTranslation }
        if let slide = slides[slot.id] { return slide.offset(at: date) }
        guard drag != nil,
              let index = liveIDs.firstIndex(of: slot.id),
              let position = order.firstIndex(of: slot.id) else { return 0 }
        return metrics.start(of: position) - metrics.start(of: index)
    }
}

/// A tab sliding from one offset to another. Eases out like opening and closing.
private struct TabSlide {
    let from: CGFloat
    let to: CGFloat
    let startedAt: Date

    func isFinished(at date: Date) -> Bool {
        date.timeIntervalSince(startedAt) >= WebBrowserTabStrip.slideDuration
    }

    func offset(at date: Date) -> CGFloat {
        let progress = min(1, max(0, date.timeIntervalSince(startedAt) / WebBrowserTabStrip.slideDuration))
        let eased = CGFloat(1 - pow(1 - progress, 3))
        return from + (to - from) * eased
    }
}

/// A tab being dragged along the strip.
private struct TabDrag {
    let tabID: UUID
    /// The open tabs when the drag began; opening or closing one ends the drag.
    let liveIDs: [UUID]
    var metrics: TabStripMetrics
    /// Where the tab would land in the tab order if released now.
    var targetIndex: Int
}

/// Where `TabStripLayout` puts each open tab (with its leading separator), for dragging.
private struct TabStripMetrics {
    let slotWidth: CGFloat
    let count: Int

    init(width: CGFloat, count: Int) {
        self.count = count
        slotWidth = count > 0 ? min(WebBrowserTabStrip.maxTabWidth + WebBrowserTabStrip.spacing, max(0, width) / CGFloat(count)) : 0
    }

    /// Adds up slots as `TabStripLayout` does, so the edges round to the same whole points.
    func start(of index: Int) -> CGFloat {
        var end: CGFloat = 0
        for _ in 0..<max(0, index) { end += slotWidth }
        return end.rounded(.down)
    }

    /// Keeps a dragged tab within the strip.
    func clampedTranslation(_ translation: CGFloat, from index: Int) -> CGFloat {
        min(max(translation, start(of: 0) - start(of: index)), start(of: count - 1) - start(of: index))
    }

    /// How far past its place, as a share of a tab, a dragged tab goes before the next tab
    /// slides aside: half, as in Chrome, when it covers more of that tab's place than its own.
    static let swapThreshold: CGFloat = 0.5

    /// The place a dragged tab whose leading edge is at `x` drops into, starting from `current`.
    func index(at x: CGFloat, current: Int) -> Int {
        guard count > 0, slotWidth > 0 else { return 0 }
        let threshold = slotWidth * Self.swapThreshold
        var index = min(max(0, current), count - 1)
        while index < count - 1, x > start(of: index) + threshold { index += 1 }
        while index > 0, x < start(of: index) - threshold { index -= 1 }
        return index
    }
}

// MARK: - Opening and Closing

/// A tab on the strip, which may be opening or closing.
private struct TabSlot: Identifiable {
    let tab: WebBrowserTab
    let isClosing: Bool
    /// How far open the tab was when it started opening or closing.
    let from: CGFloat
    /// When it started opening or closing; nil once it is open.
    let startedAt: Date?

    var id: UUID { tab.id }
    var isAnimating: Bool { startedAt != nil }

    init(tab: WebBrowserTab, isClosing: Bool, from: CGFloat, startedAt: Date?) {
        self.tab = tab
        self.isClosing = isClosing
        self.from = from
        self.startedAt = startedAt
    }

    init(openTab tab: WebBrowserTab) {
        self.init(tab: tab, isClosing: false, from: 1, startedAt: nil)
    }

    /// How far open the tab is, from 0 (closed) to 1. Eases out: quick at first, settling gently.
    func fraction(at date: Date) -> CGFloat {
        guard let startedAt else { return 1 }
        let progress = min(1, max(0, date.timeIntervalSince(startedAt) / WebBrowserTabStrip.openCloseDuration))
        let eased = CGFloat(1 - pow(1 - progress, 3))
        let target: CGFloat = isClosing ? 0 : 1
        return from + (target - from) * eased
    }
}

/// How far a tab is open, from 0 (closed) to 1, read by `TabStripLayout`.
private struct TabOpenFraction: LayoutValueKey {
    static let defaultValue: CGFloat = 1
}

/// Lays the tabs out left to right, sharing the width by how far each is open: a tab that is half
/// open gets half the room of an open one. The strip recomputes every frame while tabs open and
/// close, so tabs closing one after another (or opening and closing at once) never add up to more
/// than the strip. Edges fall on whole points, and the last one never passes the strip's end.
private struct TabStripLayout: Layout {
    /// A tab and the separator before it, at most.
    let maxSlotWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let fractions = subviews.map { max(0, $0[TabOpenFraction.self]) }
        let openCount = fractions.reduce(0, +)
        guard openCount > 0 else { return }
        let slotWidth = min(maxSlotWidth, bounds.width / openCount)
        var end: CGFloat = 0
        for (subview, fraction) in zip(subviews, fractions) {
            let start = end.rounded(.down)
            end += slotWidth * fraction
            subview.place(
                at: CGPoint(x: bounds.minX + start, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: end.rounded(.down) - start, height: bounds.height)
            )
        }
    }
}
