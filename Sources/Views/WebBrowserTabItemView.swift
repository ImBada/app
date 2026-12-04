import AppKit
import SwiftUI

// MARK: - Tab Item Pill

struct WebBrowserTabItemView: View {
    @ObservedObject var tab: WebBrowserTab
    let isSelected: Bool
    let routedDecks: [Int]
    let canClose: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onDuplicate: () -> Void
    let onReload: () -> Void
    let onCloseOthers: () -> Void

    @State private var isHovering = false

    private var hasMedia: Bool {
        tab.detectedMedia != nil
    }

    private var isBoundToDeck: Bool {
        !routedDecks.isEmpty
    }

    private var backgroundFillColor: Color {
        if isSelected { return Color.white.opacity(0.15) }
        if isHovering { return Color.white.opacity(0.075) }
        return Color.white.opacity(0.03)
    }

    private var borderStrokeColor: Color {
        if isSelected && isBoundToDeck { return Color.cyan.opacity(0.65) }
        if isSelected { return Color.white.opacity(0.24) }
        if isBoundToDeck { return Color.cyan.opacity(0.26) }
        return Color.white.opacity(0.06)
    }

    private var idleIconName: String {
        guard hasMedia else { return "globe" }
        return tab.sourceMode == .canvas ? "sparkles" : "play.circle"
    }

    private var idleIconColor: Color {
        if isBoundToDeck { return .cyan }
        if hasMedia { return .green }
        return .white.opacity(0.45)
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        if tab.isLoading {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.6)
                .frame(width: 14, height: 14)
        } else {
            Image(systemName: idleIconName)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(idleIconColor)
                .frame(width: 14, height: 14)
        }
    }

    @ViewBuilder
    private var deckBadges: some View {
        if !routedDecks.isEmpty {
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

    @ViewBuilder
    private var tabContextMenuItems: some View {
        Button("Reload Tab", action: onReload)
        Button("Duplicate Tab", action: onDuplicate)
        if canClose {
            Divider()
            Button("Close Tab", action: onClose)
            Button("Close Other Tabs", action: onCloseOthers)
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            leadingIndicator

            Text(tab.title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? .white.opacity(0.95) : .white.opacity(0.65))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            deckBadges

            if tab.isPageMuted || tab.volume <= 0.001 {
                Button {
                    tab.toggleMute()
                } label: {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.orange.opacity(0.9))
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
                .help("Tab is muted. Click to unmute.")
            }

            if canClose && (isHovering || isSelected) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.white.opacity(0.6))
                        .frame(width: 16, height: 16)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Close Tab (⌘W)")
            }
        }
        .padding(.horizontal, 8)
        .frame(minWidth: 120, idealWidth: 168, maxWidth: 224, minHeight: 26, maxHeight: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(backgroundFillColor))
        .overlay(alignment: .bottom) {
            if isSelected {
                Capsule()
                    .fill(isBoundToDeck ? Color.cyan : Color.white.opacity(0.65))
                    .frame(height: 1.5)
                    .padding(.horizontal, 10)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(borderStrokeColor, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { isHovering = $0 }
        .contextMenu { tabContextMenuItems }
        .help(tab.currentURL?.absoluteString ?? tab.title)
    }
}
