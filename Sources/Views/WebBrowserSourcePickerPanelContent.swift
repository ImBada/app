import AppKit
import SwiftUI

// MARK: - Floating Thumbnail Grid Content

struct WebBrowserSourcePickerPanelContent: View {
    @ObservedObject var tab: WebBrowserTab
    let expectedCount: Int
    let opensAbove: Bool
    let renderHub: SourcePreviewRenderHub
    let onSelect: (WebBrowserDetectedSourceItem) -> Void

    private static let thumbWidth: CGFloat = 132
    private static let thumbHeight: CGFloat = 74
    private static let cardPadding: CGFloat = 5
    private static let footerSpacing: CGFloat = 5
    private static let footerHeight: CGFloat = 14
    private static let gridSpacing: CGFloat = 8
    private static let panelPadding: CGFloat = 10
    private static let headerHeight: CGFloat = 16
    private static let headerSpacing: CGFloat = 8
    private static let topBridgeHeight: CGFloat = 5
    private static let maxVisibleRows: Int = 3

    private static let cardWidth: CGFloat = thumbWidth + cardPadding * 2
    private static let cardHeight: CGFloat = thumbHeight + footerSpacing + footerHeight + cardPadding * 2

    private enum CardSlot: Identifiable {
        case source(WebBrowserDetectedSourceItem)
        case placeholder(index: Int, isActive: Bool)

        var id: String {
            switch self {
            case .source(let item): return "src-\(item.id)"
            case .placeholder(let index, _): return "ph-\(index)"
            }
        }
    }

    private var slots: [CardSlot] {
        if tab.detectedSources.isEmpty {
            let activeIdx = tab.detectedMedia?.activeIndex ?? 0
            return (0..<max(expectedCount, 2)).map { idx in
                .placeholder(index: idx, isActive: idx == activeIdx)
            }
        }
        return tab.detectedSources.map { .source($0) }
    }

    private var itemCount: Int {
        slots.count
    }

    private var columnCount: Int {
        switch itemCount {
        case ...1: return 1
        case 2: return 2
        case 3: return 3
        case 4: return 4
        case 5, 6: return 3
        default: return 4
        }
    }

    private var rowCount: Int {
        max(1, Int(ceil(Double(itemCount) / Double(columnCount))))
    }

    private var visibleRows: Int {
        min(rowCount, Self.maxVisibleRows)
    }

    private var visibleGridHeight: CGFloat {
        CGFloat(visibleRows) * Self.cardHeight + CGFloat(max(0, visibleRows - 1)) * Self.gridSpacing
    }

    var preferredPanelSize: NSSize {
        let gridW = CGFloat(columnCount) * Self.cardWidth + CGFloat(max(0, columnCount - 1)) * Self.gridSpacing
        let totalW = Self.panelPadding * 2 + gridW
        let totalH = Self.topBridgeHeight
            + Self.panelPadding * 2
            + Self.headerHeight
            + Self.headerSpacing
            + visibleGridHeight
        return NSSize(width: ceil(totalW), height: ceil(totalH))
    }

    private var headerTitle: String {
        tab.sourceMode == .canvas ? "DETECTED CANVASES" : "DETECTED MEDIA"
    }

    private var chunkedRows: [[CardSlot]] {
        let all = slots
        let cols = columnCount
        return stride(from: 0, to: all.count, by: cols).map { start in
            Array(all[start..<min(start + cols, all.count)])
        }
    }

    private var headerBadgeText: String {
        let total = max(expectedCount, itemCount)
        return total > itemCount ? "\(itemCount)/\(total)" : "\(total)"
    }

