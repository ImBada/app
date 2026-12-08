import AppKit
import SwiftUI

// MARK: - Palette

/// Shared by the bookmark and history sidebars.
enum WebBrowserSidebarPalette {
    static let background = WebBrowserChromePalette.background
    static let card = Color.white.opacity(0.05)
    static let field = Color.white.opacity(0.07)
    static let stroke = Color.white.opacity(0.09)
    static let hover = Color.white.opacity(0.07)
    static let current = Color.cyan.opacity(0.12)
    static let saved = Color(red: 1.0, green: 0.8, blue: 0.25)
}

// MARK: - Sidebar

/// Right-hand Web Browser sidebar: the page being viewed (with a one-click bookmark button),
/// search, and the user-ordered bookmark list with inline editing.
struct WebBrowserBookmarksSidebar: View {
    @ObservedObject var store: WebBrowserBookmarkStore
    let favicons: WebBrowserFaviconStore
    let currentPage: WebBrowserBookmarkablePage?
    let onOpen: (WebBrowserBookmark, _ inNewTab: Bool) -> Void
    let onAddCurrentPage: () -> WebBrowserBookmark?
    let onClose: () -> Void

    @State private var query = ""
    @State private var editingID: UUID?
    @State private var highlightedID: UUID?

    private var currentBookmark: WebBrowserBookmark? {
        store.bookmark(matching: currentPage?.url)
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var visibleBookmarks: [WebBrowserBookmark] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return store.bookmarks }
        return store.bookmarks.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(needle)
                || $0.urlString.localizedCaseInsensitiveContains(needle)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            currentPageCard
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            if !store.bookmarks.isEmpty {
                searchField
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
            }
            Divider().overlay(Color.white.opacity(0.06))
            content
            if store.bookmarks.count > 1 && !isSearching {
                footer
            }
        }
        .frame(width: 276)
        .background(WebBrowserSidebarPalette.background)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            Text("Bookmarks")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
            if !store.bookmarks.isEmpty {
                Text("\(store.bookmarks.count)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundColor(.white.opacity(0.5))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.08), in: Capsule())
            }
            Spacer()
            Menu {
                Button("Restore Default Sites") { store.restoreDefaultSites() }
                    .disabled(store.hasAllDefaultSites)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.6))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.white.opacity(0.6))
                    .frame(width: 20, height: 20)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Hide Bookmarks (⌥⌘B)")
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    // MARK: Current Page

    @ViewBuilder
    private var currentPageCard: some View {
        if let page = currentPage {
            let saved = currentBookmark
            HStack(spacing: 9) {
                WebBrowserFaviconView(store: favicons, url: page.url, fallbackTitle: page.title, size: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(saved?.displayTitle ?? page.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1)
                    Text(WebBrowserBookmark.displayHost(for: page.url) ?? page.url.absoluteString)
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.45))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let saved {
                    Button {
                        reveal(saved.id, edit: true)
                    } label: {
                        Label("Saved", systemImage: "star.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(WebBrowserSidebarPalette.saved)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(WebBrowserSidebarPalette.saved.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .help("Edit this bookmark")
                } else {
                    Button {
                        if let added = onAddCurrentPage() {
                            reveal(added.id, edit: false)
                        }
                    } label: {
                        Label("Add", systemImage: "plus")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.cyan)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(Color.cyan.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .help("Bookmark This Page (⌘D)")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(WebBrowserSidebarPalette.card, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(WebBrowserSidebarPalette.stroke, lineWidth: 1))
        }
    }

    // MARK: Search

    private var searchField: some View {
        WebBrowserSidebarSearchField(placeholder: "Search bookmarks", text: $query)
    }

    // MARK: List

    @ViewBuilder
    private var content: some View {
        if store.bookmarks.isEmpty {
            emptyState
        } else if visibleBookmarks.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18, weight: .light))
                    .foregroundColor(.white.opacity(0.3))
                Text("No bookmarks match “\(query)”")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.5))
                    .multilineTextAlignment(.center)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let currentID = currentBookmark?.id
            ScrollViewReader { proxy in
                List {
                    ForEach(visibleBookmarks) { bookmark in
                        WebBrowserBookmarkRow(
                            bookmark: bookmark,
                            favicons: favicons,
                            isCurrentPage: bookmark.id == currentID,
                            isHighlighted: bookmark.id == highlightedID,
                            isEditing: Binding(
                                get: { editingID == bookmark.id },
                                set: { editingID = $0 ? bookmark.id : nil }
                            ),
                            onOpen: { onOpen(bookmark, $0) },
                            onSave: { store.updateBookmark(bookmark.id, title: $0, address: $1) },
                            onDelete: { store.removeBookmark(bookmark.id) }
                        )
                        .id(bookmark.id)
                        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                    .onMove(perform: moveAction)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 1)
                .onChange(of: highlightedID) { _, id in
                    guard let id else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "bookmark")
                .font(.system(size: 26, weight: .light))
                .foregroundColor(.white.opacity(0.3))
            Text("No Bookmarks")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.75))
            Text("Save the page you're viewing with ⌘D or the ☆ in the address bar.")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.45))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Add Default Video Sites") { store.restoreDefaultSites() }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.cyan)
                .padding(.top, 2)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        Text("Drag to reorder · ⌘-click opens in a new tab")
            .font(.system(size: 9))
            .foregroundColor(.white.opacity(0.3))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
    }

    /// Reordering is only meaningful on the full, unfiltered list.
    private var moveAction: ((IndexSet, Int) -> Void)? {
        guard !isSearching else { return nil }
        return { source, destination in
            store.moveBookmarks(fromOffsets: source, toOffset: destination)
        }
    }

    /// Scrolls to and briefly highlights a bookmark, optionally opening it for editing.
    private func reveal(_ id: UUID, edit: Bool) {
        query = ""
        highlightedID = id
        if edit { editingID = id }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            if highlightedID == id { highlightedID = nil }
        }
    }
}

