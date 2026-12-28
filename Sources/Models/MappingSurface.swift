import Foundation

/// A window with input mappings of its own, beside the decks, the mini decks, the Dashboard's
/// profiles and the Clips added to the first. The mapping stores (`MIDIMappingStore.shared`) and
/// Settings' mapping target picker both follow `all`.
struct MappingSurface: Identifiable {
    /// The number of its store (`MIDIMappingStore.deck`). Saved mappings and layouts carry it:
    /// never change one.
    let id: Int
    /// Its name in Settings.
    let title: LocalizedStringResource
    /// The actions Settings lists for it. Nil for Effects and Clips, whose stores hold mappings of
    /// their own kinds instead.
    let category: MIDIAction.Category?
    /// Whether Settings offers it in this build. Its store is there in every build.
    var isAvailable = true

    /// In the order Settings lists them.
    static let all = [
        MappingSurface(id: 0, title: "Playlist", category: .playlist),
        MappingSurface(id: MIDIMappingStore.masterDeck, title: "Master", category: .master),
        MappingSurface(id: MIDIMappingStore.browserDeck, title: "Browser", category: .browser,
                       isAvailable: WebBrowserFeature.isEnabled),
        MappingSurface(id: MIDIMappingStore.effectsDeck, title: "FX", category: nil),
        MappingSurface(id: MIDIMappingStore.clockDeck, title: "BPM Clock", category: .clock),
        MappingSurface(id: MIDIMappingStore.timecodeDeck, title: "Timecode", category: .timecode),
        MappingSurface(id: MIDIMappingStore.cueListDeck, title: "Cue List", category: .cueList),
        MappingSurface(id: MIDIMappingStore.dualDeckDeck, title: "Dual Deck", category: .dualDeck,
                       isAvailable: BeatSync.isSupported),
        // Settings lists every Clips by its name instead (`ClipLibraries`).
        MappingSurface(id: MIDIMappingStore.clipsDeck, title: "Clips", category: nil, isAvailable: false),
    ]
}
