import SwiftUI
import UniformTypeIdentifiers

struct MainContentView: View {
    @StateObject private var playerViewModel = PlayerViewModel()
    @StateObject private var waveformViewModel = WaveformViewModel()
    @StateObject private var syncViewModel = SyncViewModel()
    @StateObject private var midiViewModel = MIDIViewModel(deck: 1)
    @StateObject private var midiHoldState = DeckMIDIHoldState()
    @ObservedObject private var syphonBrowser = SyphonServerBrowser.shared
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

    private var deckPlaybackBindings: some View {
        deckLayout
        .onAppear {
            // Register this deck with playlist system
            PlaylistViewModel.shared.registerDeck(playerViewModel.syphonInstanceNumber, viewModel: playerViewModel)

            midiViewModel.onAction = {
                [weak playerViewModel = playerViewModel, weak syncViewModel = syncViewModel,
                 weak midiHoldState = midiHoldState, weak midiViewModel = midiViewModel] action in
                guard let pvm = playerViewModel, let svm = syncViewModel,
                      let holdState = midiHoldState else { return }
                switch action {
                case .hotCue1, .hotCue2, .hotCue3, .hotCue4,
                     .hotCue5, .hotCue6, .hotCue7, .hotCue8:
                    if let index = action.hotCueIndex {
                        pvm.triggerHotCue(at: index, removing: midiViewModel?.isHotCueShiftHeld == true)
                        // A jump does not change hotCues. Still synchronize the
                        // LED now that this press has resolved its MIDI route.
                        midiViewModel?.updateFeedback(action: action, isOn: pvm.hotCues[index] != nil)
                    }
                case .hotCueShift:
                    break // MIDIViewModel tracks this momentary modifier.
                case .playPause:
                    if pvm.isCueHeld { pvm.cueLockPlay() } else { pvm.togglePlayPause() }
                case .cue: pvm.cuePress()
                case .stop: pvm.stop()
                case .loopToggle:
                    if !pvm.isStillImage { pvm.isLooping.toggle() }
                case .muteToggle:
                    if !pvm.isStillImage { pvm.isMuted.toggle() }
                case .openFile: pvm.openFile()
                case .autoSync:
                    guard DeckAutoSync.canToggle(player: pvm, sync: svm) else { return }
                    DeckAutoSync.toggle(player: pvm, sync: svm)
                case .nudgeSlow:
                    holdState.pressNudge(.nudgeSlow, on: pvm)
                case .jogWheel, .jogRing:
                    break // Handled by onRelativeCCValue
                case .nudgeFast:
                    holdState.pressNudge(.nudgeFast, on: pvm)
                case .playbackRateReset:
                    pvm.setBasePlaybackRate(DeckPlaybackRate.defaultRate)
                case .volume, .playbackRate:
                    break // Handled by onCCValue
                case .playlistNext, .playlistPrev,
                     .playlistLoadDeck1, .playlistLoadDeck2,
                     .playlistLoadDeck3, .playlistLoadDeck4,
                     .masterCrossfade, .masterCrossfadeA, .masterCrossfadeB,
                     .masterOpacity, .masterToggle,
                     .seekBackward, .seekForward:
                    break // Handled by respective controllers
                }
            }
            midiViewModel.onCCValue = { [weak playerViewModel = playerViewModel] action, value in
                guard let pvm = playerViewModel else { return }
                switch action {
                case .volume where !pvm.isStillImage:
                    pvm.volume = value
                case .playbackRate:
                    pvm.setBasePlaybackRate(
                        DeckPlaybackRate.rate(
                            forNormalizedPosition: value,
                            in: AppSettings.shared.playbackRateRange
                        )
                    )
                default:
                    break
                }
            }
            midiViewModel.onRelativeCCValue = {
                [weak playerViewModel = playerViewModel,
                 weak midiHoldState = midiHoldState] action, delta, mode in
                guard action.isRelative, let pvm = playerViewModel,
                      let holdState = midiHoldState else { return }
                holdState.applyJogWheel(
                    action: action,
                    delta: delta,
                    mode: mode,
                    on: pvm
                )
            }
            midiViewModel.onActionRelease = {
                [weak playerViewModel = playerViewModel, weak midiHoldState = midiHoldState] action in
                guard let pvm = playerViewModel, let holdState = midiHoldState else { return }
                if action == .nudgeSlow || action == .nudgeFast {
                    holdState.releaseNudge(action, on: pvm)
                } else if action == .cue {
                    pvm.cueRelease()
                }
            }
            midiViewModel.onFeedbackSyncRequested = {
                [weak midiViewModel = midiViewModel, weak playerViewModel = playerViewModel,
                 weak syncViewModel = syncViewModel] in
                guard let midi = midiViewModel, let player = playerViewModel,
                      let sync = syncViewModel else { return }
                Self.syncMIDIStateFeedback(midi: midi, player: player, sync: sync)
            }
            // Bind MIDI deck to syphon instance number
            midiViewModel.updateDeck(playerViewModel.syphonInstanceNumber)
            syncMIDIStateFeedback()
        }
        .onChange(of: playerViewModel.syphonInstanceNumber) { _, deck in
            midiViewModel.updateDeck(deck)
            PlaylistViewModel.shared.registerDeck(deck, viewModel: playerViewModel)
            syncMIDIStateFeedback()
        }
        .onChange(of: playerViewModel.playbackState) { _, state in
            midiViewModel.updateFeedback(action: .playPause, isOn: state == .playing)
            if state != .playing && syncViewModel.isActive {
                syncViewModel.stopSync()
            }
        }
        .onChange(of: playerViewModel.isLooping) { _, on in
            midiViewModel.updateFeedback(action: .loopToggle, isOn: on)
        }
        .onChange(of: playerViewModel.isCueHeld) { _, on in
            midiViewModel.updateFeedback(action: .cue, isOn: on)
        }
        .onChange(of: playerViewModel.isMuted) { _, on in
            midiViewModel.updateFeedback(action: .muteToggle, isOn: on)
        }
        .onChange(of: syncViewModel.isActive) { _, on in
            midiViewModel.updateFeedback(action: .autoSync, isOn: on)
            if on {
                playerViewModel.beginSyncRateControl()
            } else {
                playerViewModel.endSyncRateControl()
            }
        }
        .onChange(of: playerViewModel.activeNudgeRate) { oldRate, newRate in
            let oldSlow = oldRate.map { $0 < 1.0 } ?? false
            let newSlow = newRate.map { $0 < 1.0 } ?? false
            if oldSlow != newSlow {
                midiViewModel.updateFeedback(action: .nudgeSlow, isOn: newSlow)
            }
            let oldFast = oldRate.map { $0 > 1.0 } ?? false
            let newFast = newRate.map { $0 > 1.0 } ?? false
            if oldFast != newFast {
                midiViewModel.updateFeedback(action: .nudgeFast, isOn: newFast)
            }
        }
        .onChange(of: playerViewModel.basePlaybackRate) { _, _ in
            syncMIDIStateFeedback()
        }
        .onChange(of: playerViewModel.hotCues) { _, hotCues in
            midiViewModel.updateHotCueFeedback(hotCues)
        }
        .onChange(of: isHotCueExpanded) { _, expanded in
            if !expanded { midiViewModel.setLocalHotCueShiftHeld(false) }
        }
    }

