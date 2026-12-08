import AppKit
import SwiftUI

/// Right-hand Web Browser sidebar with the visit history: search, then one section per day,
/// most recent first. It reads history only while it is open.
struct WebBrowserHistorySidebar: View {
    @StateObject private var model = WebBrowserHistoryListModel(store: .shared)
    @ObservedObject var bookmarks: WebBrowserBookmarkStore
    let favicons: WebBrowserFaviconStore
    /// Whether the panel is shown. It stops reading as soon as this turns false, before its
    /// closing animation ends.
    let isShown: Published<Bool>.Publisher
    let onOpen: (WebBrowserHistoryEntry, _ inNewTab: Bool) -> Void
    let onClose: () -> Void

    @State private var pendingClear: WebBrowserHistoryClearRange?

    var body: some View {
        VStack(spacing: 0) {
            header
            HistorySearchField(model: model)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            Divider().overlay(Color.white.opacity(0.06))
            content
            if !model.days.isEmpty {
                footer
            }
        }
        .frame(width: 276)
        .background(WebBrowserSidebarPalette.background)
        .onAppear {
            if !model.hasLoaded { model.reload() }
        }
        .onReceive(isShown) { model.isPanelShown = $0 }
        .background(WindowVisibilityReader { model.isWindowVisible = $0 })
        .confirmationDialog(
            pendingClear.map(Self.clearQuestion) ?? "",
            isPresented: Binding(
                get: { pendingClear != nil },
                set: { if !$0 { pendingClear = nil } }
            ),
            presenting: pendingClear
        ) { range in
            Button("Clear History", role: .destructive) { model.clear(range) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This can't be undone.")
        }
    }

    private static func clearQuestion(_ range: WebBrowserHistoryClearRange) -> String {
        switch range {
        case .lastHour: return "Clear history from the last hour?"
        case .today: return "Clear today's history?"
        case .all: return "Clear all history?"
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            Text("History")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
            Spacer()
            Menu {
                Button("Clear Last Hour…") { pendingClear = .lastHour }
                Button("Clear Today…") { pendingClear = .today }
                Button("Clear All History…") { pendingClear = .all }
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
            .help("Clear History")

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.white.opacity(0.6))
                    .frame(width: 20, height: 20)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Hide History (⌘Y)")
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    // MARK: List

    @ViewBuilder
    private var content: some View {
        if !model.hasLoaded {
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.days.isEmpty && !model.showsOlderDaysLoader {
            if model.isAwaitingResults {
                // Typed text not read yet: its matches are unknown.
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.isSearching {
                emptyMessage(icon: "magnifyingglass", title: nil, text: "No history matches “\(model.searchText)”")
            } else {
                emptyMessage(icon: "clock", title: "No History", text: "Pages you visit in the Web Browser appear here.")
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1, pinnedViews: [.sectionHeaders]) {
                    ForEach(model.days) { day in
                        Section {
                            ForEach(day.entries) { entry in
                                WebBrowserHistoryRow(
                                    entry: entry,
                                    favicons: favicons,
                                    isBookmarked: bookmarks.isBookmarked(entry.url),
                                    onOpen: { onOpen(entry, $0) },
                                    onBookmark: { bookmarks.addBookmark(title: entry.displayTitle, url: entry.url) },
                                    onDelete: { model.delete(entry) },
                                    onDeleteSite: { model.deleteSite(of: entry) }
                                )
                                .padding(.horizontal, 6)
                            }
                        } header: {
                            dayHeader(day)
                        }
                    }
                    if model.showsOlderDaysLoader {
                        olderDaysLoader
                    }
                }
                .padding(.bottom, 6)
            }
        }
    }

    private func dayHeader(_ day: WebBrowserHistoryDay) -> some View {
        Text(model.title(for: day.day))
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(.white.opacity(0.55))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 13)
            .padding(.top, 8)
            .padding(.bottom, 4)
            .background(WebBrowserSidebarPalette.background)
    }

    /// Shown at the end of the list while older days can still be read. The model reads further
    /// back while it is in view.
    private var olderDaysLoader: some View {
        ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .onAppear { model.isEndVisible = true }
            .onDisappear { model.isEndVisible = false }
    }

    private func emptyMessage(icon: String, title: String?, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: title == nil ? 18 : 26, weight: .light))
                .foregroundColor(.white.opacity(0.3))
            if let title {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.75))
            }
            Text(text)
                .font(.system(size: title == nil ? 11 : 10))
                .foregroundColor(.white.opacity(title == nil ? 0.5 : 0.45))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        Text("⌘-click opens in a new tab")
            .font(.system(size: 9))
            .foregroundColor(.white.opacity(0.3))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
    }
}

/// Owns the typed text, so a keystroke redraws only the field; the model is told, not observed.
private struct HistorySearchField: View {
    let model: WebBrowserHistoryListModel
    @State private var text = ""

    var body: some View {
        WebBrowserSidebarSearchField(placeholder: "Search history", text: $text)
            .onChange(of: text) { _, text in model.query = text }
    }
}

/// Reports whether the window holding it can be seen: not minimized, nor fully covered.
private struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ReaderView {
        ReaderView(onChange: onChange)
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: (Bool) -> Void
        private var observer: NSObjectProtocol?

        init(onChange: @escaping (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            }
            report()
        }

        private func report() {
            guard let window else { return }
            onChange(window.occlusionState.contains(.visible))
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}

// MARK: - Row

private struct WebBrowserHistoryRow: View {
    let entry: WebBrowserHistoryEntry
    let favicons: WebBrowserFaviconStore
    let isBookmarked: Bool
    let onOpen: (_ inNewTab: Bool) -> Void
    let onBookmark: () -> Void
    let onDelete: () -> Void
    let onDeleteSite: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 9) {
            WebBrowserFaviconView(
                store: favicons, url: entry.url, fallbackTitle: entry.displayTitle, size: 16, allowsDownload: false
            )
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.displayTitle)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
                    .lineLimit(1)
                Text(entry.displayHost)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.42))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isHovering {
                HStack(spacing: 2) {
                    rowAction("plus.square.on.square", help: "Open in New Tab") { onOpen(true) }
                    rowAction("trash", help: "Delete") { onDelete() }
                }
                .transition(.opacity)
            } else {
                Text(entry.lastVisitTime.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundColor(.white.opacity(0.4))
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovering ? WebBrowserSidebarPalette.hover : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture {
            onOpen(NSEvent.modifierFlags.contains(.command))
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen(false) }
        .help(entry.url.absoluteString)
        .contextMenu {
            Button("Open") { onOpen(false) }
            Button("Open in New Tab") { onOpen(true) }
            Divider()
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.url.absoluteString, forType: .string)
            }
            Button(isBookmarked ? "Bookmarked" : "Add to Bookmarks", action: onBookmark)
                .disabled(isBookmarked)
            Divider()
            Button("Delete", role: .destructive) { onDelete() }
            Button("Delete All from “\(entry.displayHost)”", role: .destructive) { onDeleteSite() }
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
