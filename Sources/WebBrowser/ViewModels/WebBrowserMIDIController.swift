import Combine
import Foundation

/// Drives the Web Browser playback bar from MIDI, OSC and keyboard mappings, which live in the
/// browser's own store (`MIDIMappingStore.browser`). Like the bar, every action applies to the
/// selected tab, and it is ignored where the bar's control would be disabled.
@MainActor
final class WebBrowserMIDIController {
    static let seekStep: Double = 5

    let midi: MIDIViewModel
    /// False while the browser window is closed: its tabs have no page to control.
    var isEnabled: () -> Bool = { true }

    private let viewModel: WebBrowserViewModel
    private let settings = AppSettings.shared
    /// Held inputs finish on the tab they started on, so selecting another tab mid-hold cannot
    /// leave the first one cueing or nudged.
    private var cueTab: WebBrowserTab?
    private var heldNudges: [(action: MIDIAction, tab: WebBrowserTab)] = []

    private struct FeedbackState: Equatable {
        var isPlaying = false
        var isCueHeld = false
        var isLooping = false
        var isMuted = false
        var isSlow = false
        var isFast = false
    }

    private var lastFeedback: FeedbackState?
    private var selectedTabCancellable: AnyCancellable?
    private var tabStateCancellable: AnyCancellable?
    private var holdsEndCancellable: AnyCancellable?

