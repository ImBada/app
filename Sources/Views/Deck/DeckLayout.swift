import AppKit

/// Where the deck's parts go in its window, as the SwiftUI deck laid them out: the video on the
/// left, centered on the panel's height; the title row over the scene, timeline and controls on
/// the right, with the rate fader beside them; the hot cue row unfolding underneath.
struct DeckLayout: Equatable {
    /// The window's edge inset, the Web Browser chrome's (`WebBrowserView.chromeInset`).
    static let padding: CGFloat = 8
    /// The deck window's background, also the mini deck's.
    static let background = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1)
    static let spacing: CGFloat = 10
    static let rowSpacing: CGFloat = 5
    static let minimumPanelWidth: CGFloat = 200

    var video: NSRect
    var titleRow: NSRect
    /// The area the waveform, still image controls, web importer and preflight share.
    var scene: NSRect
    /// The waveform's place in the scene: as tall as it may be, centered.
    var waveform: NSRect
    var overviewBar: NSRect
    var statusLine: NSRect
    var controlsRow: NSRect
    var rateFader: NSRect
    var hotCues: NSRect
    /// The video's width: the hot cue row's label column.
    var videoWidth: CGFloat

    /// `panelHeight` holds the panel still while the window grows for the hot cues; `nil` fills
    /// the window. A still image or PDF has no timeline, and keeps room for its controls.
    init(size: NSSize, panelHeight: CGFloat?, revealHeight: CGFloat, isStillImage: Bool, isPDF: Bool,
         pdfPageCount: Int = 1, scale: CGFloat) {
        let padding = Self.padding
        let availableWidth = size.width - padding * 2
        let availableHeight = panelHeight ?? (size.height - padding * 2)
        // Fit 16:9 video within 45% of the width and the full height, leaving the controls row
        // (and a still image's or PDF's controls), with the rate fader beside them, room to fit.
        let controlsMinimumWidth = (isStillImage
            ? max(DeckStillImageControlsView.minimumWidth, DeckControlsRowView.minimumWidth(isPDF: isPDF, pdfPageCount: pdfPageCount))
            : DeckControlsRowView.minimumWidth(isPDF: false, isStillImage: false))
            + Self.spacing + DeckRateFaderView.width
        let videoWidth = max(0, min(availableWidth * 0.45, availableHeight * 16 / 9,
                                    availableWidth - Self.spacing - controlsMinimumWidth))
        let videoHeight = videoWidth * 9 / 16
        let rowHeight = max(0, availableHeight)
        self.videoWidth = videoWidth

        let panelX = padding + videoWidth + Self.spacing
        let panelWidth = max(Self.minimumPanelWidth, availableWidth - videoWidth - Self.spacing)
        let columnWidth = max(0, panelWidth - Self.spacing - DeckRateFaderView.width)

        // The left column under the title row: the scene takes what the rows leave. The
        // waveform is never shorter than its minimum; when the window is too short for it the
        // panel overflows, centered on the row as SwiftUI centers it.
        let timelineHeight = isStillImage ? 0
            : DeckOverviewBarView.height + Self.rowSpacing + DeckStatusLineView.height + Self.rowSpacing
        let fixedHeight = DeckTitleRowView.height + Self.rowSpacing + timelineHeight + Self.rowSpacing
            + DeckControlsRowView.height
        let sceneMinimum = isStillImage ? 0 : DeckWaveformStripView.minimumHeight
        let sceneHeight = max(sceneMinimum, rowHeight - fixedHeight)
        let panelHeight = max(rowHeight, fixedHeight + sceneHeight)
        let panelY = padding + (rowHeight - panelHeight) / 2

        var y = panelY
        let titleRow = NSRect(x: panelX, y: y, width: panelWidth, height: DeckTitleRowView.height)
        y += DeckTitleRowView.height + Self.rowSpacing
        let scene = NSRect(x: panelX, y: y, width: columnWidth, height: sceneHeight)
        y += sceneHeight + Self.rowSpacing
        let overviewBar = NSRect(x: panelX, y: y, width: columnWidth, height: DeckOverviewBarView.height)
        if !isStillImage { y += DeckOverviewBarView.height + Self.rowSpacing }
        let statusLine = NSRect(x: panelX, y: y, width: columnWidth, height: DeckStatusLineView.height)
        if !isStillImage { y += DeckStatusLineView.height + Self.rowSpacing }
        let controlsRow = NSRect(x: panelX, y: y, width: columnWidth, height: DeckControlsRowView.height)
        let faderY = titleRow.maxY + Self.rowSpacing
        let rateFader = NSRect(x: panelX + columnWidth + Self.spacing, y: faderY,
                               width: DeckRateFaderView.width, height: panelY + panelHeight - faderY)
        let waveformHeight = min(max(sceneHeight, DeckWaveformStripView.minimumHeight),
                                 DeckWaveformStripView.maximumHeight)
        let waveform = NSRect(x: 0, y: (sceneHeight - waveformHeight) / 2, width: columnWidth, height: waveformHeight)

        func round(_ rect: NSRect) -> NSRect { Self.pixelRounded(rect, scale: scale) }
        video = round(NSRect(x: padding, y: padding + (rowHeight - videoHeight) / 2,
                             width: videoWidth, height: videoHeight))
        self.titleRow = round(titleRow)
        self.scene = round(scene)
        self.waveform = round(waveform)
        self.overviewBar = round(overviewBar)
        self.statusLine = round(statusLine)
        self.controlsRow = round(controlsRow)
        self.rateFader = round(rateFader)
        hotCues = round(NSRect(x: padding, y: padding + rowHeight, width: max(0, availableWidth),
                               height: revealHeight))
    }

    /// A rect with its edges on device pixels, as SwiftUI places views.
    static func pixelRounded(_ rect: NSRect, scale: CGFloat) -> NSRect {
        func round(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = round(rect.minX), minY = round(rect.minY)
        return NSRect(x: minX, y: minY, width: round(rect.maxX) - minX, height: round(rect.maxY) - minY)
    }
}
