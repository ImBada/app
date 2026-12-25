import AppKit

/// Where the Dual Deck window's parts go: the two waveforms one above the other across the window,
/// then a panel for each deck, the videos meeting in the middle with the rate faders either side,
/// next to the tempos. The hot cues and the crossfader unfold under all that, as a deck's hot cues do.
struct DualDeckLayout: Equatable {
    static let padding: CGFloat = 8
    static let spacing: CGFloat = 10
    static let rowSpacing: CGFloat = 5
    /// Between the two waveforms, and the two videos.
    static let pairSpacing: CGFloat = 2
    static let videoSpacing: CGFloat = 8
    /// The deck's number at the head of its waveform.
    static let tagWidth: CGFloat = 20
    static let numbersHeight: CGFloat = 26
    static let stripHeight: (minimum: CGFloat, preferred: CGFloat) = (36, DeckWaveformStripView.maximumHeight)
    /// Under the header.
    static let top = WindowChrome.headerHeight + 1 + 6
    /// The title row, the numbers, the timeline and the controls.
    static let panelMinimumHeight = DeckTitleRowView.height + numbersHeight + DeckOverviewBarView.height
        + DeckControlsRowView.height + rowSpacing * 3
    /// Room for a PDF's controls row.
    static let columnMinimumWidth: CGFloat = 304
    /// Room for the two videos.
    static let centerMinimumWidth: CGFloat = 260
    /// What is as wide in every window: the padding, the rate faders and the gaps.
    private static let fixedWidth = (padding + DeckRateFaderView.width + spacing * 2) * 2
    private static let fixedHeight = top + pairSpacing + padding * 2

    /// With the hot cues folded, as is `defaultSize`.
    static let minimumSize = NSSize(width: fixedWidth + columnMinimumWidth * 2 + centerMinimumWidth,
                                    height: fixedHeight + stripHeight.minimum * 2 + panelMinimumHeight)
    static let defaultSize = NSSize(width: 1180, height: fixedHeight + 62 * 2 + panelMinimumHeight)

    /// One deck's places.
    struct Side: Equatable {
        var tag = NSRect.zero
        var strip = NSRect.zero
        var rateFader = NSRect.zero
        var titleRow = NSRect.zero
        var numbers = NSRect.zero
        /// In the middle of the numbers.
        var status = NSRect.zero
        var overviewBar = NSRect.zero
        var controlsRow = NSRect.zero
        /// Under the window's folded height, as is the crossfader.
        var hotCues = NSRect.zero
        var video = NSRect.zero
    }

    var a = Side()
    var b = Side()
    /// Between the two decks' hot cues.
    var crossfader = NSRect.zero

    /// `size` is the window's without the unfolded row.
    init(size: NSSize, scale: CGFloat) {
        let padding = Self.padding, spacing = Self.spacing, rowSpacing = Self.rowSpacing
        let fader = DeckRateFaderView.width

        // The waveforms take more height up to their preferred one, then the videos as far as the
        // columns leave them width, then the waveforms the rest.
        let centerMaximum = max(Self.centerMinimumWidth, size.width - Self.fixedWidth - Self.columnMinimumWidth * 2)
        let videoMaximum = (centerMaximum - Self.videoSpacing) / 2 * 9 / 16
        let panelMaximum = max(Self.panelMinimumHeight, videoMaximum)
        var rest = max(0, size.height - Self.minimumSize.height)
        let stripGrowth = min(rest, (Self.stripHeight.preferred - Self.stripHeight.minimum) * 2)
        rest -= stripGrowth
        let panelGrowth = min(rest, panelMaximum - Self.panelMinimumHeight)
        rest -= panelGrowth
        let stripHeight = Self.stripHeight.minimum + (stripGrowth + rest) / 2
        let panelHeight = Self.panelMinimumHeight + panelGrowth

        let centerWidth = min(centerMaximum, max(Self.centerMinimumWidth, panelHeight * 16 / 9 * 2 + Self.videoSpacing))
        let videoWidth = min((centerWidth - Self.videoSpacing) / 2, panelHeight * 16 / 9)
        let videoHeight = videoWidth * 9 / 16
        let columnWidth = max(0, (size.width - Self.fixedWidth - centerWidth) / 2)
        let panelTop = Self.top + stripHeight * 2 + Self.pairSpacing + padding
        let hotCueTop = size.height - padding + DeckLayout.spacing

        func round(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSRect {
            DeckLayout.pixelRounded(NSRect(x: x, y: y, width: width, height: height), scale: scale)
        }
        func side(isB: Bool) -> Side {
            var side = Side()
            let stripTop = Self.top + (isB ? stripHeight + Self.pairSpacing : 0)
            side.tag = round(padding, stripTop, Self.tagWidth, stripHeight)
            side.strip = round(padding + Self.tagWidth, stripTop, size.width - padding * 2 - Self.tagWidth, stripHeight)
            let x = isB ? size.width - padding - columnWidth : padding
            let faderX = isB ? x - spacing - fader : x + columnWidth + spacing
            side.rateFader = round(faderX, panelTop, fader, panelHeight)
            var y = panelTop
            func row(_ height: CGFloat) -> NSRect {
                defer { y += height + rowSpacing }
                return round(x, y, columnWidth, height)
            }
            side.titleRow = row(DeckTitleRowView.height)
            // The numbers take what a taller panel leaves.
            side.numbers = row(Self.numbersHeight + panelHeight - Self.panelMinimumHeight)
            side.overviewBar = row(DeckOverviewBarView.height)
            side.controlsRow = row(DeckControlsRowView.height)
            // Under the rate fader too.
            side.hotCues = round(isB ? faderX : x, hotCueTop, columnWidth + fader + spacing, DeckHotCueRowView.height)
            let (tempo, time) = (DualDeckNumbersView.tempoWidth, DualDeckNumbersView.timeWidth)
            side.status = round(x + (isB ? tempo : time), side.numbers.midY - DeckStatusLineView.height / 2,
                                columnWidth - tempo - time, DeckStatusLineView.height)
            let middle = size.width / 2
            side.video = round(isB ? middle + Self.videoSpacing / 2 : middle - Self.videoSpacing / 2 - videoWidth,
                               panelTop + (panelHeight - videoHeight) / 2, videoWidth, videoHeight)
            return side
        }
        a = side(isB: false)
        b = side(isB: true)
        crossfader = round((size.width - centerWidth) / 2,
                           hotCueTop + (DeckHotCueRowView.height - MasterFaderView.thickness) / 2,
                           centerWidth, MasterFaderView.thickness)
    }
}
