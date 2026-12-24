import AppKit
import SwiftUI

// MARK: - Tab Item

/// Chrome-style tab: the selected tab is a filled rounded pill with a close button, the others are
/// plain until hovered. A speaker after the icon shows while the page plays sound (or the tab is
/// muted) and toggles mute. As the strip fills up, a tab drops its extras, then its title, and
/// finally shows one control: its icon centered, or, when selected, the close button. The close
/// button keeps its place at the trailing edge however narrow the tab gets.
struct WebBrowserTabItemView: View {
    @ObservedObject var tab: WebBrowserTab
    let isSelected: Bool
    /// Tracked by the strip, whose separators depend on it.
    let isHovering: Bool
    let width: CGFloat
    let height: CGFloat
    let routedDecks: [Int]
    let canClose: Bool
    let onHover: (Bool) -> Void
    let onSelect: () -> Void
    let onClose: () -> Void
    let onDuplicate: () -> Void
    let onReload: () -> Void
    let onCloseOthers: () -> Void

    private static let leadingPadding: CGFloat = 10
    private static let trailingPadding: CGFloat = 5
    /// Below this width a tab shows one control instead of its icon and title.
    private static let iconOnlyWidth: CGFloat = 40
    /// Room for the icon, a sliver of the title and the close button.
    private static let closeButtonWidth: CGFloat = 64
    private static let audioButtonWidth: CGFloat = 96
    /// Matches `TabInlineButtonBody`'s frame.
    private static let closeButtonSize: CGFloat = 18
    private static let deckBadgesWidth: CGFloat = 150

    /// The selected tab keeps its close button in place of its icon and title, like Chrome's.
    private var showsCloseOnly: Bool {
        isSelected && canClose && width < Self.closeButtonWidth
    }

    private var isCompact: Bool {
        width < Self.iconOnlyWidth || showsCloseOnly
    }

    /// The close button's usual distance from the trailing edge, less only when the tab is too
    /// narrow to fit the button there (it then centers).
    private var closeOnlyTrailingPadding: CGFloat {
        min(Self.trailingPadding, max(0, (width - Self.closeButtonSize) / 2))
    }

    private var showsCloseButton: Bool {
        canClose && (isHovering || isSelected) && width >= Self.closeButtonWidth
    }

    private var hasMedia: Bool {
        tab.detectedMedia != nil
    }

    private var isBoundToDeck: Bool {
        !routedDecks.isEmpty
    }

    private var backgroundFillColor: Color {
        if isSelected { return WebBrowserChromePalette.field }
        return isHovering ? WebBrowserChromePalette.tabHover : .clear
    }

