import AppKit
import UniformTypeIdentifiers

extension PlaylistSearchViewModel {
    @discardableResult
    func load(_ entry: PlaylistSearchEntry, to deck: Int, playlist: PlaylistViewModel) -> Bool {
        guard !entry.isDirectory else { return false }
        let accessed = directory?.startAccessingSecurityScopedResource() == true
        defer { if accessed { directory?.stopAccessingSecurityScopedResource() } }
        do {
            let accepted = playlist.loadToDeck(item: try PlaylistItem(url: entry.url), deckNumber: deck)
            if accepted { didLoadResult(entry.id) }
            return accepted
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
