import AVFoundation
import Combine
import XCTest

/// Stands in for MicCaptureService: no permission is asked for and no device opens.
final class FakeCapture: AudioSyncMicrophoneCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var bufferHandler: MicCaptureService.AudioBufferHandler?
    private var failureHandler: MicCaptureService.CaptureFailureHandler?
    private var noticeHandler: MicCaptureService.InputNoticeHandler?
    private var startedAt: TimeInterval?
    private var startsStorage = 0
    private var selectionsStorage: [AudioDeviceSelection] = []
    private var startErrorStorage: Error?

    var starts: Int { lock.withLock { startsStorage } }
    var isStarted: Bool { lock.withLock { startedAt != nil } }
    var selections: [AudioDeviceSelection] { lock.withLock { selectionsStorage } }
    /// What starts throw until it is nil again.
    var startError: Error? {
        get { lock.withLock { startErrorStorage } }
        set { lock.withLock { startErrorStorage = newValue } }
    }

    func selectDevice(_ selection: AudioDeviceSelection) { lock.withLock { selectionsStorage.append(selection) } }
    func setAudioBufferHandler(_ handler: MicCaptureService.AudioBufferHandler?) { lock.withLock { bufferHandler = handler } }
    func setCaptureFailureHandler(_ handler: MicCaptureService.CaptureFailureHandler?) {
        lock.withLock { failureHandler = handler }
    }
    func setInputNoticeHandler(_ handler: MicCaptureService.InputNoticeHandler?) { lock.withLock { noticeHandler = handler } }

    func startContinuousCapture() async throws {
        try lock.withLock {
            startsStorage += 1
            if let startErrorStorage { throw startErrorStorage }
            startedAt = CACurrentMediaTime()
        }
    }

    func stopCapture() { lock.withLock { startedAt = nil } }

    func captureActivity() -> MicCaptureService.CaptureActivity {
        .init(isRestarting: false, captureStartedHostTime: lock.withLock { startedAt })
    }

    func send(_ samples: [Float]) {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        lock.withLock { bufferHandler }?(buffer, nil)
    }

    func fail(_ message: String) { lock.withLock { failureHandler }?(AudioSyncFailure(message)) }
    func give(_ notice: MicInputNotice?) { lock.withLock { noticeHandler }?(notice) }
}

/// The microphone as the effects hear it (#131).
@MainActor
final class FXMicrophoneTests: XCTestCase {
    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(4)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting until \(what)", line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testItTriesAgainByItselfAfterAFailure() async throws {
        let capture = FakeCapture()
        let input = CurrentValueSubject<AudioDeviceSelection, Never>(.systemDefault)
        let microphone = FXMicrophone(capture: capture, input: input.eraseToAnyPublisher(),
                                      retryDelay: .milliseconds(50), checkInterval: .milliseconds(10))
        var changes = 0
        microphone.didChange = { changes += 1 }
        XCTAssertEqual(capture.selections, [.systemDefault])
        XCTAssertEqual(capture.starts, 0, "nothing asked for it")

        capture.startError = MicCaptureService.CaptureError.permissionDenied
        microphone.setListening(true)
        XCTAssertEqual(microphone.state, .starting)
        try await waitUntil("it failed") { microphone.state == .failed("Microphone permission denied") }
        XCTAssertGreaterThanOrEqual(changes, 2)
        capture.startError = nil
        try await waitUntil("it is on") { microphone.state == .on }
        capture.send([Float](repeating: 0.1, count: 512))
        XCTAssertNotNil(microphone.levels.reading(at: CACurrentMediaTime()))
        capture.give(.headsetMicrophoneInUse)
        try await waitUntil("the notice shows") { microphone.notice == .headsetMicrophoneInUse }

        // The device goes away while it listens.
        capture.startError = MicCaptureService.CaptureError.selectedDeviceNotConnected(name: "Mic")
        capture.fail("Audio device changed")
        try await waitUntil("it failed") { if case .failed = microphone.state { return true } else { return false } }
        XCTAssertNil(microphone.notice)
        capture.startError = nil
        try await waitUntil("it is on again") { microphone.state == .on }