// MARK: - Row

private struct WebBrowserBookmarkRow: View {
    let bookmark: WebBrowserBookmark
    let favicons: WebBrowserFaviconStore
    let isCurrentPage: Bool
    let isHighlighted: Bool
    @Binding var isEditing: Bool
    let onOpen: (_ inNewTab: Bool) -> Void
    let onSave: (_ title: String, _ address: String) -> WebBrowserBookmarkStore.UpdateResult
    let onDelete: () -> Void

    @State private var isHovering = false

    var body: some View {
        Group {
            if isEditing {
                WebBrowserBookmarkEditForm(
                    bookmark: bookmark,
                    favicons: favicons,
                    onSave: { title, address in
                        let result = onSave(title, address)
                        if result == .saved || result == .missing {
                            isEditing = false
                        }
                        return result
                    },
                    onCancel: { isEditing = false }
                )
            } else {
                displayRow
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(rowFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isHighlighted ? Color.cyan.opacity(0.6) : Color.clear, lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.15), value: isHighlighted)
    }

    private var rowFill: Color {
        if isEditing { return Color.white.opacity(0.06) }
        if isCurrentPage { return WebBrowserSidebarPalette.current }
        return isHovering ? WebBrowserSidebarPalette.hover : Color.clear
    }

    private var displayRow: some View {
        HStack(spacing: 9) {
            WebBrowserFaviconView(store: favicons, url: bookmark.url, fallbackTitle: bookmark.displayTitle, size: 16)
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))

            VStack(alignment: .leading, spacing: 1) {
                Text(bookmark.displayTitle)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(isCurrentPage ? .cyan : .white.opacity(0.9))
                    .lineLimit(1)
                Text(bookmark.displayHost)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.42))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isHovering {
                HStack(spacing: 2) {
                    rowAction("plus.square.on.square", help: "Open in New Tab") { onOpen(true) }
                    rowAction("pencil", help: "Edit") { isEditing = true }
                    rowAction("trash", help: "Delete") { onDelete() }
                }
                .transition(.opacity)
            } else if isCurrentPage {
                Circle()
                    .fill(Color.cyan)
                    .frame(width: 5, height: 5)
                    .help("Open in the current tab")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture {
            onOpen(NSEvent.modifierFlags.contains(.command))
        }
        .help(bookmark.urlString)
        .contextMenu {
            Button("Open") { onOpen(false) }
            Button("Open in New Tab") { onOpen(true) }
            Divider()
            Button("Edit…") { isEditing = true }
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(bookmark.urlString, forType: .string)
            }
            Divider()
            Button("Delete", role: .destructive) { onDelete() }
        }
    }

    private func rowAction(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.white.opacity(0.7))
                .frame(width: 20, height: 20)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Inline Edit Form

