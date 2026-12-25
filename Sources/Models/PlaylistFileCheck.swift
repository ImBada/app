import Combine
import Foundation

extension URL {
    /// In the user's Trash, or in a disk's own.
    var isInTrash: Bool { pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" } }
}

extension PlaylistItem {
    /// Whether its file can go away. A web video loads again from its link, and an entry imported
    /// without a file never had one.
    var hasLocalFile: Bool { webSourceURL == nil && !isMissing }

    /// Where the file is now, or nil when it is gone. Resolving a bookmark is slow for many entries,
    /// so the location found earlier is used while a file is still there. Never mounts a volume.
    /// A bookmark follows its file into the Trash, where Finder's Delete puts it: that is gone too.
    func findFile() -> URL? {
        guard !isMissing else { return nil }
        if let path = PlaylistItemLocationCache.shared.path(for: self), FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            if !url.isInTrash { return url }
        }
        guard let url = resolveURL(options: [.withoutUI, .withoutMounting]), !url.isInTrash else { return nil }
        return url
    }
}

/// Which playlist entries have lost their file since they were added: deleted, in the Trash, or on a disk that
/// is not connected. Nothing is saved, because the file can come back.
@MainActor
final class PlaylistFileCheck: ObservableObject {
    @Published private(set) var missingIDs: Set<UUID> = []

    /// Off the main thread: a disk that does not answer can hold a check up for a long time.
    private let queue = DispatchQueue(label: "PlaylistFileCheck", qos: .utility)
    private(set) var isChecking = false
    /// The latest entries asked for during a check. Earlier ones are no longer on screen.
    private var waiting: [PlaylistItem]?

    func check(_ items: [PlaylistItem]) {
        let items = items.filter(\.hasLocalFile)
        guard !items.isEmpty else { return }
        guard !isChecking else {
            waiting = items
            return
        }
        isChecking = true
        queue.async {
            let missing = Set(items.filter { $0.findFile() == nil }.map(\.id))
            DispatchQueue.main.async { [weak self] in
                self?.finish(items, missing: missing)
            }
        }
    }

    private func finish(_ items: [PlaylistItem], missing: Set<UUID>) {
        set(missingIDs.subtracting(items.map(\.id)).union(missing))
        isChecking = false
        if let next = waiting {
            waiting = nil
            check(next)
        }
    }

    /// Records what loading the entry found.
    func record(_ item: PlaylistItem, isMissing: Bool) {
        set(isMissing ? missingIDs.union([item.id]) : missingIDs.subtracting([item.id]))
    }

    private func set(_ ids: Set<UUID>) {
        if ids != missingIDs { missingIDs = ids }
    }
}
