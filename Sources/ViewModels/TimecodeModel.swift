import Combine
import Foundation
import QuartzCore

/// The timecode's main-thread side: its source and frame rate, saved for the next launch, and the
/// Timecode window's buttons, which can be mapped and work with the window closed too. Generated
/// starts paused at 00:00:00:00 at every launch.
@MainActor
final class TimecodeModel {
    nonisolated static let sourceKey = "timecodeSource"
    nonisolated static let rateKey = "timecodeFPS"

    @Published private(set) var source: TimecodeSource
    @Published private(set) var rate: TimecodeRate
    /// Whether Generated runs, also while Time of Day shows.
    @Published private(set) var isRunning = false
    /// Around each change to how the time goes, for what is timed by it (`CueListModel`).
    enum Event: Equatable {
        /// It is about to change, as of this time (`CACurrentMediaTime` seconds).
        case willChange(at: CFTimeInterval)
        /// It started or was paused where it was.
        case startedOrPaused
        /// It is somewhere else now.
        case jumped
    }
    let events = PassthroughSubject<Event, Never>()
    let clock: TimecodeClock
    let midi: MIDIViewModel?
    private let defaults: UserDefaults
    private let now: () -> CFTimeInterval
    private var subscriptions: Set<AnyCancellable> = []

    init(clock: TimecodeClock = .shared, midi: MIDIViewModel?, defaults: UserDefaults = .standard,
         now: @escaping () -> CFTimeInterval = { CACurrentMediaTime() }) {
        self.clock = clock
        self.midi = midi
        self.defaults = defaults
        self.now = now
        source = defaults.string(forKey: Self.sourceKey).flatMap(TimecodeSource.init) ?? .generated
        rate = TimecodeRate(rawValue: defaults.integer(forKey: Self.rateKey)) ?? .standard
        clock.setSource(source)
        clock.setRate(rate)

        guard let midi else { return }
        midi.onAction = { [weak self, weak midi] action in
            switch action {
            case .playPause: self?.togglePlayPause(at: midi?.currentInputTime)
            case .restart: self?.restart(at: midi?.currentInputTime)
            default: break
            }
        }
        midi.onFeedbackSyncRequested = { [weak self, weak midi] in
            guard let self else { return }
            midi?.updateFeedback(action: .playPause, isOn: self.canControl && self.isRunning)
        }
        $source.combineLatest($isRunning)
            .map { source, isRunning in source == .generated && isRunning }
            .removeDuplicates()
            .sink { [weak midi] in midi?.updateFeedback(action: .playPause, isOn: $0) }
            .store(in: &subscriptions)
        midi.onValueRequested = { [weak self] action, _ in
            guard let self, action == .playPause, self.canControl else { return nil }
            return self.isRunning ? 1 : 0
        }
        $source.sink { [weak midi] _ in midi?.valueChanges.send() }.store(in: &subscriptions)
        AppControls.shared.add(midi)
    }

    /// Only Generated can be paused, restarted and set; the Mac's clock runs as it does.
    var canControl: Bool { source == .generated }

    func select(_ source: TimecodeSource) {
        guard source != self.source else { return }
        events.send(.willChange(at: now()))
        self.source = source
        clock.setSource(source)
        events.send(.jumped)
        defaults.set(source.rawValue, forKey: Self.sourceKey)
    }

    /// The time stays; only its frames are counted anew.
    func select(_ rate: TimecodeRate) {
        guard rate != self.rate else { return }
        self.rate = rate
        clock.setRate(rate)
        defaults.set(rate.rawValue, forKey: Self.rateKey)
    }

    var layoutState: LayoutState.Timecode { .init(source: source.rawValue, rate: rate.rawValue) }

    /// Takes a layout's source and frame rate. The time goes on as it does.
    func restore(_ saved: LayoutState.Timecode) {
        TimecodeSource(rawValue: saved.source).map(select)
        TimecodeRate(rawValue: saved.rate).map(select)
    }

    /// `time`: when the press's input arrived (`CACurrentMediaTime` seconds; now when nil).
    func togglePlayPause(at time: CFTimeInterval? = nil) {
        guard canControl else { return }
        let time = time ?? now()
        events.send(.willChange(at: time))
        if isRunning { clock.pause(at: time) } else { clock.start(at: time) }
        isRunning.toggle()
        events.send(.startedOrPaused)
    }

    /// Back to 00:00:00:00, running on from there if it was running.
    func restart(at time: CFTimeInterval? = nil) {
        locate(toSeconds: 0, at: time ?? now())
    }

    /// Goes to a typed timecode, running on from there if it was running.
    func locate(to timecode: Timecode) {
        locate(toSeconds: timecode.seconds, at: now())
    }

    private func locate(toSeconds seconds: Double, at time: CFTimeInterval) {
        guard canControl else { return }
        events.send(.willChange(at: time))
        clock.locate(to: seconds, at: time)
        events.send(.jumped)
    }
}