    init(viewModel: WebBrowserViewModel, midi: MIDIViewModel) {
        self.viewModel = viewModel
        self.midi = midi

        midi.onAction = { [weak self] action in self?.handlePress(action) }
        midi.onActionRelease = { [weak self] action in self?.handleRelease(action) }
        midi.onCCValue = { [weak self] action, value in self?.handleValue(action, value: Double(value)) }
        midi.onFeedbackSyncRequested = { [weak self] in self?.sendFeedback(force: true) }
        // Mapped keys stay with the rest of the app while the browser cannot act on them.
        midi.isInputActive = { [weak self] in self?.isEnabled() ?? false }
        midi.onValueRequested = { [weak self] action, _ in self?.value(of: action) }
        midi.onSwitchHeld = { [weak self] in self?.setSwitch($0, to: $1) ?? false }
        AppControls.shared.add(midi)

        // What a Dashboard button holds goes back on the tab it was pressed for, before another is
        // selected; a closed one is not there any more.
        holdsEndCancellable = viewModel.$selectedTabID
            .dropFirst()
            .sink { [weak viewModel, weak midi] id in
                guard let viewModel, let midi, id != viewModel.selectedTabID else { return }
                midi.holdsEnd.send(viewModel.tabs.contains { $0.id == viewModel.selectedTabID })
            }
        // @Published publishes before the value changes, so read the selection on the next turn.
        selectedTabCancellable = viewModel.$selectedTabID
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.observeSelectedTab() }
    }

    // MARK: - Actions

    func handlePress(_ action: MIDIAction) {
        guard isEnabled() else { return }
        // A window restored at launch has no page yet: a mapped input loads it (the press itself
        // finds no video to act on).
        viewModel.startDeferredPageLoad()
        let tab = viewModel.selectedTab
        let hasVideo = tab.detectedMedia?.sourceMode == .video

        switch action {
        case .playPause:
            if hasVideo { tab.togglePlayPause() }
        case .cue:
            tab.cuePress()
            if tab.isCueHeld { cueTab = tab }
        case .loopToggle:
            if tab.detectedMedia?.isSeekable == true { tab.toggleLoop() }
        case .seekBackward:
            tab.seekBy(-Self.seekStep)
        case .seekForward:
            tab.seekBy(Self.seekStep)
        case .nudgeSlow, .nudgeFast:
            guard hasVideo else { return }
            heldNudges.removeAll { $0.action == action }
            heldNudges.append((action, tab))
            tab.beginSpeedNudge(nudgeRate(for: action))
        case .playbackRateReset:
            if hasVideo { tab.resetPlaybackRate() }
        case .muteToggle:
            tab.toggleMute()
        default:
            break
        }
    }

    func handleRelease(_ action: MIDIAction) {
        switch action {
        case .cue:
            cueTab?.cueRelease()
            cueTab = nil
        case .nudgeSlow, .nudgeFast:
            guard let index = heldNudges.firstIndex(where: { $0.action == action }) else { return }
            let released = heldNudges.remove(at: index)
            // The other nudge, still held on the same tab, takes over again (unless another tab
            // was selected meanwhile, which already ended the nudge).
            if released.tab === viewModel.selectedTab,
               let other = heldNudges.last(where: { $0.tab === released.tab }) {
                released.tab.beginSpeedNudge(nudgeRate(for: other.action))
            } else {
                released.tab.endSpeedNudge()
            }
        default:
            break
        }
    }

    func handleValue(_ action: MIDIAction, value: Double) {
        guard isEnabled() else { return }
        viewModel.startDeferredPageLoad()
        let tab = viewModel.selectedTab
        switch action {
        case .playbackRate:
            guard tab.detectedMedia?.sourceMode == .video else { return }
            tab.setPlaybackRate(WebBrowserTab.snappedRate(forNormalizedFader: value))
        case .volume:
            tab.setVolume(value)
        default:
            break
        }
    }

    /// Where a fader of the bar stands, 0–1, or whether something is on, 1 or 0. Nil where the bar's
    /// control would be disabled.
    func value(of action: MIDIAction) -> Float? {
        let tab = viewModel.selectedTab
        let hasVideo = tab.detectedMedia?.sourceMode == .video
        switch action {
        case .volume: return Float(tab.volume)
        case .playbackRate: return hasVideo ? Float(WebBrowserTab.normalizedFader(forRate: tab.playbackRate)) : nil
        case .playPause: return hasVideo ? (tab.detectedMedia?.isPlaying == true && !tab.isCuePreviewing ? 1 : 0) : nil
        case .loopToggle: return tab.detectedMedia?.isSeekable == true ? (tab.isLooping ? 1 : 0) : nil
        case .muteToggle: return tab.isPageMuted || tab.volume <= 0.001 ? 1 : 0
        case .cue: return tab.isCueHeld ? 1 : 0
        case .nudgeSlow: return tab.activeNudgeRate.map { $0 < 1 } == true ? 1 : 0
        case .nudgeFast: return tab.activeNudgeRate.map { $0 > 1 } == true ? 1 : 0
        default: return nil
        }
    }

    /// For a button that holds it: the page tells some time later that it plays or not.
    private func setSwitch(_ action: MIDIAction, to isOn: Bool) -> Bool {
        guard isEnabled() else { return false }
        let tab = viewModel.selectedTab
        switch action {
        case .playPause where tab.detectedMedia?.sourceMode == .video: tab.setPlaying(isOn)
        // Unmuted at volume 0 it would still be silent: a press brings the volume back.
        case .muteToggle where isOn || tab.volume > 0.001: tab.setMuted(isOn)
        default: return false
        }
        return true
    }

    /// Ends every hold, e.g. when the window closes and no release can reach its tab.
    func releaseHeldInputs() {
        cueTab?.cueRelease()
        cueTab = nil
        var endedTabs = Set<ObjectIdentifier>()
        for (_, tab) in heldNudges where endedTabs.insert(ObjectIdentifier(tab)).inserted {
            tab.endSpeedNudge()
        }
        heldNudges.removeAll()
    }

    private func nudgeRate(for action: MIDIAction) -> Double {
        Double(action == .nudgeSlow ? settings.slowRate : settings.fastRate)
    }

    // MARK: - LED Feedback

    private func observeSelectedTab() {
        let tab = viewModel.selectedTab
        tabStateCancellable = tab.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak tab] _ in
                guard let self, let tab, tab === self.viewModel.selectedTab else { return }
                self.sendFeedback(force: false)
                self.midi.valueChanges.send()
            }
        sendFeedback(force: true)
    }

    /// The tab publishes playback telemetry several times a second; only state changes reach the
    /// controller's LEDs.
    private func sendFeedback(force: Bool) {
        let tab = viewModel.selectedTab
        let state = FeedbackState(
            isPlaying: tab.detectedMedia?.isPlaying == true,
            isCueHeld: tab.isCueHeld,
            isLooping: tab.isLooping,
            isMuted: tab.isPageMuted || tab.volume <= 0.001,
            isSlow: tab.activeNudgeRate.map { $0 < 1 } ?? false,
            isFast: tab.activeNudgeRate.map { $0 > 1 } ?? false
        )
        guard force || state != lastFeedback else { return }
        lastFeedback = state
        midi.updateFeedback(action: .playPause, isOn: state.isPlaying)
        midi.updateFeedback(action: .cue, isOn: state.isCueHeld)
        midi.updateFeedback(action: .loopToggle, isOn: state.isLooping)
        midi.updateFeedback(action: .muteToggle, isOn: state.isMuted)
        midi.updateFeedback(action: .nudgeSlow, isOn: state.isSlow)
        midi.updateFeedback(action: .nudgeFast, isOn: state.isFast)
    }
}
