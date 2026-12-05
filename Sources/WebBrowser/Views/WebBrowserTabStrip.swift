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

    static let spacing: CGFloat = 4
    static let maxTabWidth: CGFloat = 200
    private static let separatorHeight: CGFloat = 14
    /// How long a tab takes to open or close.
    fileprivate static let openCloseDuration: TimeInterval = 0.18

    var body: some View {
        GeometryReader { geo in
            let shown = slots.isEmpty ? viewModel.tabs.map(TabSlot.init(openTab:)) : slots
            let liveIDs = viewModel.tabs.map(\.id)
            let liveWidths = Self.tabWidths(available: geo.size.width - 2 * inset, count: liveIDs.count)
            let targetWidths = Dictionary(uniqueKeysWithValues: zip(liveIDs, liveWidths))
            // Runs only while a tab opens or closes.
            TimelineView(.animation(paused: !shown.contains(where: \.isAnimating))) { context in
                TabStripLayout(maxSlotWidth: Self.maxTabWidth + Self.spacing) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, slot in
                        // Every tab leads with its separator (hidden on the first), so a tab opens
                        // and closes together with its gap.
                        HStack(spacing: 0) {
                            separator(isVisible: index > 0 && showsSeparator(between: shown[index - 1].id, and: slot.id))
                            tabItem(slot.tab, width: targetWidths[slot.id] ?? liveWidths.first ?? Self.maxTabWidth)
                        }
                        .clipped()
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
    }

    /// Starts closed tabs shrinking where they stand and opens new ones next to the tab before
    /// them. A tab that changes direction mid-way continues from how far open it is.
    private func syncSlots() {
        let now = Date()
        let tabs = viewModel.tabs
        let liveIDs = Set(tabs.map(\.id))
        var result = slots.map { slot -> TabSlot in
            let isLive = liveIDs.contains(slot.id)
            guard isLive == slot.isClosing else { return slot }
            return TabSlot(tab: slot.tab, isClosing: !isLive, from: slot.fraction(at: now), startedAt: now)
        }
        for (index, tab) in tabs.enumerated() where !result.contains(where: { $0.id == tab.id }) {
            let position = index == 0 ? 0 : (result.firstIndex { $0.id == tabs[index - 1].id }).map { $0 + 1 } ?? result.count
            result.insert(TabSlot(tab: tab, isClosing: false, from: 0, startedAt: now), at: position)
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
            isHovering: tab.id == hoveredTabID,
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
            onReload: { tab.reloadOrStop() },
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