    private var pageURL: URL? {
        guard let url = tab.currentURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if tab.isLoading {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.8)
                .frame(width: 16, height: 16)
        } else if tab.livePage != nil {
            Image(systemName: "pip")
                .font(.system(size: 12, weight: .regular))
                .foregroundColor(.cyan)
                .frame(width: 16, height: 16)
        } else if let pageURL {
            WebBrowserFaviconView(
                store: WebBrowserFaviconStore.shared,
                url: pageURL,
                fallbackTitle: tab.title,
                size: 16
            )
        } else {
            Image(systemName: "globe")
                .font(.system(size: 12, weight: .regular))
                .foregroundColor(.white.opacity(0.55))
                .frame(width: 16, height: 16)
        }
    }

    /// Dot on the icon: cyan when the tab feeds a deck, green when it has a mirrorable source.
    @ViewBuilder
    private var mediaDot: some View {
        if isBoundToDeck || hasMedia {
            Circle()
                .fill(isBoundToDeck ? Color.cyan : Color.green)
                .frame(width: 6, height: 6)
                .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1))
                .offset(x: 2, y: 2)
        }
    }

    /// Long titles fade out at the trailing edge instead of ending in an ellipsis.
    private var title: some View {
        Text(tab.title)
            .font(.system(size: 12))
            .foregroundColor(isSelected ? .white.opacity(0.94) : .white.opacity(0.72))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
            .mask(
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 16)
                }
            )
    }

    @ViewBuilder
    private var deckBadges: some View {
        if !routedDecks.isEmpty && width >= Self.deckBadgesWidth {
            HStack(spacing: 2) {
                ForEach(routedDecks, id: \.self) { deckNum in
                    Text("D\(deckNum)")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(.cyan)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.cyan.opacity(0.2), in: RoundedRectangle(cornerRadius: 3))
                }
            }
        }
    }

    /// The tab's own mute (all of its audio), not the capture video's volume: another element can
    /// still play while that video sits at zero.
    private var isMuted: Bool {
        tab.isPageMuted
    }

    private var showsAudioButton: Bool {
        (isMuted || tab.showsAudioIndicator) && width >= Self.audioButtonWidth
    }

    @ViewBuilder
    private var audioButton: some View {
        if showsAudioButton {
            Button {
                tab.setMuted(!tab.isPageMuted)
            } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 10, weight: .medium))
                    .contentTransition(.symbolEffect(.replace, options: .speed(3)))
            }
            .buttonStyle(TabInlineButtonStyle())
            .help(isMuted ? "Unmute Tab" : "Mute Tab")
            .transition(.opacity)
        }
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
        }
        .buttonStyle(TabInlineButtonStyle())
        .help("Close Tab (⌘W)")
    }

    @ViewBuilder
    private var tabContextMenuItems: some View {
        Button("Reload Tab", action: onReload)
        if tab.livePage == nil { Button("Duplicate Tab", action: onDuplicate) }
        if canClose {
            Divider()
            Button("Close Tab", action: onClose)
            Button("Close Other Tabs", action: onCloseOthers)
        }
    }

    @ViewBuilder
    private var content: some View {
        if isCompact {
            if showsCloseOnly {
                closeButton
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, closeOnlyTrailingPadding)
            } else {
                leadingIcon
                    .overlay(alignment: .bottomTrailing) { mediaDot }
            }
        } else {
            HStack(spacing: 7) {
                leadingIcon
                    .overlay(alignment: .bottomTrailing) { mediaDot }

                audioButton
                    .padding(.leading, -3)

                title

                deckBadges

                if showsCloseButton {
                    closeButton
                }
            }
            .animation(.easeOut(duration: 0.07), value: showsAudioButton)
            .animation(.easeOut(duration: 0.07), value: isMuted)
            .padding(.leading, Self.leadingPadding)
            .padding(.trailing, Self.trailingPadding)
        }
    }

    var body: some View {
        TabContentLayout(minContentWidth: min(width, Self.closeButtonWidth), idealWidth: width) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: height)
        .clipped()
            .background(WebBrowserChromePalette.shape.fill(backgroundFillColor))
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .onHover(perform: onHover)
            .contextMenu { tabContextMenuItems }
            .help(tab.currentURL?.absoluteString ?? tab.title)
    }
}

/// Fills whatever width the strip gives the tab, which differs from `width` while tabs open and
/// close. Below `minContentWidth` the content keeps that width and is cut off at the trailing edge,
/// so a nearly closed tab shows its icon rather than a squeezed row.
private struct TabContentLayout: Layout {
    let minContentWidth: CGFloat
    let idealWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? idealWidth, height: proposal.height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: max(bounds.width, minContentWidth), height: bounds.height)
        )
    }
}

/// Small borderless button inside a tab (speaker, close) with a rounded hover highlight.
private struct TabInlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TabInlineButtonBody(configuration: configuration)
    }
}

private struct TabInlineButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .foregroundColor(.white.opacity(isHovering ? 0.95 : 0.72))
            .frame(width: 18, height: 18)
            .background(
                WebBrowserChromePalette.smallShape
                    .fill(Color.white.opacity(configuration.isPressed ? 0.2 : isHovering ? 0.14 : 0))
            )
            .contentShape(WebBrowserChromePalette.smallShape)
            .onHover { isHovering = $0 }
    }
}
