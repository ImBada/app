import Foundation

/// One sidebar row: ALL, FastFind, a folder, or a playlist.
struct PlaylistSidebarRow: Equatable {
    enum Kind: Equatable {
        /// `groupID` is the folder holding the playlist, or nil at the top level.
        case playlist(groupID: UUID?)
        case group(isExpanded: Bool)
        case fastFind
    }

    let id: UUID
    let kind: Kind
    let name: String
    let itemCount: Int
    let isSelected: Bool
    /// Playlists: rename and drag. Folders: add a playlist, rename, delete, and drag.
    let canEdit: Bool
    /// Playlists only.
    let canDelete: Bool

    var isGroup: Bool {
        if case .group = kind { return true }
        return false
    }

    var isPlaylist: Bool {
        if case .playlist = kind { return true }
        return false
    }

    var groupID: UUID? {
        if case .playlist(let groupID) = kind { return groupID }
        return nil
    }
}

enum PlaylistSidebarRows {
    /// The rows in display order: ALL, FastFind, then the library's folders and playlists,
    /// with the playlists of an open folder right after it.
    static func make(
        library: PlaylistLibrary,
        allPlaylist: Playlist,
        selectedID: UUID?,
        isReadOnly: Bool
    ) -> [PlaylistSidebarRow] {
        func playlistRow(_ playlist: Playlist, groupID: UUID?) -> PlaylistSidebarRow {
            let id = playlist.id
            return PlaylistSidebarRow(
                id: id,
                kind: .playlist(groupID: groupID),
                name: playlist.name,
                itemCount: playlist.items.count,
                isSelected: selectedID == id,
                canEdit: !isReadOnly && !library.isAllPlaylist(id) && !library.isHistoryPlaylist(id),
                canDelete: !isReadOnly && library.canEditPlaylist(id)
            )
        }

        var rows = [
            playlistRow(allPlaylist, groupID: nil),
            PlaylistSidebarRow(
                id: PlaylistSearchViewModel.sidebarID,
                kind: .fastFind,
                name: "FastFind",
                itemCount: 0,
                isSelected: selectedID == PlaylistSearchViewModel.sidebarID,
                canEdit: false,
                canDelete: false
            ),
        ]
        for item in library.sidebarItems {
            switch item {
            case .playlist(let id):
                if let playlist = library.playlists[id] {
                    rows.append(playlistRow(playlist, groupID: nil))
                }
            case .group(let id):
                guard let group = library.groups[id] else { continue }
                rows.append(PlaylistSidebarRow(
                    id: id,
                    kind: .group(isExpanded: group.isExpanded),
                    name: group.name,
                    itemCount: 0,
                    isSelected: false,
                    canEdit: !isReadOnly && !library.isHistoryGroup(id),
                    canDelete: false
                ))
                guard group.isExpanded else { continue }
                for playlistID in group.playlistIDs {
                    if let playlist = library.playlists[playlistID] {
                        rows.append(playlistRow(playlist, groupID: id))
                    }
                }
            }
        }
        return rows
    }
}

/// What a drag over a sidebar row would do.
enum PlaylistSidebarDrop: Equatable {
    /// Copy playlist entries from another playlist into the target playlist.
    case copyItems(itemIDs: [UUID], sourcePlaylistID: UUID)
    /// Add files from FastFind or Finder to the target playlist.
    case addFiles
    /// Move a sidebar playlist or folder: into a folder, or before the target row.
    case moveSidebarItem(UUID)

    /// The dragged content, as far as the sidebar can tell from the pasteboard.
    enum Content {
        case sidebarItem(UUID)
        case playlistItems(PlaylistItemDragPayload)
        case files
    }

    /// The drop the target row accepts, or nil. Same rules as the SwiftUI sidebar had.
    static func validate(
        _ content: Content,
        on target: PlaylistSidebarRow,
        library: PlaylistLibrary,
        isReadOnly: Bool
    ) -> PlaylistSidebarDrop? {
        guard target.kind != .fastFind, !library.isAllPlaylist(target.id) else { return nil }
        let canEditTarget = !isReadOnly && library.canEditPlaylist(target.id)
        switch content {
        case .files:
            return !target.isGroup && canEditTarget ? .addFiles : nil
        case .playlistItems(let payload):
            guard !target.isGroup, canEditTarget, payload.sourcePlaylistID != target.id else { return nil }
            return .copyItems(itemIDs: payload.itemIDs, sourcePlaylistID: payload.sourcePlaylistID)
        case .sidebarItem(let source):
            guard source != target.id, !isReadOnly,
                  !library.isHistoryGroup(source), !library.isHistoryPlaylist(source) else { return nil }
            if target.isGroup && library.isHistoryGroup(target.id) { return nil }
            if let groupID = target.groupID, library.isHistoryGroup(groupID) { return nil }
            // A folder cannot go inside another folder.
            if target.isGroup && library.groups[source] != nil { return nil }
            return .moveSidebarItem(source)
        }
    }
}
