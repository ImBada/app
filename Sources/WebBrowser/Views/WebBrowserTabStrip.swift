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

    static let spacing: CGFloat = 4
    static let maxTabWidth: CGFloat = 200
    private static let separatorHeight: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let tabs = viewModel.tabs
            let widths = Self.tabWidths(available: geo.size.width - 2 * inset, count: tabs.count)
            HStack(spacing: 0) {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                    if index > 0 {
                        separator(isVisible: showsSeparator(between: tabs[index - 1].id, and: tab.id))
                    }
                    tabItem(tab, width: widths[index])
                }
            }
            .padding(.horizontal, inset)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            // Empty strip space drags the window.
            .background(WebBrowserTitlebarDragArea())
        }
        .frame(height: tabHeight)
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
