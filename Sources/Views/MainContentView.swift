import SwiftUI
import UniformTypeIdentifiers

/// The deck window's content. The deck's models and their wiring live in `DeckController`.
struct MainContentView: View {
    @StateObject private var deck = DeckController()

    var body: some View {
        DeckContentView(deck: deck, playerViewModel: deck.player)
            .preferredColorScheme(.dark)
            .ignoresSafeArea()
    }
}

/// The deck's layout. It follows only the player, for the still-image, PDF, preflight and
/// lock notice changes that reshape it; the AppKit views follow their own values.
private struct DeckContentView: View {
    let deck: DeckController
    @ObservedObject var playerViewModel: PlayerViewModel
    private var waveformViewModel: WaveformViewModel { deck.waveform }
    private var syncViewModel: SyncViewModel { deck.sync }
    private var midiViewModel: MIDIViewModel { deck.midi }
    @State private var isWebVideoImportPresented = false
    @State private var webVideoURLText = ""
    /// Disclosure only controls the button row, never hot-cue playback or MIDI.
    @State private var isHotCueExpanded = false
    // Only the small disclosure/row views observe the per-frame reveal state.
    @State private var hotCuePresentation = HotCuePresentation()
    @State private var hotCuePanelHeight: CGFloat?
    @State private var hotCueMinimumHeight: CGFloat = 0