        let starts = capture.starts
        microphone.setListening(false)
        XCTAssertEqual(microphone.state, .off)
        XCTAssertFalse(capture.isStarted)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(capture.starts, starts)
        XCTAssertFalse(capture.isStarted)
    }

    func testAnotherInputOrPressIsTriedAtOnce() async throws {
        let capture = FakeCapture()
        let input = CurrentValueSubject<AudioDeviceSelection, Never>(.numbered(1))
        let microphone = FXMicrophone(capture: capture, input: input.eraseToAnyPublisher(), retryDelay: .seconds(60))
        capture.startError = MicCaptureService.CaptureError.selectedDeviceNotConnected(name: "1")
        microphone.setListening(true)
        try await waitUntil("it failed") { capture.starts == 1 && microphone.state != .starting }
        microphone.retry()
        try await waitUntil("it failed again") { capture.starts == 2 && microphone.state != .starting }
        capture.startError = nil
        input.send(.numbered(2))
        try await waitUntil("it is on") { microphone.state == .on }
        XCTAssertEqual(capture.selections, [.numbered(1), .numbered(2)])
        // While it is on, the capture itself moves to another input.
        input.send(.numbered(3))
        microphone.retry()
        XCTAssertEqual(microphone.state, .on)
        XCTAssertEqual(capture.starts, 3)
        microphone.setListening(false)
        microphone.setListening(true)
        try await waitUntil("it is on again") { microphone.state == .on }
        XCTAssertTrue(capture.isStarted)
        microphone.setListening(false)
    }

    func testTheNextCaptureIsHeardAfresh() async throws {
        let capture = FakeCapture()
        let microphone = FXMicrophone(capture: capture, input: Just(.systemDefault).eraseToAnyPublisher())
        func tone(_ level: Float) -> [Float] { (0..<22_050).map { level * Float(sin(2 * .pi * 1000 * Double($0) / 44_100)) } }
        func heard() -> Float {
            microphone.levels.reading(at: CACurrentMediaTime())?.level(.mid, fall: .fast) ?? 0
        }
        microphone.setListening(true)
        try await waitUntil("it is on") { microphone.state == .on }
        capture.send(tone(0.5))
        XCTAssertGreaterThan(heard(), 0.9)
        capture.send(tone(0.03))
        XCTAssertLessThan(heard(), 0.3, "quieter than what the same microphone heard")
        microphone.setListening(false)
        microphone.setListening(true)
        try await waitUntil("it is on again") { microphone.state == .on }
        capture.send(tone(0.03))
        XCTAssertGreaterThan(heard(), 0.9)
        microphone.setListening(false)
    }

    func testAudioThatStopsComingIsAFailure() async throws {
        let capture = FakeCapture()
        let clock = Clock()
        let microphone = FXMicrophone(capture: capture, input: Just(.systemDefault).eraseToAnyPublisher(),
                                      retryDelay: .milliseconds(20), checkInterval: .milliseconds(10),
                                      now: { CACurrentMediaTime() + clock.offset })
        microphone.setListening(true)
        try await waitUntil("it is on") { microphone.state == .on }
        capture.send([Float](repeating: 0.1, count: 512))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(microphone.state, .on)
        clock.offset = 3
        try await waitUntil("it noticed") { if case .failed = microphone.state { return true } else { return false } }
        clock.offset = 0
        try await waitUntil("it is on again") { microphone.state == .on }
        XCTAssertGreaterThan(capture.starts, 1)
        microphone.setListening(false)
    }

    private final class Clock { var offset = 0.0 }
}

/// The microphone's levels (`LiveSoundLevels`).
final class LiveSoundLevelsTests: XCTestCase {
    private static let rate = WaveformDetail.sampleRate

    /// A 60 Hz kick on every half second, a steady tone at 1 kHz and hats at 9 kHz between the kicks.
    private static func music(_ seconds: Double, gain: Float = 1) -> [Float] {
        (0..<Int(seconds * rate)).map { index in
            let time = Double(index) / rate
            let beat = time.truncatingRemainder(dividingBy: 0.5)
            let kick = 0.5 * exp(-beat / 0.05) * sin(2 * .pi * 60 * beat)
            let hat = beat >= 0.25 ? 0.05 * exp(-(beat - 0.25) / 0.02) * sin(2 * .pi * 9000 * time) : 0
            return gain * Float(kick + 0.02 * sin(2 * .pi * 1000 * time) + hat)
        }
    }