    var body: some View {
        deckPlaybackBindings
        .onChange(of: playerViewModel.mediaLoadPreflight.isActive) { _, active in
            if active { isWebVideoImportPresented = false }
        }
        .onDisappear {
            midiViewModel.cancelMapping()
            midiHoldState.cancel(on: playerViewModel)
            midiViewModel.onAction = nil
            midiViewModel.onActionRelease = nil
            midiViewModel.onCCValue = nil
            midiViewModel.onRelativeCCValue = nil
            midiViewModel.onFeedbackSyncRequested = nil
            PlaylistViewModel.shared.unregisterDeck(playerViewModel.syphonInstanceNumber)
            syncViewModel.stopSync()
            playerViewModel.cleanup()
        }
        .onChange(of: playerViewModel.loadedVideoURL) { _, url in
            syncViewModel.stopSync()
            if url == nil {
                resetFileSyncAudio()
            }
        }
        .onChange(of: playerViewModel.browserSyncAudioURL) { _, url in
            // Another video in the routed tab, or the tab is gone.
            syncViewModel.stopSync()
            if let url {
                syncViewModel.prepareAudio(url: url)
            } else if playerViewModel.earlyAudioURL == nil,
                      playerViewModel.fallbackAudioSourceURL == nil {
                syncViewModel.resetPreparedAudio()
            }
        }
        .onChange(of: playerViewModel.isVideoLoaded) { _, loaded in
            if !loaded {
                waveformViewModel.clear()
            }
        }
        .onReceive(AppSettings.shared.$normalizeAudio.dropFirst()) { enabled in
            playerViewModel.setNormalize(enabled)
        }
        .onReceive(AppSettings.shared.$masterTempo.dropFirst()) { enabled in
            playerViewModel.setMasterTempo(enabled)
        }
        .onChange(of: playerViewModel.fallbackAudioSourceURL) { _, url in
            guard let url else {
                resetFileSyncAudio()
                return
            }
            if playerViewModel.earlyAudioURL != nil { return }
            let originalURL = playerViewModel.markerSourceURL ?? url
            waveformViewModel.loadWaveform(from: url, cacheKey: originalURL)
            syncViewModel.prepareAudio(url: url)
        }
        .onChange(of: playerViewModel.earlyAudioURL) { _, url in
            guard let url else {
                resetFileSyncAudio()
                return
            }
            let originalURL = playerViewModel.markerSourceURL ?? url
            waveformViewModel.loadWaveform(from: url, cacheKey: originalURL)
            syncViewModel.prepareAudio(url: url)
        }
        .onAppear {
            waveformViewModel.cachedMarkersCallback = { markers in
                playerViewModel.restoreMarkers(markers)
            }
            waveformViewModel.cachedCueCallback = { cue in
                playerViewModel.restoreCuePoint(cue)
            }
            waveformViewModel.cachedHotCuesCallback = { hotCues in
                playerViewModel.restoreHotCues(hotCues)
            }
            waveformViewModel.cachedPlaybackRangeCallback = { range in
                playerViewModel.restorePlaybackRange(range)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first(where: {
                $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            }) else { return false }

            guard let requestID = playerViewModel.beginPendingLoad() else {
                return true
            }
            FileDropURLLoader.load(from: provider) { result in
                Task { @MainActor in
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

    /// A file's audio went away. A routed web video's stays prepared.
    private func resetFileSyncAudio() {
        guard playerViewModel.browserSyncAudioURL == nil else { return }
        syncViewModel.resetPreparedAudio()
    }

    private func syncMIDIStateFeedback() {
        Self.syncMIDIStateFeedback(
            midi: midiViewModel,
            player: playerViewModel,
            sync: syncViewModel
        )
    }

    private static func syncMIDIStateFeedback(
        midi: MIDIViewModel,
        player: PlayerViewModel,
        sync: SyncViewModel
    ) {
        midi.updateFeedback(
            action: .playPause,
            isOn: player.playbackState == .playing
        )
        midi.updateFeedback(action: .cue, isOn: player.isCueHeld)
        midi.updateFeedback(action: .loopToggle, isOn: player.isLooping)
        midi.updateFeedback(action: .muteToggle, isOn: player.isMuted)
        midi.updateFeedback(action: .autoSync, isOn: sync.isActive)
        midi.updateHotCueFeedback(player.hotCues)
        midi.updateFeedback(
            action: .nudgeSlow,
            isOn: player.activeNudgeRate.map { $0 < 1.0 } ?? false
        )
        midi.updateFeedback(
            action: .nudgeFast,
            isOn: player.activeNudgeRate.map { $0 > 1.0 } ?? false
        )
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