private struct WebBrowserBookmarkEditForm: View {
    let bookmark: WebBrowserBookmark
    let favicons: WebBrowserFaviconStore
    let onSave: (_ title: String, _ address: String) -> WebBrowserBookmarkStore.UpdateResult
    let onCancel: () -> Void

    @State private var title = ""
    @State private var address = ""
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    private enum Field { case title, address }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                WebBrowserFaviconView(store: favicons, url: bookmark.url, fallbackTitle: bookmark.displayTitle, size: 16)
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                BookmarkTextField(placeholder: "Name", text: $title)
                    .focused($focusedField, equals: .title)
                    .onSubmit(save)
            }
            BookmarkTextField(placeholder: "Address", text: $address, isInvalid: errorMessage != nil)
                .focused($focusedField, equals: .address)
                .onSubmit(save)
                .onChange(of: address) { _, _ in errorMessage = nil }
            HStack(spacing: 6) {
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 9.5))
                        .foregroundColor(.red.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(BookmarkFormButtonStyle(prominent: false))
                Button("Save", action: save)
                    .buttonStyle(BookmarkFormButtonStyle(prominent: true))
            }
        }
        .padding(8)
        .onExitCommand(perform: onCancel)
        .onAppear {
            title = bookmark.title
            address = bookmark.urlString
            focusedField = .title
        }
    }

    private func save() {
        if let message = onSave(title, address).errorMessage {
            errorMessage = message
            focusedField = .address
        }
    }
}

// MARK: - Address Bar Star Popover

/// Popover shown from the address bar star (and ⌘D) right after a page is bookmarked, or to
/// edit/remove the page's existing bookmark. Edits are applied when the popover closes.
struct WebBrowserBookmarkEditorPopover: View {
    @ObservedObject var store: WebBrowserBookmarkStore
    let favicons: WebBrowserFaviconStore
    let bookmarkID: UUID
    let isNew: Bool
    let onDismiss: () -> Void

    @State private var title = ""
    @State private var address = ""
    @State private var errorMessage: String?
    @State private var isRemoved = false
    @FocusState private var titleFocused: Bool

    private var bookmark: WebBrowserBookmark? {
        store.bookmarks.first { $0.id == bookmarkID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "star.fill")
                    .font(.system(size: 11))
                    .foregroundColor(WebBrowserSidebarPalette.saved)
                Text(isNew ? "Bookmark Added" : "Edit Bookmark")
                    .font(.system(size: 12, weight: .semibold))
            }

            HStack(spacing: 8) {
                WebBrowserFaviconView(store: favicons, url: bookmark?.url, fallbackTitle: title, size: 18)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                BookmarkTextField(placeholder: "Name", text: $title)
                    .focused($titleFocused)
                    .onSubmit(done)
            }

            BookmarkTextField(placeholder: "Address", text: $address, isInvalid: errorMessage != nil)
                .onSubmit(done)
                .onChange(of: address) { _, _ in errorMessage = nil }

