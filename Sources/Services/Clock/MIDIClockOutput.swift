import Combine
import Foundation
import QuartzCore

/// Sends the BPM Clock as MIDI Clock from VJDeck's MIDI port, unless it is turned off in Settings.
@MainActor
final class MIDIClockOutput: ObservableObject {
    static let shared: MIDIClockOutput = {
        #if !VJDECK_TESTING
        // It sends at once: the port has to be there.
        MIDIService.shared.start()
        #endif
        return MIDIClockOutput(clock: .shared) { MIDIService.shared.sendClock($0) }
    }()

    nonisolated static let isOnKey = "midiClockOutput"
    nonisolated static let offsetKey = "midiClockOffset"
    /// Seconds.
    nonisolated static let offsetRange: ClosedRange<Double> = -0.1...0.1

    @Published private(set) var isOn: Bool
    /// Seconds the messages go out after automation is on the beat (`BeatClock.automationOffset`);
    /// below 0, before it. For receivers that show or play late.
    @Published private(set) var offset: Double

    private let sender: MIDIClockSender
    private let defaults: UserDefaults
    /// While it sends, the system must not put its timer off to save power.
    private var activity: NSObjectProtocol?

    init(clock: BeatClock, defaults: UserDefaults = .standard,
         send: @escaping @Sendable ([MIDIClockStream.Event]) -> Void) {
        sender = MIDIClockSender(clock: clock, send: send)
        self.defaults = defaults
        // Builds without the BPM Clock don't have the setting either.
        isOn = Ver2Features.isEnabled && (defaults.object(forKey: Self.isOnKey) as? Bool ?? true)
        offset = Self.clamped(defaults.double(forKey: Self.offsetKey))
        sender.setOffset(offset)
        if isOn { startSending() }
    }

    func setOn(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        defaults.set(on, forKey: Self.isOnKey)
        if on { startSending() } else { stopSending() }
    }

    func setOffset(_ seconds: Double) {
        let seconds = Self.clamped(seconds)
        guard seconds != offset else { return }
        offset = seconds
        defaults.set(seconds, forKey: Self.offsetKey)
        sender.setOffset(seconds)
    }

    /// Start again on the next bar line: Resync.
    func requestStart() {
        sender.requestStart()
    }

    /// Stops the receivers as the app quits; the next launch sends again.
    func stopForTermination() {
        guard isOn else { return }
        stopSending()
        // Stop is due after the ticks handed over ahead, and is lost if the app is gone by then.
        Thread.sleep(forTimeInterval: MIDIClockSender.lookahead + 0.02)
    }

    private func startSending() {
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Sending MIDI Clock")
        sender.start()
    }

    private func stopSending() {
        sender.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private static func clamped(_ seconds: Double) -> Double {
        seconds.isFinite ? min(max(seconds, offsetRange.lowerBound), offsetRange.upperBound) : 0
    }
}

/// Runs `MIDIClockStream` on a queue of its own. Core MIDI delivers each message at its time, so
/// they are handed over a little early and a late wake-up doesn't show in the ticks.
final class MIDIClockSender: @unchecked Sendable {
    /// How far ahead messages are handed over. A change of BPM is heard this much later.
    static let lookahead: CFTimeInterval = 0.05
    private static let interval: DispatchTimeInterval = .milliseconds(20)

    private let clock: BeatClock
    private let send: @Sendable ([MIDIClockStream.Event]) -> Void
    private let queue = DispatchQueue(label: "VJDeck.MIDIClock", qos: .userInteractive)
    // Only on `queue`.
    private var stream = MIDIClockStream()
    private var offset: Double = 0
    private var timer: DispatchSourceTimer?

    init(clock: BeatClock, send: @escaping @Sendable ([MIDIClockStream.Event]) -> Void) {
        self.clock = clock
        self.send = send
    }

    deinit {
        timer?.cancel()
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.schedule(deadline: .now(), repeating: Self.interval, leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.advance() }
            self.timer = timer
            timer.resume()
        }
    }

    /// Returns once Stop is handed over, due up to `lookahead` from now.
    func stop() {
        queue.sync {
            guard let timer else { return }
            timer.cancel()
            self.timer = nil
            deliver(stream.stop(at: CACurrentMediaTime()))
        }
    }

    func setOffset(_ offset: Double) {
        queue.async { [self] in self.offset = offset }
    }

    func requestStart() {
        queue.async { [self] in stream.requestStart() }
    }

    private func advance() {
        let now = CACurrentMediaTime()
        // The clock is read first and the messages sent after: reading takes a lock the deck's
        // audio renders under, which must not wait for Core MIDI.
        let events = stream.advance(from: now, through: now + Self.lookahead) { [clock, offset] time in
            let source = clock.generation
            let reading = clock.reading(at: now, ahead: clock.automationTime(at: time - offset) - now)
            return MIDIClockStream.Place(beats: reading.beats, bpm: reading.bpm, source: source)
        }
        deliver(events)
    }

    private func deliver(_ events: [MIDIClockStream.Event]) {
        if !events.isEmpty { send(events) }
    }
}
