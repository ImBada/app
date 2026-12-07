import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sidebar

struct PlaylistSidebar: View {
    @ObservedObject var vm: PlaylistViewModel
    /// Redraws the sidebar when a folder opens or closes.
    @ObservedObject var groupExpansion: PlaylistGroupExpansion
    @Binding var draggedItemSourcePlaylistID: UUID?

    @State private var inlineEditID: UUID?
    @State private var inlineEditName = ""
    @FocusState private var isInlineEditFocused: Bool
    @State private var inlineEditType: EditType?
    @State private var showDuplicateAlert = false
    @State private var deletingGroupID: UUID?

    // Double-click detection without delaying single click
    @State private var lastTapID: UUID?
    @State private var lastTapTime: Date = .distantPast

    // Drag & drop
    @State private var draggedID: UUID?
    @State private var dropTargetID: UUID?
    @State private var itemDropTargetID: UUID?

    enum EditType { case playlist, group }

    var body: some View {
        VStack(spacing: 0) {
            // Sidebar header
            HStack(spacing: 4) {
                Spacer()

                // Import M3U8
                SidebarIconButton(icon: "square.and.arrow.down") {
                    vm.importPlaylist()
                }
                .disabled(vm.isLibraryReadOnly)

                // Add group
                SidebarIconButton(icon: "folder.badge.plus") {
                    createGroupInline()
                }
                .disabled(vm.isLibraryReadOnly)

                // Add playlist
                SidebarIconButton(icon: "plus") {
                    createPlaylistInline(inGroup: nil)
                }
                .disabled(vm.isLibraryReadOnly)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider().opacity(0.2)

            // Sidebar list
            ScrollView {
                LazyVStack(spacing: 0) {
                    playlistRow(vm.allPlaylist, groupID: nil)
                    Button {
                        if inlineEditID != nil { commitInlineEdit() }
                        vm.selectedPlaylistID = PlaylistSearchViewModel.sidebarID
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass").font(.system(size: 10))
                            Text("FastFind").font(.system(size: 11,
                                weight: vm.isFastFindSelected ? .semibold : .regular))
                            Spacer()
                        }
                        .foregroundColor(vm.isFastFindSelected ? .red : .white.opacity(0.7))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill(vm.isFastFindSelected ? Color.red.opacity(0.12) : .clear)
                            .padding(.horizontal, 4))
                    }
                    .buttonStyle(.plain)

                    ForEach(vm.library.sidebarItems) { item in
                        switch item {
                        case .group(let groupID):
                            if let group = vm.library.group(for: groupID) {
                                groupRow(group)
                            }
                        case .playlist(let playlistID):
                            if let playlist = vm.library.playlist(for: playlistID) {
                                playlistRow(playlist, groupID: nil)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
        .alert("Duplicate Name", isPresented: $showDuplicateAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("An item with this name already exists.")
        }
        .alert("Delete Group", isPresented: .init(
            get: { deletingGroupID != nil },
            set: { if !$0 { deletingGroupID = nil } }
        )) {
            Button("Delete group only") {
                if let id = deletingGroupID { vm.deleteGroup(id: id, deletePlaylists: false) }
                deletingGroupID = nil
            }
            Button("Delete group and playlists", role: .destructive) {
                if let id = deletingGroupID { vm.deleteGroup(id: id, deletePlaylists: true) }
                deletingGroupID = nil
            }
            Button("Cancel", role: .cancel) { deletingGroupID = nil }
        } message: {
            Text("Delete the playlists inside, or keep them?")
        }
        .onChange(of: isInlineEditFocused) { _, focused in
            if !focused && inlineEditID != nil {
                commitInlineEdit()
            }
        }
        .onChange(of: vm.isLibraryReadOnly) { _, isReadOnly in
            if isReadOnly {
                cancelInlineEdit()
                deletingGroupID = nil
            }
        }
        .onChange(of: draggedItemSourcePlaylistID) { _, sourceID in
            lastTapID = nil
            lastTapTime = .distantPast
            if sourceID == nil {
                itemDropTargetID = nil
            }
        }
    }

    // MARK: - Rows

    // Rows are Equatable views, so a change elsewhere in the view model (selection,
    // search, loaded decks) redraws only the rows whose inputs changed.

    private func groupRow(_ group: PlaylistGroup) -> some View {
        let id = group.id
        let name = group.name
        let canEdit = !vm.isHistoryGroup(id) && !vm.isLibraryReadOnly

        return VStack(spacing: 0) {
            SidebarGroupRow(
                id: id,
                name: name,
                isExpanded: group.isExpanded,
                canEdit: canEdit,
                isEditing: inlineEditID == id,
                isDropTarget: dropTargetID == id && draggedID != id,
                inlineEdit: inlineEdit,
                draggedID: $draggedID,
                dropDelegate: dropDelegate(targetID: id, isGroup: true, groupID: nil),
                onTap: { tapGroup(id: id, name: name, canEdit: canEdit) },
                onAddPlaylist: { createPlaylistInline(inGroup: id) },
                onRename: { beginInlineEdit(id: id, name: name, type: .group) },
                onDelete: { deletingGroupID = id }
            )
            .equatable()

            // Expanded children
            if group.isExpanded {
                ForEach(group.playlistIDs, id: \.self) { playlistID in
                    if let playlist = vm.library.playlist(for: playlistID) {
                        playlistRow(playlist, groupID: id)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
        }
        .clipped()
    }

    private func playlistRow(_ playlist: Playlist, groupID: UUID?) -> some View {
        let id = playlist.id
        let name = playlist.name
        let canRename = !vm.isAllPlaylist(id) && !vm.isHistoryPlaylist(id) && !vm.isLibraryReadOnly

        return SidebarPlaylistRow(
            id: id,
            name: name,
            itemCount: playlist.items.count,
            groupID: groupID,
            isSelected: vm.selectedPlaylistID == id,
            canRename: canRename,
            canDelete: vm.canEditPlaylist(id),
            isEditing: inlineEditID == id,
            isItemDropTarget: itemDropTargetID == id,
            showsInsertLine: dropTargetID == id && draggedID != id,
            inlineEdit: inlineEdit,
            draggedID: $draggedID,
            dropDelegate: dropDelegate(targetID: id, isGroup: false, groupID: groupID),
            onTap: { tapPlaylist(id: id, name: name, canRename: canRename) },
            onRename: { beginInlineEdit(id: id, name: name, type: .playlist) },
            onExport: { vm.exportPlaylist(id: id) },
            onDelete: { vm.deletePlaylist(id: id) }
        )
        .equatable()
    }

    private func tapGroup(id: UUID, name: String, canEdit: Bool) {
        if canEdit && handleDoubleTap(id: id) {
            beginInlineEdit(id: id, name: name, type: .group)
        } else {
            if inlineEditID != nil && inlineEditID != id {
                commitInlineEdit()
            }
            // Animating the rows would lay out and redraw the window on every
            // frame, so they appear at once and only the chevron turns.
            vm.toggleGroupExpanded(id: id)
        }
    }

    private func tapPlaylist(id: UUID, name: String, canRename: Bool) {
        if canRename && handleDoubleTap(id: id) {
            beginInlineEdit(id: id, name: name, type: .playlist)
        } else {
            if inlineEditID != nil && inlineEditID != id {
                commitInlineEdit()
            }
            vm.selectedPlaylistID = id
        }
    }

    private var inlineEdit: SidebarInlineEdit {
        SidebarInlineEdit(
            name: $inlineEditName,
            focus: $isInlineEditFocused,
            commit: commitInlineEdit,
            cancel: cancelInlineEdit
        )
    }

    private func dropDelegate(targetID: UUID, isGroup: Bool, groupID: UUID?) -> SidebarDropDelegate {
        SidebarDropDelegate(
            targetID: targetID, targetIsGroup: isGroup, targetGroupID: groupID,
            vm: vm,
            draggedID: $draggedID,
            dropTargetID: $dropTargetID,
            itemDropTargetID: $itemDropTargetID,
            draggedItemSourcePlaylistID: $draggedItemSourcePlaylistID
        )
    }

    // MARK: - Inline Creation & Editing

    /// Create a playlist with a temp name, then enter inline edit mode.
    private func createPlaylistInline(inGroup groupID: UUID?) {
        let tempName = uniquePlaylistName(inGroup: groupID)
        let createdID: UUID?
        if let gid = groupID {
            createdID = vm.createPlaylist(name: tempName, inGroup: gid)
        } else {
            createdID = vm.createPlaylist(name: tempName)
        }
        guard let createdID else { return }
        beginInlineEdit(id: createdID, name: tempName, type: .playlist)
    }

    /// Create a group with a temp name, then enter inline edit mode.
    private func createGroupInline() {
        let tempName = uniqueGroupName()
        guard let createdID = vm.createGroup(name: tempName) else { return }
        beginInlineEdit(id: createdID, name: tempName, type: .group)
    }

    private func uniquePlaylistName(inGroup groupID: UUID?) -> String {
        var name = "New Playlist"
        var i = 2
        while vm.isPlaylistNameTaken(name, inGroup: groupID) {
            name = "New Playlist \(i)"
            i += 1
        }
        return name
    }

    private func uniqueGroupName() -> String {
        var name = "New Group"
        var i = 2
        while vm.isGroupNameTaken(name) {
            name = "New Group \(i)"
            i += 1
        }
        return name
    }

    private func beginInlineEdit(id: UUID, name: String, type: EditType) {
        inlineEditID = id
        inlineEditName = name
        inlineEditType = type
        // Select the playlist being edited
        if type == .playlist {
            vm.selectedPlaylistID = id
        }
    }

    private func commitInlineEdit() {
        let name = inlineEditName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let id = inlineEditID, let type = inlineEditType else {
            cancelInlineEdit()
            return
        }
        switch type {
        case .playlist:
            let groupID = vm.groupContaining(playlistID: id)
            if vm.isPlaylistNameTaken(name, inGroup: groupID, excluding: id) {
                showDuplicateAlert = true
            } else {
                vm.renamePlaylist(id: id, name: name)
            }
        case .group:
            if vm.isGroupNameTaken(name, excluding: id) {
                showDuplicateAlert = true
            } else {
                vm.renameGroup(id: id, name: name)
            }
        }
        cancelInlineEdit()
    }

    private func cancelInlineEdit() {
        inlineEditID = nil
        inlineEditName = ""
        inlineEditType = nil
    }

    // MARK: - Double-click detection

    /// Returns true if this tap is a double-click (same item tapped twice within 300ms).
    /// Single tap always executes immediately — no delay.
    private func handleDoubleTap(id: UUID) -> Bool {
        let now = Date()
        if lastTapID == id && now.timeIntervalSince(lastTapTime) < 0.3 {
            lastTapID = nil
            lastTapTime = .distantPast
            return true
        }
        lastTapID = id
        lastTapTime = now
        return false
    }
}

// MARK: - Sidebar Rows

private let sidebarDropTypes: [UTType] = [.plainText, .playlistItems, .playlistSearchFiles, .fileURL]

private struct SidebarIconButton: View {
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.white.opacity(0.4))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.plain)
    }
}

/// The sidebar's inline rename field and what it commits to.
private struct SidebarInlineEdit {
    let name: Binding<String>
    let focus: FocusState<Bool>.Binding
    let commit: () -> Void
    let cancel: () -> Void
}

private struct SidebarInlineTextField: View {
    let edit: SidebarInlineEdit

    var body: some View {
        TextField("", text: edit.name, onCommit: edit.commit)
            .focused(edit.focus)
            .font(.system(size: 11, weight: .medium))
            .textFieldStyle(.plain)
            .foregroundColor(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.1)))
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.cyan.opacity(0.4), lineWidth: 1))
            .onExitCommand(perform: edit.cancel)
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    edit.focus.wrappedValue = true
                }
            }
    }
}