    /// Sends the samples in pieces as the capture does, and calls `body` after each with its end.
    private func send(_ samples: [Float], to levels: LiveSoundLevels, from start: Double = 100, piece: Int = 470,
                      capture: Double = 100, _ body: (Double) -> Void = { _ in }) {
        samples.withUnsafeBufferPointer { all in
            for offset in stride(from: 0, to: all.count, by: piece) {
                let end = min(offset + piece, all.count)
                let time = start + Double(end) / Self.rate
                levels.add(UnsafeBufferPointer(rebasing: all[offset..<end]), at: time, captureStart: capture)
                body(time)
            }
        }
    }

    private func level(_ levels: LiveSoundLevels, _ band: AudioBand, _ fall: AudioFall = .medium, at time: Double) -> Float {
        levels.reading(at: time)?.level(band, fall: fall) ?? 0
    }

    /// Once it has heard some of it, music reads as it does from its file.
    func testItReadsAsTheSameSoundsWaveformDoes() throws {
        let samples = Self.music(12)
        let track = try XCTUnwrap(WaveformExtractor().generateDetail(from: samples, duration: 12))
        let levels = LiveSoundLevels()
        var worst: [AudioBand: Float] = [:]
        send(samples, to: levels) { time in
            guard time > 108 else { return }
            // The end of the last whole bin.
            let seconds = ((time - 100) / WaveformDetail.baseBinDuration + 0.0001).rounded(.down) * WaveformDetail.baseBinDuration
            for band in AudioBand.allCases {
                for fall in AudioFall.allCases {
                    let live = level(levels, band, fall, at: time)
                    // The cut of the lowest rumble moves the bass by less than a bin.
                    let file = (-1...1).map {
                        track.level(band, at: seconds + (Double($0) - 0.5) * WaveformDetail.baseBinDuration, fall: fall.seconds)
                    }
                    worst[band] = max(worst[band] ?? 0, live - file.max()!, file.min()! - live)
                }
            }
        }
        // How loud each band gets is worked out from what was heard so far, not from all of it.
        for band in AudioBand.allCases { XCTAssertLessThan(try XCTUnwrap(worst[band]), 0.16, "\(band)") }
    }

    func testAKickShowsWithTheNextPieceAndFalls() {
        let levels = LiveSoundLevels()
        var kicks: [(Double, Float)] = []
        send(Self.music(6), to: levels) { kicks.append(($0 - 100, self.level(levels, .low, .fast, at: $0))) }
        for beat in 4..<11 {
            let time = Double(beat) * 0.5
            let before = kicks.last { $0.0 < time }!.1
            let peak = kicks.filter { $0.0 >= time && $0.0 < time + 0.04 }.map(\.1).max()!
            XCTAssertLessThan(before, 0.05, "\(time)")
            XCTAssertGreaterThan(peak, 0.7, "\(time)")
        }
    }

    func testAQuietRoomMovesNothing() {
        let levels = LiveSoundLevels()
        var generator = SystemRandomNumberGenerator()
        // About −62 dBFS.
        let noise = (0..<Int(10 * Self.rate)).map { _ in Float.random(in: -0.0014...0.0014, using: &generator) }
        var most: Float = 0
        send(noise, to: levels) { time in
            for band in AudioBand.allCases { most = max(most, self.level(levels, band, at: time)) }
        }
        XCTAssertLessThan(most, 0.35)
    }

    /// Quieter music comes back up bit by bit; louder music is full at once, never more.
    func testTheLevelFollowsTheLoudnessOfTheRoom() {
        let levels = LiveSoundLevels()
        func peaks(_ seconds: Double, gain: Float, from start: Double) -> [Float] {
            var peaks: [Float] = []
            send(Self.music(seconds, gain: gain), to: levels, from: start) { time in
                let second = Int(time - start)
                if peaks.count <= second { peaks.append(0) }
                peaks[second] = max(peaks[second], self.level(levels, .low, at: time))
            }
            return peaks
        }
        let loud = peaks(10, gain: 1, from: 100)
        XCTAssertGreaterThan(loud[8], 0.9)
        let quiet = peaks(40, gain: 0.25, from: 110)
        XCTAssertEqual(quiet[2], 0.25, accuracy: 0.06, "still as loud as it was next to the last")
        XCTAssertGreaterThan(quiet[38], 0.9)
        for (last, next) in zip(quiet, quiet.dropFirst()) {
            XCTAssertLessThan(next, last * 1.6 + 0.02, "without a jump")
        }
        let louder = peaks(3, gain: 1, from: 150)
        XCTAssertGreaterThan(louder[0], 0.9)
        XCTAssertLessThanOrEqual(louder.max()!, 1)
    }