            HStack(spacing: 6) {
                Button("Remove") {
                    isRemoved = true
                    store.removeBookmark(bookmarkID)
                    onDismiss()
                }
                .buttonStyle(BookmarkFormButtonStyle(prominent: false, destructive: true))
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 9.5))
                        .foregroundColor(.red.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("Done", action: done)
                    .buttonStyle(BookmarkFormButtonStyle(prominent: true))
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            title = bookmark?.title ?? ""
            address = bookmark?.urlString ?? ""
            titleFocused = true
        }
        .onDisappear {
            // Clicking outside closes the popover; keep what was typed if it is valid.
            if !isRemoved, bookmark != nil {
                store.updateBookmark(bookmarkID, title: title, address: address)
            }
        }
    }

    private func done() {
        if let message = store.updateBookmark(bookmarkID, title: title, address: address).errorMessage {
            errorMessage = message
            return
        }
        onDismiss()
    }
}

// MARK: - Shared Pieces

/// Site icon, or a colored monogram until (or unless) the icon loads.
struct WebBrowserFaviconView: View {
    let store: WebBrowserFaviconStore
    let url: URL?
    let fallbackTitle: String
    let size: CGFloat
    /// False where a site should not be contacted just because it is listed (history): only a
    /// cached icon, or one a page reported this session, is shown.
    let allowsDownload: Bool
    private let key: String?
    /// Bumped when this site's icon arrives. Other sites' icons do not redraw this view.
    @State private var iconRevision = 0

    init(store: WebBrowserFaviconStore, url: URL?, fallbackTitle: String, size: CGFloat = 16, allowsDownload: Bool = true) {
        self.store = store
        self.url = url
        self.fallbackTitle = fallbackTitle
        self.size = size
        self.allowsDownload = allowsDownload
        key = WebBrowserFaviconStore.key(for: url)
    }

    var body: some View {
        let _ = iconRevision
        Group {
            if let image = store.icon(for: url) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                monogram
            }
        }
        .frame(width: size, height: size)
        .task(id: key) {
            store.loadIcon(for: url, allowsDownload: allowsDownload)
        }
        .onReceive(store.iconChanges) { changed in
            if changed == key { iconRevision &+= 1 }
        }
    }

    private var monogramSource: String {
        WebBrowserBookmark.displayHost(for: url) ?? fallbackTitle
    }

    private var monogram: some View {
        let letter = monogramSource.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? "•"
        return RoundedRectangle(cornerRadius: size * 0.28)
            .fill(Self.color(for: monogramSource))
            .overlay(
                Text(letter)
                    .font(.system(size: size * 0.58, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.95))
            )
    }

    /// Stable per-site hue (String.hashValue is randomized per launch).
    private static func color(for text: String) -> Color {
        var hash: UInt32 = 5381
        for scalar in text.lowercased().unicodeScalars {
            hash = (hash &<< 5) &+ hash &+ scalar.value
        }
        return Color(hue: Double(hash % 360) / 360.0, saturation: 0.5, brightness: 0.62)
    }
}

/// The search field at the top of the bookmark and history sidebars. Escape clears it.
struct WebBrowserSidebarSearchField: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.white.opacity(0.4))
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.9))
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.35))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(WebBrowserSidebarPalette.field, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(WebBrowserSidebarPalette.stroke, lineWidth: 1))
    }
}

private struct BookmarkTextField: View {
    let placeholder: String
    @Binding var text: String
    var isInvalid = false

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 11))
            .foregroundColor(.white.opacity(0.92))
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(WebBrowserSidebarPalette.field, in: RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(isInvalid ? Color.red.opacity(0.7) : WebBrowserSidebarPalette.stroke, lineWidth: 1)
            )
    }
}

private struct BookmarkFormButtonStyle: ButtonStyle {
    var prominent: Bool
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(foreground)
            .padding(.horizontal, 10)
            .frame(height: 22)
            .background(background.opacity(configuration.isPressed ? 0.6 : 1), in: RoundedRectangle(cornerRadius: 5))
    }

    private var foreground: Color {
        if destructive { return .red.opacity(0.9) }
        return prominent ? .black.opacity(0.85) : .white.opacity(0.8)
    }

    private var background: Color {
        if prominent { return .cyan }
        return Color.white.opacity(destructive ? 0.06 : 0.09)
    }
}
