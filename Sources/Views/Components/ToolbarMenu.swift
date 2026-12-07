import SwiftUI

/// The deck toolbar's "⋯" menu: software update, other windows, and Settings.
struct DeckToolbarMenu: View {
    let onNewDeck: () -> Void

    @ObservedObject private var updater = AppUpdater.shared
    @State private var isHovering = false

    var body: some View {
        Menu {
            if let version = updater.availableVersion {
                updateItem(version: version)
                Divider()
            }

            Button(action: onNewDeck) {
                Label("New Deck", systemImage: "plus.rectangle")
            }

            Button {
                PlaylistWindowController.shared.showWindow()
            } label: {
                Label("Playlist", systemImage: "list.bullet")
            }

            Button {
                MasterOutputWindowController.shared.showWindow()
            } label: {
                Label("Master Output", systemImage: "tv")
            }

            Button {
                WebBrowserWindowController.shared.showWindow()
            } label: {
                Label("Web Browser", systemImage: "globe")
            }

            Divider()

            Button {
                SettingsWindowController.shared.showWindow()
            } label: {
                Label("Settings…", systemImage: "gearshape")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white.opacity(0.8))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 32, height: 26)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isHovering ? Color.white.opacity(0.12) : Color.white.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
        .overlay(alignment: .topTrailing) {
            if updater.availableVersion != nil {
                Circle()
                    .fill(.red)
                    .frame(width: 7, height: 7)
                    .offset(x: 2, y: -2)
                    .allowsHitTesting(false)
            }
        }
        .onHover { isHovering = $0 }
        .help("More")
        .accessibilityLabel(updater.availableVersion != nil ? "More, update available" : "More")
    }

    /// Mirrors the Settings window's Software Update row.
    @ViewBuilder
    private func updateItem(version: String) -> some View {
        if updater.readyVersion != nil {
            Button {
                updater.restartToUpdate()
            } label: {
                Label("Restart to Update (\(version))", systemImage: "arrow.down.circle")
            }
            Button("Skip This Version") {
                updater.skipPendingUpdate()
            }
        } else if updater.isDownloading {
            // The download installs itself; nothing to do until it finishes.
            Button {} label: {
                Label("Downloading \(version)…", systemImage: "arrow.down.circle")
            }
            .disabled(true)
        } else {
            Button {
                updater.openDownloadPage()
            } label: {
                Label("Download \(version)…", systemImage: "arrow.down.circle")
            }
            // Why it isn't installing itself, e.g. VJDeck is not in Applications.
            if let message = updater.updateMessage {
                Text(message)
            }
        }
    }
}