    var body: some View {
        let size = preferredPanelSize
        VStack(spacing: 0) {
            if !opensAbove {
                Color.clear
                    .frame(height: Self.topBridgeHeight)
            }

            VStack(alignment: .leading, spacing: Self.headerSpacing) {
                HStack(spacing: 6) {
                    Text(headerTitle)
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.4)
                        .foregroundColor(.white.opacity(0.65))
                    Text(headerBadgeText)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundColor(.cyan)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.cyan.opacity(0.16), in: Capsule())
                    Spacer(minLength: 8)
                    Text("Click to select")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.38))
                }
                .frame(height: Self.headerHeight)

                if rowCount > Self.maxVisibleRows {
                    ScrollView(.vertical, showsIndicators: true) {
                        rowsStack
                    }
                    .frame(height: visibleGridHeight)
                } else {
                    rowsStack
                }
            }
            .padding(Self.panelPadding)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(red: 0.09, green: 0.09, blue: 0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )

            if opensAbove {
                Color.clear
                    .frame(height: Self.topBridgeHeight)
            }
        }
        .frame(width: size.width, height: size.height, alignment: opensAbove ? .bottom : .top)
        .contentShape(Rectangle())
        .preferredColorScheme(.dark)
    }

    private var rowsStack: some View {
        VStack(alignment: .leading, spacing: Self.gridSpacing) {
            ForEach(Array(chunkedRows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: Self.gridSpacing) {
                    ForEach(row) { slot in
                        switch slot {
                        case .source(let item):
                            SourceThumbnailCard(
                                tabID: tab.id,
                                activeDeckSourceID: tab.detectedMedia?.activeSourceID ?? 0,
                                expectedAtlasSize: tab.expectedPreviewAtlasPixelSize,
                                item: item,
                                renderHub: renderHub,
                                thumbSize: CGSize(width: Self.thumbWidth, height: Self.thumbHeight),
                                cardPadding: Self.cardPadding,
                                footerSpacing: Self.footerSpacing,
                                footerHeight: Self.footerHeight
                            ) {
                                onSelect(item)
                            }
                        case .placeholder(let index, let isActive):
                            PlaceholderSourceCard(
                                tabID: tab.id,
                                index: index,
                                isActive: isActive,
                                sourceMode: tab.sourceMode,
                                renderHub: renderHub,
                                thumbSize: CGSize(width: Self.thumbWidth, height: Self.thumbHeight),
                                cardPadding: Self.cardPadding,
                                footerSpacing: Self.footerSpacing,
                                footerHeight: Self.footerHeight
                            )
                        }
                    }
                }
            }
        }
    }
}

private struct SourceThumbnailCard: View {
    let tabID: UUID
    let activeDeckSourceID: Int
    let expectedAtlasSize: CGSize
    let item: WebBrowserDetectedSourceItem
    let renderHub: SourcePreviewRenderHub
    let thumbSize: CGSize
    let cardPadding: CGFloat
    let footerSpacing: CGFloat
    let footerHeight: CGFloat
    let action: () -> Void

    @State private var isHovering = false

    private var borderColor: Color {
        if item.isActive { return Color.cyan.opacity(0.9) }
        return isHovering ? Color.white.opacity(0.45) : Color.white.opacity(0.10)
    }

