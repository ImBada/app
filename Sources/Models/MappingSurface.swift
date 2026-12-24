import Foundation

/// A window with input mappings of its own, beside the decks and mini decks. The mapping stores
/// (`MIDIMappingStore.shared`) and Settings' mapping target picker both follow `all`.
struct MappingSurface: Identifiable {
    /// The number of its store (`MIDIMappingStore.deck`). Saved mappings and layouts carry it:
    /// never change one.
    let id: Int
    /// Its name in Settings.
    let title: LocalizedStringResource
    /// The actions Settings lists for it. Nil for Effects and the Dashboard, whose stores hold
    /// effect and preset mappings, and the Dashboard's controls, instead.
    let category: MIDIAction.Category?
    /// Whether Settings offers it in this build. Its store is there in every build.
    var isAvailable = true

    /// In the order Settings lists them.
    static let all = [
        MappingSurface(id: 0, title: "Playlist", category: .playlist),
        MappingSurface(id: MIDIMappingStore.masterDeck, title: "Master", category: .master),
        MappingSurface(id: MIDIMappingStore.browserDeck, title: "Browser", category: .browser,
                       isAvailable: WebBrowserFeature.isEnabled),
        MappingSurface(id: MIDIMappingStore.effectsDeck, title: "FX", category: nil, isAvailable: Ver2Features.isEnabled),
        MappingSurface(id: MIDIMappingStore.clockDeck, title: "BPM Clock", category: .clock,
                       isAvailable: Ver2Features.isEnabled),
        MappingSurface(id: MIDIMappingStore.timecodeDeck, title: "Timecode", category: .timecode,
                       isAvailable: Ver2Features.isEnabled),
        MappingSurface(id: MIDIMappingStore.cueListDeck, title: "Cue List", category: .cueList,
                       isAvailable: Ver2Features.isEnabled),
        MappingSurface(id: MIDIMappingStore.dashboardDeck, title: "Dashboard", category: nil,
                       isAvailable: Ver2Features.isEnabled),
    ]
}