    private var deckLayout: some View {
        GeometryReader { geo in
        let availW = geo.size.width - 20 // padding
        // AppKit window geometry and SwiftUI state arrive on separate passes.
        // Keep the existing panel independent of both during the reveal.
        let availH = hotCuePanelHeight ?? (geo.size.height - 20)
        // Fit 16:9 video within 45% width AND full height, leaving a still image's or PDF's
        // controls (and the rate fader beside them) room to fit.
        let controlsMinW = playerViewModel.isStillImage
            ? max(DeckStillImageControlsView.minimumWidth,
                  DeckControlsRowView.minimumWidth(isPDF: playerViewModel.isPDF)) + 10 + DeckRateFaderView.width
            : 0
        let videoW = max(0, min(availW * 0.45, availH * 16.0 / 9.0, availW - 10 - controlsMinW))
        let videoH = videoW * 9.0 / 16.0

        VStack(spacing: 0) {
        HStack(alignment: .center, spacing: 10) {

            DeckVideoOverlay(player: playerViewModel, midi: midiViewModel)
                .frame(width: videoW, height: videoH)

            // Right panel - expands vertically, video follows
            VStack(alignment: .leading, spacing: 5) {
                DeckTitleRow(
                    player: playerViewModel,
                    isURLImportPresented: isWebVideoImportPresented
                ) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isWebVideoImportPresented.toggle()
                    }
                }
                .frame(height: DeckTitleRowView.height)
                .frame(maxWidth: .infinity)

                // Keep the title/buttons row full-width. The rate fader only
                // occupies space below it so the toolbar positions never move.
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        ZStack {
                            if playerViewModel.mediaLoadPreflight.isActive {
                                MediaLoadPreflightView(preflight: playerViewModel.mediaLoadPreflight)
                            } else if isWebVideoImportPresented {
                                WebVideoImportView(
                                    playerViewModel: playerViewModel,
                                    urlText: $webVideoURLText,
                                    isPresented: $isWebVideoImportPresented
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                                .transition(.asymmetric(
                                    insertion: .move(edge: .trailing).combined(with: .opacity),
                                    removal: .move(edge: .trailing).combined(with: .opacity)
                                ))
                            } else if playerViewModel.isStillImage {
                                DeckStillImageControls(player: playerViewModel)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .transition(.asymmetric(
                                        insertion: .move(edge: .leading).combined(with: .opacity),
                                        removal: .move(edge: .leading).combined(with: .opacity)
                                    ))
                            } else {
                                // The web importer replaces this exact scene so
                                // opening it never pushes the deck controls down.
                                DeckWaveformStrip(
                                    player: playerViewModel,
                                    midi: midiViewModel,
                                    waveform: waveformViewModel
                                )
                                .frame(
                                    minHeight: DeckWaveformStripView.minimumHeight,
                                    maxHeight: DeckWaveformStripView.maximumHeight
                                )
                                .frame(maxHeight: .infinity)
                                .transition(.asymmetric(
                                    insertion: .move(edge: .leading).combined(with: .opacity),
                                    removal: .move(edge: .leading).combined(with: .opacity)
                                ))
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay {
                            if playerViewModel.isMediaChangeBlockedNoticeVisible {
                                MediaChangeBlockedOverlay()
                                    .transition(
                                        .opacity.combined(with: .scale(scale: 0.96))
                                    )
                            }
                        }
                        .clipped()
                        .animation(.easeInOut(duration: 0.22), value: isWebVideoImportPresented)
                        .animation(
                            .easeInOut(duration: 0.16),
                            value: playerViewModel.isMediaChangeBlockedNoticeVisible
                        )

                        if !playerViewModel.isStillImage {
                            // Track overview bar
                            DeckOverviewBar(
                                player: playerViewModel,
                                sync: syncViewModel,
                                waveform: waveformViewModel
                            )
                            .frame(height: DeckOverviewBarView.height)

                            // Time
                            DeckStatusLine(player: playerViewModel, sync: syncViewModel)
                                .frame(height: DeckStatusLineView.height)
                        }

                        DeckControlsRow(
                            player: playerViewModel,
                            midi: midiViewModel,
                            sync: syncViewModel,
                            presentation: hotCuePresentation,
                            isHotCueExpanded: isHotCueExpanded
                        ) {
                            isHotCueExpanded.toggle()
                        }
                        .frame(height: DeckControlsRowView.height)
                    }
                    .frame(maxWidth: .infinity)

                    DeckRateFader(player: playerViewModel, midi: midiViewModel)
                        .frame(width: DeckRateFaderView.width)
                        .frame(maxHeight: .infinity)
                }
                .frame(maxHeight: .infinity)
            }
            .frame(minWidth: 200)
        }
        .frame(height: max(0, availH))

        HotCueRevealView(
            presentation: hotCuePresentation,
            player: playerViewModel,
            midi: midiViewModel,
            labelWidth: videoW,
            isExpanded: isHotCueExpanded
        )
        }
        .padding(10)
        } // GeometryReader
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
        // The Window scene derives its resize limit from this SwiftUI frame.
        // NSWindow.minSize alone is overwritten by .contentMinSize.
        .frame(minWidth: AppDelegate.deckMinWidth,
               minHeight: AppDelegate.deckMinHeight + hotCueMinimumHeight)
        .background(HotCueWindowLayout(
            isExpanded: isHotCueExpanded,
            presentation: hotCuePresentation,
            panelHeight: $hotCuePanelHeight,
            minimumHeight: $hotCueMinimumHeight
        ))
    }

    var body: some View {
        deckLayout
        .onAppear { deck.start() }
        .onDisappear { deck.stop() }
        .onChange(of: isHotCueExpanded) { _, expanded in
            if !expanded { midiViewModel.setLocalHotCueShiftHeld(false) }
        }
        .onChange(of: playerViewModel.mediaLoadPreflight.isActive) { _, active in
            if active { isWebVideoImportPresented = false }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first(where: {
                $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            }) else { return false }

            guard let requestID = playerViewModel.beginPendingLoad() else {
                return true
            }
            FileDropURLLoader.load(from: provider) { [weak playerViewModel] result in
                Task { @MainActor in
                    guard let playerViewModel else { return }
                    switch result {
                    case .success(let url):
                        playerViewModel.loadVideo(url: url, resolving: requestID)
                    case .failure(let error):
                        guard playerViewModel.cancelPendingLoad(requestID) else { return }
                        print("[File Drop] Failed to resolve dropped file: \(error.localizedDescription)")
                    }
                }
            }
            return true
        }
    }
}

private struct MediaChangeBlockedOverlay: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.58)

            HStack(spacing: 9) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text("DECK LOCKED")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                    Text("Pause playback or unlock to change media")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.white.opacity(0.7))
                }
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.black.opacity(0.9))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(Color.orange.opacity(0.7), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Media changes are locked during playback")
    }
}
