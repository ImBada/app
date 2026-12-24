import Combine
import Foundation
import QuartzCore

/// Quantize (#243): while it is on, a press that changes the picture (an effect's On/Off, a
/// preset, a layer, Master, → A and → B) waits for the BPM Clock's next beat or bar. Everything
/// waiting shares one `BeatMoment`, and changes together.
///
/// Whoever a press belongs to gives the renderers the moment and what comes with it, so the
/// picture changes in the frame that shows on the beat (as automation has it:
/// `BeatClock.automationOffset`) however busy the main thread is. `run` then makes the change the
/// main thread's own, once the moment came.
@MainActor
final class BeatQuantizer {
    /// The raw values are saved.
    enum Mode: String, CaseIterable {
        case off, beat, bar

        var title: String {
            switch self {
            case .off: return "Off"
            case .beat: return "Beat"
            case .bar: return "Bar"
            }
        }

        fileprivate var period: Double? {
            switch self {
            case .off: return nil
            case .beat: return 1
            case .bar: return 4
            }
        }
    }

    /// What waits. A control waits once: pressed again it no longer does.
    enum Key: Hashable {
        case effect(FXScope, UUID)
        case preset(FXScope)
        case layer(UUID)
        case master
        case crossfader
    }

    static let shared = BeatQuantizer()
    private static let modeKey = "beatQuantizeMode"
    /// How often it looks whether the moment came, for the main thread's side.
    private static let tick: TimeInterval = 1.0 / 120

    @Published private(set) var mode: Mode
    let clock: BeatClock
    /// What waits now waits for this; nil while nothing does. Kept until all of it has run.
    private(set) var moment: BeatMoment?
    /// When the last moment came, and what ran then.
    private var last: (due: CFTimeInterval, keys: Set<Key>)?
    /// Sent when something starts or stops waiting, and when a waiting control's look turns
    /// (`showsNext`).
    let changes = PassthroughSubject<Void, Never>()

    private struct Waiting {
        let key: Key
        let since: CFTimeInterval
        /// Seconds the control shows each look: half a beat.
        let turn: Double
        let run: () -> Void
    }
    /// In the order pressed.
    private var waiting: [Waiting] = []
    private var shownTurns: [Bool] = []
    private var timer: DispatchSourceTimer?
    private let defaults: UserDefaults

    init(clock: BeatClock = .shared, defaults: UserDefaults = .standard) {
        self.clock = clock
        self.defaults = defaults
        // Without the BPM Clock's window there is no button to turn it off with.
        let saved = Ver2Features.isEnabled ? defaults.string(forKey: Self.modeKey) : nil
        mode = saved.flatMap(Mode.init) ?? .off
    }

    var isOn: Bool { mode != .off }

    /// Off, Beat, Bar and round again: the BPM Clock's Q button.
    func cycle() {
        let modes = Mode.allCases
        setMode(modes[(modes.firstIndex(of: mode)! + 1) % modes.count])
    }

    /// What already waits goes by the new mode too: Off runs it now.
    func setMode(_ mode: Mode) {
        guard mode != self.mode else { return }
        self.mode = mode
        defaults.set(mode.rawValue, forKey: Self.modeKey)
        guard let moment else { return }
        if let period = mode.period {
            moment.setPeriod(period)
        } else {
            let now = Self.shownNow()
            moment.come(at: now)
            runIfDue(at: now)
        }
    }

    /// Call before a press looks at what waits. Frames are drawn ahead: once one shows the beat,
    /// what waited has happened on screen, and taking it back would flash it. It is made so for
    /// good, and the press is a new one: see `newMoment`.
    func settle(at now: CFTimeInterval = shownNow()) {
        guard let moment, moment.hasCome(at: now) || moment.due != nil else { return }
        runWaiting(at: now)
    }

    /// Runs `run` at the next beat or bar, in place of what `key` waited for. Returns the moment,
    /// for the renderers. Call only while Quantize is on.
    @discardableResult
    func wait(for key: Key, at now: CFTimeInterval = CACurrentMediaTime(), run: @escaping () -> Void) -> BeatMoment {
        let bpm = clock.reading(at: now).bpm
        let turn = bpm.isFinite && bpm > 0 ? min(max(30 / bpm, 0.1), 0.5) : 0.25
        let moment = self.moment ?? newMoment(for: key, at: now, turn: turn)
        self.moment = moment
        waiting.removeAll { $0.key == key }
        waiting.append(Waiting(key: key, since: now, turn: turn, run: run))
        startTimer()
        sendChanges()
        return moment
    }

    /// The moment a press waits for when nothing waits yet: half a look past the last one, so a
    /// press right at a beat already taken waits for the one after.
    ///
    /// A beat can be taken before it is heard: frames are drawn ahead, and automation may act early.
    /// Until it is heard another control's press still gets it, along with those just before; one
    /// that ran with it already waits for the one after, as taking it back would flash it.
    private func newMoment(for key: Key, at now: CFTimeInterval, turn: Double) -> BeatMoment {
        let moment = BeatMoment(clock: clock, period: mode.period ?? 1, now: now, after: last.map { $0.due + turn / 2 })
        if let last, now < last.due - clock.automationOffset, !last.keys.contains(key) { moment.come(at: last.due) }
        return moment
    }

    /// Takes back a press that still waits.
    func cancel(_ key: Key) {
        guard let index = waiting.firstIndex(where: { $0.key == key }) else { return }
        waiting.remove(at: index)
        if waiting.isEmpty { finish() }
        sendChanges()
    }

    func isWaiting(for key: Key) -> Bool {
        waiting.contains { $0.key == key }
    }

    /// While `key` waits its control turns between what it is and what it will be, showing the
    /// latter first so a press shows at once. Nil while it does not wait.
    func showsNext(_ key: Key, at now: CFTimeInterval = CACurrentMediaTime()) -> Bool? {
        waiting.first { $0.key == key }.map { Self.showsNext($0, at: now) }
    }

    private static func showsNext(_ waiting: Waiting, at now: CFTimeInterval) -> Bool {
        Int(max(0, now - waiting.since) / waiting.turn) % 2 == 0
    }

    // MARK: Running

    /// The earliest time a frame still to be drawn can show: now, or before it with a negative
    /// Display Timing offset larger than the way to the screen (`PresentationLatency`).
    nonisolated static func shownNow() -> CFTimeInterval {
        CACurrentMediaTime() + min(0, PresentationLatency.fineOffset)
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.tick, repeating: Self.tick, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.runIfDue() } }
        timer.resume()
        self.timer = timer
    }

    private func finish() {
        timer?.cancel()
        timer = nil
        moment = nil
    }

    /// Runs what waits once every frame still to come shows the moment or later, so the views change
    /// each in their own frame.
    func runIfDue(at now: CFTimeInterval = shownNow()) {
        guard let moment else { return }
        guard moment.hasCome(at: now) else {
            let turns = waiting.map { Self.showsNext($0, at: now) }
            if turns != shownTurns { sendChanges(at: now) }
            return
        }
        runWaiting(at: now)
    }

    private func runWaiting(at now: CFTimeInterval) {
        let due = waiting
        waiting = []
        for item in due { item.run() }
        if let time = moment?.due {
            let ran = Set(due.map(\.key))
            last = (time, last?.due == time ? ran.union(last?.keys ?? []) : ran)
        }
        finish()
        sendChanges(at: now)
    }

    private func sendChanges(at now: CFTimeInterval = CACurrentMediaTime()) {
        shownTurns = waiting.map { Self.showsNext($0, at: now) }
        changes.send()
    }
}
