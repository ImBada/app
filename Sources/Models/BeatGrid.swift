import Foundation

/// A track's beat grid: when each beat falls in its audio, which beats start a
/// bar, and its tempo all along. Analyzed once and kept in the waveform cache;
/// shared by identity like `WaveformDetail`.
final class BeatGrid: Sendable {
    /// Beats per minute at the track's own speed, one number for the whole track. What it is at a
    /// place in the track is in `tempos`.
    let bpm: Double
    let tempos: BeatTempos
    /// The lines in seconds of the track's audio, ascending: every beat, and a
    /// bar that falls on no beat.
    let times: [Double]
    /// Whether the line at the same index starts a bar.
    let startsBar: [Bool]
    /// The beats alone, without the bars that fall on no beat, and whether each starts a bar:
    /// what the BPM Clock counts beats and bars by.
    let beats: [Double]
    let beatStartsBar: [Bool]
    /// The usual time from one beat to the next, and from one bar to the next
    /// (0 without bars). The strip leaves out lines that would sit too close.
    let beatInterval: Double
    let barInterval: Double
    /// The analysis this grid was drawn from, with the user's tempo steps: what is saved
    /// when the tempo is halved or doubled. Nil for a grid made from bare times.
    let record: BeatGridRecord?

    /// The tempos the deck halves or doubles a grid within: past them a track found at half
    /// or twice its tempo has nothing left to fix.
    static let tempoRange: ClosedRange<Double> = 40...300

    /// Nil without a tempo or with fewer than two beats: there is no grid to draw.
    convenience init?(_ record: BeatGridRecord) {
        guard let bpm = record.bpm, bpm.isFinite, bpm > 0 else { return nil }
        self.init(record, bpm: bpm, foundTempos: BeatTempos(beats: Self.cleaned(record.beats), bpm: bpm))
    }

    /// `foundTempos`: those of the analysis's own beats. A step of the tempo changes them all alike.
    private convenience init?(_ record: BeatGridRecord, bpm: Double, foundTempos: BeatTempos) {
        let doublings = record.tempoDoublings ?? 0
        let factor = pow(2, Double(doublings))
        self.init(bpm: bpm * factor, beats: Self.beats(record.beats, bars: record.bars, doublings: doublings),
                  bars: record.bars, tempos: foundTempos.multiplied(by: factor), record: record)
    }

    /// Without `tempos` they are worked out from the beats.
    init?(bpm: Double, beats: [Double], bars: [Double], tempos: BeatTempos? = nil, record: BeatGridRecord? = nil) {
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
        self.beats = beats
        beatStartsBar = lines.map(\.startsBar)
        if !unmatched.isEmpty {
            lines += unmatched.map { (time: $0, startsBar: true) }
            lines.sort { $0.time < $1.time }
        }

        self.bpm = bpm
        self.tempos = tempos ?? BeatTempos(beats: beats, bpm: bpm)
        self.record = record
        times = lines.map(\.time)
        startsBar = lines.map(\.startsBar)
        self.beatInterval = beatInterval
        barInterval = Self.median(of: bars)
    }

    /// Whether the tempo stays within `tempoRange` halved (`doubling` false) or doubled.
    func canStepTempo(doubling: Bool) -> Bool {
        record != nil && Self.tempoRange.contains(doubling ? bpm * 2 : bpm / 2)
    }

    /// The grid at half or twice its tempo, for a track the analysis heard that way: a beat
    /// between every two, or every other beat. Steps start from the analysis each time, so
    /// halving undoes doubling exactly. Nil where `canStepTempo` is false or no grid is left.
    func steppingTempo(doubling: Bool) -> BeatGrid? {
        guard canStepTempo(doubling: doubling), var next = record, let found = next.bpm else { return nil }
        let foundTempos = tempos.multiplied(by: pow(2, -Double(next.tempoDoublings ?? 0)))
        let doublings = (next.tempoDoublings ?? 0) + (doubling ? 1 : -1)
        next.tempoDoublings = doublings == 0 ? nil : doublings
        return BeatGrid(next, bpm: found, foundTempos: foundTempos)
    }

    /// The analysis's beats at 2^`doublings` times their tempo.
    private static func beats(_ beats: [Double], bars: [Double], doublings: Int) -> [Double] {
        var beats = cleaned(beats)
        guard doublings != 0 else { return beats }
        let bars = cleaned(bars)
        for _ in 0..<abs(doublings) {
            beats = doublings > 0 ? doubled(beats) : halved(beats, bars: bars)
        }
        return beats
    }

    /// A beat halfway between every two, except across a break.
    private static func doubled(_ beats: [Double]) -> [Double] {
        var result: [Double] = []
        result.reserveCapacity(beats.count * 2)
        for run in BeatBreaks.runs(of: beats) {
            for index in run {
                result.append(beats[index])
                if index + 1 < run.upperBound { result.append((beats[index] + beats[index + 1]) / 2) }
            }
        }
        return result
    }

    /// Every other beat. Each run of beats between breaks keeps the half its bars fall on,
    /// so the bars stay on beats; without bars, its first beat.
    private static func halved(_ beats: [Double], bars: [Double]) -> [Double] {
        let interval = median(of: beats)
        guard interval > 0 else { return beats }
        let tolerance = min(0.05, interval / 4)
        var result: [Double] = []
        for run in BeatBreaks.runs(of: beats) {
            var barsOnPhase = [0, 0]
            for index in run {
                let bar = firstIndex(in: bars, atOrAfter: beats[index] - tolerance)
                if bar < bars.count, abs(bars[bar] - beats[index]) <= tolerance {
                    barsOnPhase[(index - run.lowerBound) % 2] += 1
                }
            }
            let phase = barsOnPhase[1] > barsOnPhase[0] ? 1 : 0
            result += stride(from: run.lowerBound + phase, to: run.upperBound, by: 2).map { beats[$0] }
        }
        return result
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
    /// How many times the user doubled the found tempo; below zero, halved it. Nil when
    /// untouched, so records saved before it read the same.
    var tempoDoublings: Int?

    /// Whether both hold the same analysis, whatever was done to its tempo.
    func isSameAnalysis(as other: BeatGridRecord) -> Bool {
        var mine = self, theirs = other
        mine.tempoDoublings = nil
        theirs.tempoDoublings = nil
        return mine == theirs
    }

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