/// Equatable on what it displays. Actions, bindings, and the drop delegate are
/// excluded: they act on the same row, and the values they capture are compared.
private struct SidebarGroupRow: View, Equatable {
    let id: UUID
    let name: String
    let isExpanded: Bool
    let canEdit: Bool
    let isEditing: Bool
    let isDropTarget: Bool
    let inlineEdit: SidebarInlineEdit
    let draggedID: Binding<UUID?>
    let dropDelegate: SidebarDropDelegate
    let onTap: () -> Void
    let onAddPlaylist: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.isExpanded == rhs.isExpanded
            && lhs.canEdit == rhs.canEdit && lhs.isEditing == rhs.isEditing
            && lhs.isDropTarget == rhs.isDropTarget
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(.white.opacity(0.3))
                .frame(width: 14)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .animation(.easeOut(duration: 0.1), value: isExpanded)

            Image(systemName: isExpanded ? "folder.fill" : "folder")
                .font(.system(size: 10))
                .foregroundColor(.orange.opacity(0.7))

            if isEditing {
                SidebarInlineTextField(edit: inlineEdit)
            } else {
                Text(name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.7))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            if canEdit {
                // Add playlist to group
                SidebarIconButton(icon: "plus", action: onAddPlaylist)
                    .opacity(0.6)
            } else {
                Image(systemName: "lock.fill")
                    .font(.system(size: 8))
                    .foregroundColor(.white.opacity(0.2))
                    .frame(width: 18, height: 18)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .modifier(SidebarDragModifier(id: id, isEnabled: canEdit, draggedID: draggedID))
        .onDrop(of: sidebarDropTypes, delegate: dropDelegate)
        .overlay(alignment: .top) {
            if isDropTarget {
                // Group highlight for "drop into"
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.orange.opacity(0.6), lineWidth: 1.5)
                    .padding(.horizontal, 4)
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            if canEdit {
                Button("Add Playlist", action: onAddPlaylist)
                Button("Rename", action: onRename)
                Divider()
                Button("Delete", role: .destructive, action: onDelete)
            }
        }
    }
}

