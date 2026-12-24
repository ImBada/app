import Foundation

extension Notification.Name {
    static let showWaveformHint = Notification.Name("VJDeck.showWaveformHint")
    static let dismissWaveformHint = Notification.Name("VJDeck.dismissWaveformHint")
}

enum DeckTutorialState {
    /// Bump only when an update should show the deck tutorial once again to
    /// users who already completed an earlier tutorial revision.
    static let shownKey = "VJDeck.tutorialShown.rateFaderV2"
}