    private var fillColor: Color {
        if item.isActive { return Color.cyan.opacity(isHovering ? 0.18 : 0.12) }
        return isHovering ? Color.white.opacity(0.10) : Color.white.opacity(0.04)
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: footerSpacing) {
                thumbnailBox
                footerRow
                    .frame(height: footerHeight)
            }
            .padding(cardPadding)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: item.isActive ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    private var thumbnailBox: some View {
        ZStack {
            Color.black

            if item.isCORSBlocked {
                VStack(spacing: 3) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.orange.opacity(0.85))
                    Text("CORS")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.65))
                }
            } else if item.isActive || item.hasFrame {
                SourcePreviewMetalView(
                    hub: renderHub,
                    config: SourcePreviewRenderHub.TileConfig(
                        tabID: tabID,
                        sourceID: item.id,
                        activeDeckSourceID: activeDeckSourceID,
                        isActive: item.isActive,
                        uvRect: item.atlasUVRect,
                        expectedAtlasSize: expectedAtlasSize,
                        hasAtlasFrame: item.hasFrame,
                        isCORSBlocked: item.isCORSBlocked
                    )
                )
                .allowsHitTesting(false)
            } else {
                Image(systemName: item.sourceMode == .canvas ? "sparkles.rectangle.stack" : "film")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundColor(.white.opacity(0.28))
            }
        }
        .frame(width: thumbSize.width, height: thumbSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(alignment: .topLeading) {
            Text("\(item.index + 1)")
                .font(.system(size: 9, weight: .bold).monospacedDigit())
                .foregroundColor(item.isActive ? .black : .white.opacity(0.92))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(item.isActive ? Color.cyan : Color.black.opacity(0.72))
                )
                .padding(4)
        }
        .overlay(alignment: .topTrailing) {
            if item.isPiP {
                badgePill(text: "PiP", foreground: .white.opacity(0.92))
                    .padding(4)
            } else if item.sourceMode == .video {
                Image(systemName: item.isPlaying ? "play.fill" : "pause.fill")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundColor(item.isPlaying ? .green : .white.opacity(0.65))
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(4)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if item.sourceMode == .video {
                if item.isLiveStream {
                    badgePill(text: "LIVE", foreground: Color(red: 1.0, green: 0.35, blue: 0.35))
                        .padding(4)
                } else if item.duration > 0 {
                    badgePill(text: TimeFormatter.format(seconds: item.duration), foreground: .white.opacity(0.9))
                        .padding(4)
                }
            }
        }
    }

    private var footerRow: some View {
        HStack(spacing: 4) {
            Text(item.resolutionLabel ?? "—")
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .foregroundColor(.white.opacity(item.isActive ? 0.92 : 0.65))
                .lineLimit(1)

            Spacer(minLength: 2)

            if item.isActive {
                Text("ACTIVE")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(.cyan)
            } else if item.sourceMode == .video && item.isAudible {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 8.5))
                    .foregroundColor(.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 2)
    }

    private func badgePill(text: String, foreground: Color) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .semibold).monospacedDigit())
            .foregroundColor(foreground)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

private struct PlaceholderSourceCard: View {
    let tabID: UUID
    let index: Int
    let isActive: Bool
    let sourceMode: WebBrowserSourceMode
    let renderHub: SourcePreviewRenderHub
    let thumbSize: CGSize
    let cardPadding: CGFloat
    let footerSpacing: CGFloat
    let footerHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: footerSpacing) {
            ZStack {
                Color.black
                if isActive {
                    SourcePreviewMetalView(
                        hub: renderHub,
                        config: SourcePreviewRenderHub.TileConfig(
                            tabID: tabID,
                            sourceID: 0,
                            activeDeckSourceID: 0,
                            isActive: true,
                            uvRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                            expectedAtlasSize: .zero,
                            hasAtlasFrame: false,
                            isCORSBlocked: false
                        )
                    )
                    .allowsHitTesting(false)
                } else {
                    Image(systemName: sourceMode == .canvas ? "sparkles.rectangle.stack" : "film")
                        .font(.system(size: 15))
                        .foregroundColor(.white.opacity(0.22))
                }
            }
            .frame(width: thumbSize.width, height: thumbSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(alignment: .topLeading) {
                Text("\(index + 1)")
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundColor(isActive ? .black : .white.opacity(0.85))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isActive ? Color.cyan : Color.black.opacity(0.72))
                    )
                    .padding(4)
            }

            HStack {
                Text(isActive ? "ACTIVE" : "Loading…")
                    .font(.system(size: 9.5, weight: isActive ? .bold : .regular))
                    .foregroundColor(isActive ? .cyan : .white.opacity(0.4))
                Spacer()
            }
            .padding(.horizontal, 2)
            .frame(height: footerHeight)
        }
        .padding(cardPadding)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isActive ? Color.cyan.opacity(0.10) : Color.white.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isActive ? Color.cyan.opacity(0.7) : Color.white.opacity(0.10), lineWidth: isActive ? 1.5 : 1)
        )
    }
}
