import Foundation

/// A track's beat grid: when each beat falls in its audio, which beats start a
/// bar, and its tempo. Analyzed once and kept in the waveform cache; shared by
/// identity like `WaveformDetail`.
final class BeatGrid: Sendable {
    /// Beats per minute at the track's own speed.
    let bpm: Double
    /// The lines in seconds of the track's audio, ascending: every beat, and a
    /// bar that falls on no beat.
    let times: [Double]
    /// Whether the line at the same index starts a bar.
    let startsBar: [Bool]
    /// The usual time from one beat to the next, and from one bar to the next
    /// (0 without bars). The strip leaves out lines that would sit too close.
    let beatInterval: Double
    let barInterval: Double

    /// Nil without a tempo or with fewer than two beats: there is no grid to draw.
    convenience init?(_ record: BeatGridRecord) {
        guard let bpm = record.bpm else { return nil }
        self.init(bpm: bpm, beats: record.beats, bars: record.bars)
    }

    init?(bpm: Double, beats: [Double], bars: [Double]) {
        let beats = Self.cleaned(beats)
        // Bars fade by their spacing (see `visibility`): a lone bar has none and would hide its
        // beat, so it draws as a plain beat.
        let allBars = Self.cleaned(bars)
        let bars = allBars.count >= 2 ? allBars : []
        guard bpm.isFinite, bpm > 0, beats.count >= 2 else { return nil }
        let beatInterval = Self.median(of: beats)
        guard beatInterval > 0 else { return nil }

        // A bar starts on the beat nearest it; one that misses every beat is a line of its own.
        let tolerance = min(0.05, beatInterval / 4)
        var lines = beats.map { (time: $0, startsBar: false) }
        var unmatched: [Double] = []
        for bar in bars {
            let index = Self.firstIndex(in: beats, atOrAfter: bar - tolerance)
            if index < beats.count, abs(beats[index] - bar) <= tolerance {
                lines[index].startsBar = true
            } else {
                unmatched.append(bar)
            }
        }
        if !unmatched.isEmpty {
            lines += unmatched.map { (time: $0, startsBar: true) }
            lines.sort { $0.time < $1.time }
        }

        self.bpm = bpm
        times = lines.map(\.time)
        startsBar = lines.map(\.startsBar)
        self.beatInterval = beatInterval
        barInterval = Self.median(of: bars)
    }

    /// How strongly to draw beats and bars, 0…1, when a point covers
    /// `secondsPerPoint` of audio: lines closer than `minimumSpacing` points
    /// are left out, and fade in over half that spacing again so they never pop.
    func visibility(secondsPerPoint: Double, minimumSpacing: Double) -> (beats: Double, bars: Double) {
        guard secondsPerPoint.isFinite, secondsPerPoint > 0, minimumSpacing > 0 else { return (0, 0) }
        func strength(_ interval: Double) -> Double {
            guard interval > 0 else { return 0 }
            let ratio = interval / secondsPerPoint / minimumSpacing
            return min(1, max(0, (ratio - 1) * 2))
        }
        return (strength(beatInterval), strength(barInterval))
    }

    /// The index of the first line at or after `time`.
    func firstIndex(atOrAfter time: Double) -> Int {
        Self.firstIndex(in: times, atOrAfter: time)
    }

    private static func firstIndex(in times: [Double], atOrAfter time: Double) -> Int {
        var low = 0, high = times.count
        while low < high {
            let mid = (low + high) / 2
            if times[mid] < time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Finite times, ascending, without repeats closer than a millisecond.
    private static func cleaned(_ times: [Double]) -> [Double] {
        var result: [Double] = []
        for time in times.filter(\.isFinite).sorted() {
            if let last = result.last, time - last < 0.001 { continue }
            result.append(time)
        }
        return result
    }

    private static func median(of times: [Double]) -> Double {
        guard times.count >= 2 else { return 0 }
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }.sorted()
        return gaps[gaps.count / 2]
    }
}

/// A beat analysis as the waveform cache keeps it, beside the track's levels.
struct BeatGridRecord: Codable, Equatable, Sendable {
    /// Records of another version are analyzed again.
    static let formatVersion = 1

    var version = BeatGridRecord.formatVersion
    /// What found the beats and on which system, to tell results apart later.
    var analyzer: String
    var system: String
    /// Nil when the audio has no beat to find: nothing is drawn, and the
    /// track is not analyzed again.
    var bpm: Double?
    /// In seconds of the track's audio.
    var beats: [Double]
    var bars: [Double]

    static func noRhythm(analyzer: String, system: String) -> BeatGridRecord {
        BeatGridRecord(analyzer: analyzer, system: system, bpm: nil, beats: [], bars: [])
    }
}

/// What the waveform cache knows about a track's beats.
enum BeatGridCacheResult {
    /// Not analyzed yet, or by an older version.
    case missing
    /// Analyzed, and there is no beat to draw.
    case noRhythm
    case grid(BeatGrid)
}
