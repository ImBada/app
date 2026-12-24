import AppKit
import Combine

/// A tool window that opens from the Open menu and comes back at launch and with a layout, with an
/// input mappings handler that works while it is closed too. `AppDelegate` and `WindowLayouts` go
/// through `all`, so a new one is an entry there.
///
/// Layers and Effects are not here: Layers follows Master Output, and Effects opens on a tab.
@MainActor
final class ToolWindow {
    typealias Controller = ToolWindowController & RestorableWindowController

    let title: String
    /// Where a layout keeps its frame.
    let layoutFrame: WritableKeyPath<WindowLayout, NSRect?>
    /// The mappings handler of the window's model. The model works without the window, from the
    /// first call on.
    let midi: () -> MIDIViewModel?
    private let makeController: () -> Controller
    /// Nil until first used. Its window was then never open, so there is nothing to save.
    private(set) var loaded: Controller?

    private init(_ title: String, layoutFrame: WritableKeyPath<WindowLayout, NSRect?>,
                 midi: @escaping () -> MIDIViewModel?, controller: @escaping () -> Controller) {
        self.title = title
        self.layoutFrame = layoutFrame
        self.midi = midi
        self.makeController = controller
    }

    /// Built on first use.
    var controller: Controller {
        if let loaded { return loaded }
        let controller = makeController()
        loaded = controller
        return controller
    }

    /// In the order they are restored, saved and listed in the Open menu.
    static let all = [
        ToolWindow(BeatClockWindowController.windowTitle, layoutFrame: \.bpmClock, midi: { BeatClockModel.shared.midi }) {
            BeatClockWindowController(model: .shared, showDisplayTiming: {
                SettingsWindowController.shared.showWindow(section: .output)
            })
        },
        ToolWindow(TimecodeWindowController.windowTitle, layoutFrame: \.timecode, midi: { TimecodeModel.shared.midi }) {
            TimecodeWindowController(model: .shared)
        },
        ToolWindow(CueListWindowController.windowTitle, layoutFrame: \.cueList, midi: { CueListModel.shared.midi }) {
            CueListWindowController(model: .shared, presets: .shared)
        },
        ToolWindow(DashboardWindowController.windowTitle, layoutFrame: \.dashboard, midi: { DashboardModel.shared.midi }) {
            DashboardWindowController(model: .shared)
        },
    ]

    /// Those this build has: none before ver2.
    static var available: [ToolWindow] { Ver2Features.isEnabled ? all : [] }
}

@MainActor
extension BeatClockModel {
    static let shared = BeatClockModel(
        master: MasterOutputWindowController.shared.viewModel,
        decks: PlaylistViewModel.shared.$activeDecks.eraseToAnyPublisher(),
        midi: MIDIViewModel(deck: MIDIMappingStore.clockDeck),
        midiClock: .shared
    )
}

@MainActor
extension TimecodeModel {
    static let shared = TimecodeModel(midi: MIDIViewModel(deck: MIDIMappingStore.timecodeDeck))
}

@MainActor
extension CueListModel {
    /// Runs the cues from launch, with the window closed too.
    static let shared = CueListModel(
        library: CueListLibrary(newListSource: TimecodeModel.shared.source),
        timecode: .shared,
        stage: CueStage(master: MasterOutputWindowController.shared.viewModel, effects: .shared),
        midi: MIDIViewModel(deck: MIDIMappingStore.cueListDeck)
    )
}

@MainActor
extension DashboardModel {
    static let shared = DashboardModel(
        store: .shared,
        engine: .shared,
        app: .shared,
        midi: MIDIViewModel(deck: MIDIMappingStore.dashboardDeck)
    )
}