/// Equatable on what it displays. Actions, bindings, and the drop delegate are
/// excluded: they act on the same row, and the values they capture are compared.
private struct SidebarPlaylistRow: View, Equatable {
    let id: UUID
    let name: String
    let itemCount: Int
    /// The folder holding this row, or nil at the top level.
    let groupID: UUID?
    let isSelected: Bool
    let canRename: Bool
    let canDelete: Bool
    let isEditing: Bool
    let isItemDropTarget: Bool
    let showsInsertLine: Bool
    let inlineEdit: SidebarInlineEdit
    let draggedID: Binding<UUID?>
    let dropDelegate: SidebarDropDelegate
    let onTap: () -> Void
    let onRename: () -> Void
    let onExport: () -> Void
    let onDelete: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.itemCount == rhs.itemCount
            && lhs.groupID == rhs.groupID && lhs.isSelected == rhs.isSelected
            && lhs.canRename == rhs.canRename && lhs.canDelete == rhs.canDelete
            && lhs.isEditing == rhs.isEditing && lhs.isItemDropTarget == rhs.isItemDropTarget
            && lhs.showsInsertLine == rhs.showsInsertLine
    }

    private var indent: Bool { groupID != nil }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "music.note.list")
                .font(.system(size: 10))
                .foregroundColor(isSelected ? .red : .white.opacity(0.4))

            if isEditing {
                SidebarInlineTextField(edit: inlineEdit)
            } else {
                Text(name)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? .red : .white.opacity(0.7))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            Text("\(itemCount)")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.25))
        }
        .padding(.leading, indent ? 28 : 10)
        .padding(.trailing, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isSelected ? Color.red.opacity(0.12) : Color.clear)
                .padding(.horizontal, 4)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .modifier(SidebarDragModifier(id: id, isEnabled: canRename, draggedID: draggedID))
        .onDrop(of: sidebarDropTypes, delegate: dropDelegate)
        .overlay(alignment: .top) {
            if isItemDropTarget {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.cyan.opacity(0.8), lineWidth: 1.5)
                    .padding(.horizontal, 4)
                    .allowsHitTesting(false)
            } else if showsInsertLine {
                Rectangle()
                    .fill(Color.cyan.opacity(0.8))
                    .frame(height: 2)
                    .padding(.horizontal, indent ? 28 : 8)
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            if canRename {
                Button("Rename", action: onRename)
            }
            Button("Export M3U…", action: onExport)
            if canDelete {
                Divider()
                Button("Delete", role: .destructive, action: onDelete)
            }
        }
    }
}

