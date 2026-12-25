import AppKit

/// What a deck window shows of its deck, which the Dual Deck window can show in its place: the same
/// views move over, so the deck has one of each wherever it is.
@MainActor
struct DeckParts {
    let videoOverlay: DeckVideoOverlayView
    let titleRow: DeckTitleRowView
    /// Holds the waveform, or the importer, the preflight or the still image controls in its place.
    let scene: NSView
    let waveformStrip: DeckWaveformStripView
    let overviewBar: DeckOverviewBarView
    let statusLine: DeckStatusLineView
    let controlsRow: DeckControlsRowView
    let rateFader: DeckRateFaderView

    /// Leaves out what the Dual Deck window shows its own way: its own close button, tempo, times,
    /// zoom and input mapping buttons, and the hot cues of both decks.
    func setInDualDeck(_ isInDualDeck: Bool) {
        titleRow.showsCloseButton = !isInDualDeck
        controlsRow.showsHotCueButton = !isInDualDeck
        controlsRow.showsMappingButton = !isInDualDeck
        statusLine.showsTimes = !isInDualDeck
        waveformStrip.showsZoomButtons = !isInDualDeck
        rateFader.showsTempoLine = !isInDualDeck
    }
}

/// A deck the Dual Deck window can show: a deck window's content.
@MainActor
protocol DualDeckGuest: AnyObject {
    var player: PlayerViewModel { get }
    var midi: MIDIViewModel { get }
    var parts: DeckParts { get }
    /// The deck's own window, hidden while the deck is in the Dual Deck window.
    var window: NSWindow? { get }
    /// That window while it is hidden. AppKit lets go of a window that is not on screen, and the deck
    /// would close with it.
    var hiddenWindow: NSWindow? { get set }
    /// Opened in the Dual Deck window, with nothing on it yet and its own window never shown.
    var isUnused: Bool { get }
    /// Moves the parts into `host`, which lays them out until `takeBackParts()`.
    func lendParts(to host: NSView)
    func takeBackParts()
    /// Opens a file dropped on the deck.
    func openDropped(_ url: URL)
}

extension NSDraggingInfo {
    /// The first file dragged; nil without one.
    var draggedFileURL: URL? {
        let urls = draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                  options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.first
    }
}
