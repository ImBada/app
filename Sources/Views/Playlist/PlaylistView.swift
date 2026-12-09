import SwiftUI
import UniformTypeIdentifiers

struct PlaylistView: View {
    @ObservedObject var vm = PlaylistViewModel.shared
    private var selection: Set<UUID> {
        get { vm.selectedItemIDs }
        nonmutating set { vm.selectedItemIDs = newValue }
    }
    @State private var sidebarWidth: CGFloat = 180
    @State private var draggedItemSourcePlaylistID: UUID?
    @State private var editingItemID: UUID?
    @State private var editingItemPlaylistID: UUID?
    @State private var itemEditName = ""
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        GeometryReader { outer in
        HStack(spacing: 0) {
            // Sidebar (collapsible, resizable)
            if vm.isSidebarVisible {
                let maxSidebar = min(300, outer.size.width - 320)

                PlaylistSidebar(
                    vm: vm,
                    groupExpansion: vm.groupExpansion,
                    draggedItemSourcePlaylistID: $draggedItemSourcePlaylistID
                )
                    .frame(width: min(sidebarWidth, maxSidebar))
                    .clipped()

                // Resize handle
                Rectangle()
                    .fill(Color.white.opacity(0.06))
                    .frame(width: 3)
                    .padding(.horizontal, 3)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            NSCursor.resizeLeftRight.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let newWidth = value.location.x
                                sidebarWidth = max(PlaylistWindowController.minSidebarWidth, min(maxSidebar, newWidth))
                            }
                    )
            }

            // Main content — constrain to remaining width
            let mainWidth = outer.size.width - (vm.isSidebarVisible ? sidebarWidth + 9 : 0)

