import SwiftUI

/// General → Software Update: a version found, automatic updates on or off, and the channel.
struct SettingsUpdateSection: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { updater.updatesAutomatically }, set: { updater.setUpdatesAutomatically($0) })) {
                Text("Automatic Updates")
                Text("Download new versions and install them when you quit VJDeck")
            }
            Picker(selection: Binding(get: { updater.channel }, set: { updater.setChannel($0) })) {
                ForEach(UpdateChannel.allCases) { channel in
                    Text(channel.title).tag(channel)
                }
            } label: {
                Text("Channel")
                Text("Beta gets the newest version, beta or stable")
            }
            .disabled(updater.isBetaBuild)
        } header: {
            Text("Software Update")
        } footer: {
            Text(channelNote)
        }
        // Below the settings: changing one checks again, and the row leaving and coming back must not move them.
        if let version = updater.availableVersion {
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        if updater.readyVersion != nil {
                            Button("Restart to Update") {
                                updater.restartToUpdate()
                            }
                            .buttonStyle(.borderedProminent)
                        } else if updater.isDownloading {
                            // The download installs itself; the release page is only for manual installs.
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button("Download") {
                                updater.openDownloadPage()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                } label: {
                    Text("VJDeck \(version)")
                    Text(
                        updater.readyVersion != nil
                            ? "Downloaded. Installs when you quit VJDeck."
                            : updater.isDownloading ? "Downloading update…"
                            : updater.updateMessage ?? "A new version is available."
                    )
                }
            }
        }
    }

    private var channelNote: String {
        updater.isBetaBuild
            ? "You can't switch to Stable until a stable version is installed."
            : "Once a beta is installed, you can't switch back to Stable until a stable version is installed."
    }
}
