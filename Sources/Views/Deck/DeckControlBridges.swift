import Combine
import SwiftUI

// Hosts the AppKit deck controls in the SwiftUI deck until the deck itself moves to AppKit.

struct DeckVideoOverlay: NSViewRepresentable {
    let player: PlayerViewModel
    let midi: MIDIViewModel

    func makeNSView(context: Context) -> DeckVideoOverlayView {
        let view = DeckVideoOverlayView(player: player, midi: midi)
        view.makeAudioOutputPicker = { [weak player] dismiss in
            guard let player else { return nil }
            let selection = Binding(get: { player.deckAudioOutput }, set: { player.deckAudioOutput = $0 })
            let controller = NSHostingController(rootView: AudioOutputPopover(selection: selection, dismiss: dismiss))
            controller.sizingOptions = .preferredContentSize
            return controller
        }
        return view
    }

    func updateNSView(_ view: DeckVideoOverlayView, context: Context) {}

    static func dismantleNSView(_ view: DeckVideoOverlayView, coordinator: ()) {
        view.stop()
    }
}

struct DeckTitleRow: NSViewRepresentable {
    let player: PlayerViewModel
    let isURLImportPresented: Bool
    let toggleURLImport: () -> Void

    func makeNSView(context: Context) -> DeckTitleRowView {
        let view = DeckTitleRowView(player: player,
                                    servers: SyphonServerBrowser.shared.$servers.eraseToAnyPublisher(),
                                    updater: .shared)
        view.actions = DeckTitleRowView.Actions(
            toggleURLImport: toggleURLImport,
            showWebBrowser: { [weak player] in
                guard let player else { return }
                DeckWebBrowser.show(for: player)
            },
            showWebBrowserWindow: { WebBrowserWindowController.shared.showWindow() },
            newDeck: { AppDelegate.openNewDeck() },
            showPlaylist: { PlaylistWindowController.shared.showWindow() },
            showMasterOutput: { MasterOutputWindowController.shared.showWindow() },
            showSettings: { SettingsWindowController.shared.showWindow() },
            closeWindow: { [weak view] in view?.window?.close() }
        )
        return view
    }

    func updateNSView(_ view: DeckTitleRowView, context: Context) {
        view.isURLImportPresented = isURLImportPresented
        view.actions.toggleURLImport = toggleURLImport
    }
}

struct DeckControlsRow: NSViewRepresentable {
    let player: PlayerViewModel
    let midi: MIDIViewModel
    let sync: SyncViewModel
    let presentation: HotCuePresentation
    let isHotCueExpanded: Bool
    let toggleHotCues: () -> Void

    func makeNSView(context: Context) -> DeckControlsRowView {
        DeckControlsRowView(player: player, midi: midi, sync: sync,
                            revealProgress: presentation.$revealHeight
                                .map { $0 / HotCueWindowLayout.expandedHeight }
                                .eraseToAnyPublisher())
    }

    func updateNSView(_ view: DeckControlsRowView, context: Context) {
        view.isHotCueExpanded = isHotCueExpanded
        view.onToggleHotCues = toggleHotCues
    }
}

struct DeckRateFader: NSViewRepresentable {
    let player: PlayerViewModel
    let midi: MIDIViewModel

    func makeNSView(context: Context) -> DeckRateFaderView {
        DeckRateFaderView(player: player, midi: midi, settings: .shared)
    }

    func updateNSView(_ view: DeckRateFaderView, context: Context) {}
}

struct DeckStillImageControls: NSViewRepresentable {
    let player: PlayerViewModel

    func makeNSView(context: Context) -> DeckStillImageControlsView {
        DeckStillImageControlsView(player: player)
    }

    func updateNSView(_ view: DeckStillImageControlsView, context: Context) {}
}

/// Brings the Web Browser forward: to the deck's routed tab when it has one, otherwise to a
/// fresh tab. It never routes a tab, so a stray click can't change what is on screen; routing
/// happens in the browser.
@MainActor
enum DeckWebBrowser {
    static func show(for player: PlayerViewModel) {
        let controller = WebBrowserWindowController.shared
        let browser = controller.viewModel
        let wasOpen = controller.isWindowOpen
        controller.showWindow()
        if let tabID = player.browserInputTabID,
           browser.tabs.contains(where: { $0.id == tabID }) {
            browser.selectTab(tabID, fromDeck: true)
            return
        }
        // A window opened just now with only its untouched home-page tab already shows what a
        // new tab would; reuse it instead of loading the same page twice.
        if !wasOpen,
           browser.tabs.count == 1,
           let restoredURL = URL(string: browser.selectedTab.urlText),
           WebBrowserURLResolver.isSamePage(restoredURL, WebBrowserURLResolver.homeURL),
           browser.deckNumbers(for: browser.selectedTab.id).isEmpty {
            browser.requestAddressBarFocus()
            return
        }
        browser.openNewTab(focusAddressBar: true, fromDeck: true)
    }
}

/// The deck's audio output picker: the app's or the system's default, or one of the devices.
struct AudioOutputPopover: View {
    @Binding var selection: DeckAudioOutput
    let dismiss: () -> Void
    @ObservedObject private var audioDevices = AudioDeviceMonitor.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                audioOutputRow("App Default", output: .appDefault)
                audioOutputRow("System Default", output: .systemDefault)

                Divider()
                    .padding(.vertical, 2)

                // The monitor's list, so opening the menu makes no Core Audio call.
                ForEach(AudioDevicePickerOption.deviceOptions(
                    devices: audioDevices.snapshot?.outputDevices,
                    keeping: selection.selection ?? .systemDefault
                )) { option in
                    audioOutputRow(option.title, output: DeckAudioOutput(option.selection))
                }
            }
            .padding(6)
        }
        .frame(minWidth: 190, maxHeight: 260, alignment: .topLeading)
        // Catches devices whose streams appeared after the last list change.
        .onAppear { audioDevices.refresh() }
    }

    private func audioOutputRow(_ title: String, output: DeckAudioOutput) -> some View {
        Button {
            selection = output
            dismiss()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 12)
                    .opacity(selection == output ? 1 : 0)
                Text(title)
                    .font(.system(size: 12))
                    .lineLimit(1)
                Spacer(minLength: 12)
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