    func testItFallsOnceNoAudioComes() throws {
        let levels = LiveSoundLevels()
        XCTAssertNil(levels.reading(at: 100))
        let listener = FXAudioListener()
        listener.listen(to: .microphone(levels))
        XCTAssertNil(listener.reading(at: 100))
        send([Float](repeating: 0, count: 4410) + Self.music(0.02), to: levels)
        let end = 100.12
        let full = level(levels, .low, at: end)
        XCTAssertGreaterThan(full, 0.9)
        XCTAssertEqual(level(levels, .low, at: end + 0.1), full, "between two pieces")
        let stopped = end + LiveSoundLevels.longestPiece
        XCTAssertEqual(level(levels, .low, at: stopped + 0.18), full * 0.368, accuracy: 0.01)
        XCTAssertNil(levels.reading(at: stopped + FXAudioListener.longestFall))

        // A tab that turns to a silent deck falls from there too.
        XCTAssertNotNil(listener.reading(at: end))
        listener.listen(to: nil)
        XCTAssertEqual(try XCTUnwrap(listener.reading(at: end + 0.18)).level(.low, fall: .medium), full * 0.368, accuracy: 0.01)
    }

    /// Another input takes over within a fraction of a second.
    func testAQuieterMicrophoneIsNotHeldAgainstTheLastOne() {
        for gap in [0.05, 0.4] {
            let levels = LiveSoundLevels()
            send(Self.music(5), to: levels)
            var most: Float = 0
            // From the second kick on, long after the last microphone's level has fallen.
            send(Self.music(2, gain: 0.06), to: levels, from: 105 + gap, capture: 105) { time in
                if time > 105 + gap + 0.5 { most = max(most, self.level(levels, .low, .fast, at: time)) }
            }
            XCTAssertGreaterThan(most, 0.7, "\(gap)")
        }
    }

    /// Audio that comes again does not bring back a level that has fallen since.
    func testAGapIsNoHit() {
        for capture in [100.0, 101] {
            let levels = LiveSoundLevels()
            send([Float](repeating: 0, count: 4410) + Self.music(0.02), to: levels)
            let resumed = 100.12 + 0.4
            for fall in AudioFall.allCases {
                XCTAssertGreaterThan(level(levels, .low, fall, at: 100.12), 0.9)
            }
            let before = AudioFall.allCases.map { level(levels, .low, $0, at: resumed) }
            XCTAssertGreaterThan(before[2], 0.5)
            send([Float](repeating: 0, count: 470), to: levels, from: resumed, capture: capture)
            let after = AudioFall.allCases.map { level(levels, .low, $0, at: resumed + 0.011) }
            for (before, after) in zip(before, after) {
                XCTAssertLessThanOrEqual(after, before)
                XCTAssertEqual(after, before, accuracy: 0.03, "it falls on from there")
            }
        }
    }

    /// A display that shows its frames late asks for a later sound, which no microphone has heard.
    func testALateDisplayHearsWhatIsHeardNow() throws {
        let levels = LiveSoundLevels()
        send([Float](repeating: 0, count: 4410) + Self.music(0.02), to: levels)
        let listener = FXAudioListener()
        listener.listen(to: .microphone(levels))
        for fall in AudioFall.allCases {
            let now = try XCTUnwrap(listener.reading(at: 100.12)).level(.low, fall: fall)
            XCTAssertGreaterThan(now, 0.9)
            XCTAssertEqual(try XCTUnwrap(listener.reading(at: 100.12, ahead: 0.3)).level(.low, fall: fall), now)
        }
    }

    func testPiecesOfAnyLengthReadTheSame() {
        let samples = Self.music(3)
        let one = LiveSoundLevels(), other = LiveSoundLevels()
        send(samples, to: one, piece: 128)
        send(samples, to: other, piece: 4096)
        for band in AudioBand.allCases {
            XCTAssertEqual(level(one, band, at: 103), level(other, band, at: 103), accuracy: 0.0001, "\(band)")
        }
    }
}