            Group {
            if vm.isFastFindSelected {
                PlaylistSearchView(model: vm.fastFind, playlist: vm)
            } else {
            VStack(spacing: 0) {
                // Toolbar
                contentToolbar

                Divider().opacity(0.3)

                searchBar

                Divider().opacity(0.3)

                // Item list
                if let playlist = vm.selectedPlaylist {
                    itemList(playlist)
                } else {
                    emptyState
                }

                Divider().opacity(0.3)

                // Bottom bar
                bottomBar
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            }
            }
            .frame(width: max(0, mainWidth))
        }
        .background(Color(red: 0.09, green: 0.09, blue: 0.11))
        .background {
            Group {
                // Off while typing, where Cmd-Delete deletes text instead of items.
                Button("Delete Selected", action: removeSelectedItems)
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(!vm.canEditSelectedPlaylist || isSearchFocused || editingItemID != nil)

                Button("Rename Selected", action: beginRenamingSelectedItem)
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(
                        !vm.canRenameSelectedItems
                            || isSearchFocused
                            || selection.count != 1
                            || editingItemID != nil
                    )
            }
            .hidden()
        }
        }
        .frame(minWidth: 500, minHeight: 300)
        .alert("Playlist Library Is Read-Only", isPresented: Binding(
            get: { vm.persistenceErrorMessage != nil },
            set: { if !$0 { vm.dismissPersistenceError() } }
        )) {
            if vm.recoveryBackupURL != nil {
                Button("Reveal Backup") { vm.revealRecoveryBackup() }
                Button("Start New Library", role: .destructive) {
                    vm.startNewLibraryAfterRecovery()
                }
                Button("Keep Read Only", role: .cancel) { vm.dismissPersistenceError() }
            } else {
                Button("OK", role: .cancel) { vm.dismissPersistenceError() }
            }
        } message: {
            Text(vm.persistenceErrorMessage ?? "Playlist changes cannot be saved.")
        }
        .onChange(of: vm.isLibraryReadOnly) { _, isReadOnly in
            if isReadOnly { cancelItemRename() }
        }
        .onChange(of: vm.selectedPlaylistID) { _, _ in
            commitItemRename()
            draggedItemSourcePlaylistID = nil
        }
        .onDisappear {
            commitItemRename()
        }
    }

    // MARK: - Content Toolbar

    private var contentToolbar: some View {
        HStack(spacing: 6) {
            // Toggle sidebar
            Button {
                withAnimation(.easeOut(duration: 0.1)) {
                    vm.isSidebarVisible.toggle()
                }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(0.5))
            }
            .buttonStyle(.plain)

            if let playlist = vm.selectedPlaylist {
                Text(playlist.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.7))
            }

            Spacer()

            if vm.isLibraryReadOnly {
                Button {
                    vm.presentPersistenceStatus()
                } label: {
                    Label("Read Only", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.orange.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help("Show playlist storage status")
            }
        }
        .padding(.leading, vm.isSidebarVisible ? 10 : PlaylistWindowController.trafficLightInset)
        .padding(.trailing, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var searchBar: some View {
        PlaylistSearchField(text: $vm.searchText, focus: $isSearchFocused)
    }

    // MARK: - Item List

    private func itemList(_ playlist: Playlist) -> some View {
        let isHistory = vm.isHistoryPlaylist(playlist.id)
        let isAll = vm.isAllPlaylist(playlist.id)
        let isFiltering = vm.isSearchActive
        let canEdit = vm.canEditPlaylist(playlist.id)
        let canRename = vm.canRenameItems(in: playlist.id)
        let rows = vm.visibleRows
        let deckNumbers = vm.sortedDeckNumbers

        func makeRow(_ row: Int) -> PlaylistItemRow {
            let item = rows.items[row]
            return PlaylistItemRow(
                item: item,
                index: rows.indices[row] + 1,
                deckNumbers: deckNumbers,
                loadedDeckNumbers: Set(deckNumbers.filter { vm.isItemLoaded(item, inDeck: $0) }),
                canRemove: canEdit,
                canRename: canRename,
                isRenaming: editingItemID == item.id
                    && editingItemPlaylistID == playlist.id,
                renameText: $itemEditName,
                onLoadToDeck: { deckNumber in
                    vm.loadToDeck(item: item, deckNumber: deckNumber)
                },
                onRemove: {
                    vm.removeItems(ids: [item.id])
                    selection.remove(item.id)
                },
                onBeginRename: { beginItemRename(item, in: playlist.id) },
                onCommitRename: commitItemRename,
                onCancelRename: cancelItemRename
            )
        }

        return PlaylistItemsTable(
            playlistID: playlist.id,
            items: rows.items,
            selection: $vm.selectedItemIDs,
            canDrag: !vm.isLibraryReadOnly && editingItemID == nil,
            canReorder: canEdit && !isFiltering,
            onDragStarted: { draggedItemSourcePlaylistID = playlist.id },
            onDragEnded: { draggedItemSourcePlaylistID = nil },
            onMove: { source, destination in
                guard vm.selectedPlaylistID == playlist.id else { return }
                vm.moveItems(from: source, to: destination)
                selection.removeAll()
            },
            onDoubleClick: { item in
                if canRename { beginItemRename(item, in: playlist.id) }
            },
            viewport: vm.session.page(for: playlist.id).viewport,
            row: makeRow
        )
        .overlay {
            if isFiltering && rows.items.isEmpty {
                Text("No results")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.3))
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: rows.ids) { _, itemIDs in
            guard vm.selectedPlaylistID == playlist.id else { return }
            selection.formIntersection(Set(itemIDs))
            // The row being renamed was removed: its field is gone, so end the rename
            // or the shortcuts it turns off stay off.
            if let editingItemID, !itemIDs.contains(editingItemID) { cancelItemRename() }
        }
        .onDrop(of: [.playlistSearchFiles, .fileURL], isTargeted: nil) { providers in
            guard let playlistID = vm.selectedPlaylistID,
                  !vm.isLibraryReadOnly,
                  !isAll,
                  !isHistory else { return false }
            if providers.contains(where: {
                $0.hasItemConformingToTypeIdentifier(UTType.playlistSearchFiles.identifier)
            }) {
                PlaylistSearchDrag.addFiles(from: providers, to: playlistID, playlist: vm)
                return true
            }
            let syncQueue = DispatchQueue(label: "playlist.drop")
            var urls = Array<URL?>(repeating: nil, count: providers.count)
            let group = DispatchGroup()
            for (index, provider) in providers.enumerated() {
                group.enter()
                FileDropURLLoader.load(from: provider) { result in
                    switch result {
                    case .success(let url):
                        syncQueue.sync { urls[index] = url }
                    case .failure(let error):
                        print("[Playlist Drop] Failed to resolve dropped file: \(error.localizedDescription)")
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                let orderedURLs = syncQueue.sync { urls.compactMap { $0 } }
                vm.addDroppedURLs(orderedURLs, to: playlistID)
            }
            return true
        }
    }

    private func removeSelectedItems() {
        vm.removeItems(ids: selection)
        selection.removeAll()
    }

    private func beginRenamingSelectedItem() {
        guard selection.count == 1,
              let itemID = selection.first,
              let playlist = vm.selectedPlaylist,
              let item = playlist.items.first(where: { $0.id == itemID }) else { return }
        beginItemRename(item, in: playlist.id)
    }

    private func beginItemRename(_ item: PlaylistItem, in playlistID: UUID) {
        guard vm.canRenameItems(in: playlistID) else { return }
        if editingItemID != nil { commitItemRename() }
        selection = [item.id]
        editingItemID = item.id
        editingItemPlaylistID = playlistID
        itemEditName = item.displayTitle
    }


    private func commitItemRename() {
        guard let itemID = editingItemID,
              let playlistID = editingItemPlaylistID else { return }
        let newTitle = itemEditName
        cancelItemRename()
        vm.renameItem(id: itemID, in: playlistID, to: newTitle)
    }

    private func cancelItemRename() {
        editingItemID = nil
        editingItemPlaylistID = nil
        itemEditName = ""
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "music.note.list")
                .font(.system(size: 32))
                .foregroundColor(.white.opacity(0.2))
            Text(vm.selectedPlaylistID == nil
                 ? "Select or create a playlist"
                 : vm.isSelectedPlaylistAll
                    ? "No items in playlists"
                    : "Drag files here to add")
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.3))
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        HStack(spacing: 8) {
            Button {
                vm.addFiles()
            } label: {
                Label("", systemImage: "plus.circle")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundColor(.white.opacity(0.7))
            .disabled(
                vm.selectedPlaylistID == nil
                    || vm.isSelectedPlaylistAll
                    || vm.isSelectedPlaylistHistory
                    || vm.isLibraryReadOnly
            )

            if !selection.isEmpty
                && vm.canEditSelectedPlaylist {
                Button(action: removeSelectedItems) {
                    Label("", systemImage: "minus.circle")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundColor(.red.opacity(0.8))
            }

            Spacer()

            // Mapping controls
            MappableButton(action: .playlistPrev, midi: vm.midiViewModel) {
                vm.moveCursorPrevious()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10))
            }

            MappableButton(action: .playlistNext, midi: vm.midiViewModel) {
                vm.moveCursorNext()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10))
            }

            if vm.midiViewModel.isMappingMode {
                ForEach([
                    (MIDIAction.playlistLoadDeck1, 1),
                    (.playlistLoadDeck2, 2),
                    (.playlistLoadDeck3, 3),
                    (.playlistLoadDeck4, 4),
                ], id: \.1) { action, deck in
                    MappableButton(action: action, midi: vm.midiViewModel) {
                        vm.loadCurrentItem(toDeck: deck)
                    } label: {
                        Text("\(deck)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                }
            }

            DarkButton(
                icon: "link",
                isActive: vm.midiViewModel.isMappingMode,
                activeColor: .orange
            ) {
                vm.midiViewModel.toggleMappingMode()
            }
        }
    }
}
