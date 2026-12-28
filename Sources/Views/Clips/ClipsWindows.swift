import AppKit

/// The Clips windows: one for each Clips that is open.
@MainActor
final class ClipsWindows: ProfileWindows<ClipsProfiles, ClipsWindowController> {
    private let openLink: ((URL) -> Void)?
    private let miniDeck: (Int) -> MiniDeckController?
    private let showDeck: (Int) -> Void

    /// The rest is as for `ClipsWindowController`.
    init(clips: ClipsProfiles, openLink: ((URL) -> Void)? = nil, miniDeck: @escaping (Int) -> MiniDeckController? = { _ in nil },
         showDeck: @escaping (Int) -> Void = { _ in }) {
        self.openLink = openLink
        self.miniDeck = miniDeck
        self.showDeck = showDeck
        super.init(profiles: clips)
    }

    override var kind: String { "Clips" }
    override var noun: String { "Clips window" }

    override func makeController(_ id: Int) -> ClipsWindowController {
        ClipsWindowController(model: profiles.model(id), recent: profiles.recent, openLink: openLink, miniDeck: miniDeck, showDeck: showDeck)
    }

    override func stateKey(_ id: Int) -> String { ClipsWindowController.stateKey(id) }

    override func losses(of id: Int) -> String {
        let count = profiles.libraries.library(id)?.clips.count ?? 0
        return count == 0 ? "It has no clips."
            : (count == 1 ? "Its clip and input mappings go with it." : "Its \(count) clips and its input mappings go with it.")
            + " The files stay where they are."
    }

    /// Makes them those of a layout, and closes the windows of the others. Its own windows come with
    /// `applyLayout`.
    func restore(_ saved: [LayoutState.Clips]) {
        closeAll(but: saved.map(\.id))
        profiles.restore(saved)
    }
}
