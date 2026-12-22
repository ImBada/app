import Foundation
import os

/// The sound one Effects tab's controls react to (#131). The main thread sets whose sound it is
/// (`FXAudioModel`); any thread reads it, a chain that reacts once a frame. A deck's sound is not
/// measured as it plays but looked up in its waveform, at the place heard when the frame shows,
/// so what moves with it is on time. The microphone's is what it heard last.
final class FXAudioListener: Sendable {
    enum Source: Sendable {
        /// A deck's place in its track, and the track's band levels.
        case deck(BeatClockDeckReader, WaveformDetail)
        case microphone(LiveSoundLevels)

        var track: WaveformDetail? {
            if case .deck(_, let track) = self { return track }
            return nil
        }

        func reading(at time: CFTimeInterval, ahead: Double) -> AudioReading? {
            switch self {
            case .deck(let reader, let track):
                guard let seconds = reader.playbackSeconds(at: time, ahead: ahead), seconds.isFinite else { return nil }
                return AudioReading(track: track, seconds: seconds, speed: reader.speed())
            case .microphone(let levels):
                // There is nothing to look ahead to: by then it would seem to have gone silent.
                return levels.reading(at: time)
            }
        }
    }

    private struct Heard {
        let reading: AudioReading
        /// When it is heard, in `CACurrentMediaTime` seconds.
        let time: CFTimeInterval
    }

    private struct State {
        var source: Source?
        /// The latest sound read, which falls away once the source stops or another takes over.
        var last: Heard?
    }

    /// Every level has fallen to 0 this long after the sound stopped.
    static let longestFall: Double = 4

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Nil for silence. The levels fall from where they are, as when a deck stops.
    func listen(to source: Source?) {
        state.withLock { $0.source = source }
    }

    var source: Source? { state.withLock { $0.source } }

    /// What is heard `ahead` seconds after `time` (`CACurrentMediaTime` seconds, close to now);
    /// nil in silence.
    func reading(at time: CFTimeInterval, ahead: Double = 0) -> AudioReading? {
        let heardAt = time + ahead
        let state = self.state.withLock { $0 }
        if let source = state.source, let reading = source.reading(at: time, ahead: ahead) {
            // Views read for different times; the latest one's is where a stop falls from.
            self.state.withLock { state in
                if heardAt >= state.last?.time ?? -.infinity { state.last = Heard(reading: reading, time: heardAt) }
            }
            return reading
        }
        guard let last = state.last else { return nil }
        let silence = max(0, heardAt - last.time)
        guard silence < Self.longestFall else {
            // Lets go of the track.
            self.state.withLock { if $0.last?.time == last.time { $0.last = nil } }
            return nil
        }
        var reading = last.reading
        reading.silence += silence
        return reading
    }
}

/// What a deck plays, as effects that react to its sound (#131) hear it.
enum DeckSound: Sendable {
    /// Nothing, or a sound without levels: no media, a silent clip, or one still being analyzed.
    case none
    /// A mini deck's file, whose levels are read once something reacts to them.
    case unread
    case levels(WaveformDetail)

    init(_ track: WaveformDetail?) {
        self = track.flatMap { $0.bandScale == nil ? nil : .levels($0) } ?? .none
    }

    var track: WaveformDetail? {
        if case .levels(let track) = self { return track }
        return nil
    }

    func isSame(as other: DeckSound) -> Bool {
        switch (self, other) {
        case (.none, .none), (.unread, .unread): return true
        case let (.levels(track), .levels(otherTrack)): return track === otherTrack
        default: return false
        }
    }
}

/// Whose sound an Effects tab reacts to (#131).
enum FXAudioSource: Hashable, Sendable {
    /// A deck's tab hears its own deck; Master hears the deck it shows most of that sounds.
    case auto
    case deck(Int)
    /// The input chosen in Settings, which Auto Sync listens with too.
    case microphone

    /// "auto", "mic", or a deck's `FXScope.path`, in storage.
    var path: String {
        switch self {
        case .auto: return "auto"
        case .microphone: return "mic"
        case .deck(let number): return FXScope.deck(number).path
        }
    }

    init?(path: String) {
        if path == "auto" {
            self = .auto
        } else if path == "mic" {
            self = .microphone
        } else if case .deck(let number)? = FXScope(path: path) {
            self = .deck(number)
        } else {
            return nil
        }
    }

    /// "Auto", "Mic", "Deck 1" or "Mini 1".
    var title: String {
        switch self {
        case .auto: return "Auto"
        case .microphone: return "Mic"
        case .deck(let number): return FXScope.deck(number).title
        }
    }
}