// MARK: - Sidebar Drop Delegate

private struct SidebarDropDelegate: DropDelegate {
    let targetID: UUID
    let targetIsGroup: Bool
    let targetGroupID: UUID?  // non-nil if target is inside a group
    let vm: PlaylistViewModel
    @Binding var draggedID: UUID?
    @Binding var dropTargetID: UUID?
    @Binding var itemDropTargetID: UUID?
    @Binding var draggedItemSourcePlaylistID: UUID?

    private func containsPlaylistItems(_ info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.playlistItems])
    }

    private func containsSearchFiles(_ info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.playlistSearchFiles, .fileURL])
    }

    func dropEntered(info: DropInfo) {
        guard validateDrop(info: info) else { return }
        if containsPlaylistItems(info) || containsSearchFiles(info) {
            withAnimation(.easeOut(duration: 0.15)) {
                itemDropTargetID = targetID
            }
            return
        }

        withAnimation(.easeOut(duration: 0.15)) {
            dropTargetID = targetID
        }
    }

    func dropExited(info: DropInfo) {
        withAnimation(.easeOut(duration: 0.1)) {
            if dropTargetID == targetID { dropTargetID = nil }
            if itemDropTargetID == targetID { itemDropTargetID = nil }
        }
    }

    func validateDrop(info: DropInfo) -> Bool {
        if vm.isAllPlaylist(targetID) { return false }
        if containsSearchFiles(info) {
            return !targetIsGroup && vm.canEditPlaylist(targetID)
        }
        if containsPlaylistItems(info) {
            // A successful drop clears the source before its asynchronous copy
            // refreshes the sidebar. Ignore late hover callbacks from that drag.
            guard let sourceID = draggedItemSourcePlaylistID else { return false }
            return !targetIsGroup
                && vm.canEditPlaylist(targetID)
                && sourceID != targetID
        }

        guard let source = draggedID, source != targetID else { return false }
        if vm.isLibraryReadOnly { return false }
        if vm.isHistoryGroup(source) || vm.isHistoryPlaylist(source) { return false }
        if targetIsGroup && vm.isHistoryGroup(targetID) { return false }
        if let targetGroupID, vm.isHistoryGroup(targetGroupID) { return false }
        // Can't drop a group into another group
        if targetIsGroup && vm.library.group(for: source) != nil { return false }
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else { return DropProposal(operation: .forbidden) }
        return DropProposal(operation: containsPlaylistItems(info) || containsSearchFiles(info) ? .copy : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                draggedID = nil
                dropTargetID = nil
                itemDropTargetID = nil
                draggedItemSourcePlaylistID = nil
            }
        }

        guard validateDrop(info: info) else { return false }

        if containsSearchFiles(info) {
            let providers = info.itemProviders(for: [.playlistSearchFiles, .fileURL])
            guard !providers.isEmpty else { return false }
            PlaylistSearchDrag.addFiles(from: providers, to: targetID, playlist: vm)
            return true
        }
        if containsPlaylistItems(info) {
            guard let provider = info.itemProviders(for: [.playlistItems]).first else {
                return false
            }
            provider.loadDataRepresentation(
                forTypeIdentifier: UTType.playlistItems.identifier
            ) { data, error in
                guard error == nil,
                      let data,
                      let payload = try? JSONDecoder().decode(
                        PlaylistItemDragPayload.self,
                        from: data
                      ) else { return }
                DispatchQueue.main.async {
                    vm.copyItems(
                        ids: payload.itemIDs,
                        from: payload.sourcePlaylistID,
                        to: targetID
                    )
                }
            }
            return true
        }

        guard let sourceID = draggedID else { return false }
        let sourceIsGroup = vm.library.group(for: sourceID) != nil

        if targetIsGroup && !sourceIsGroup {
            // Drop playlist onto a group → add to group
            vm.dropPlaylistIntoGroup(playlistID: sourceID, groupID: targetID)
        } else if let gid = targetGroupID, !sourceIsGroup {
            // Drop on a playlist inside a group → reorder within/into group
            vm.movePlaylistInGroup(playlistID: sourceID, groupID: gid, beforeID: targetID)
        } else {
            // Reorder top-level sidebar items (or pull from group)
            vm.reorderSidebarItem(sourceID: sourceID, beforeID: targetID)
        }
        return true
    }
}

private struct SidebarDragModifier: ViewModifier {
    let id: UUID
    let isEnabled: Bool
    @Binding var draggedID: UUID?

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.onDrag {
                draggedID = id
                return NSItemProvider(object: id.uuidString as NSString)
            }
        } else {
            content
        }
    }
}
