import Foundation

/// The tempo of a track where it is played: its beats split into sections that each keep one BPM.
///
/// The analysis gives one BPM for the whole track and the time of every beat. The beats tell where
/// the tempo changes, but not from one to the next: their times come in steps of 10 to 20 ms, so a
/// steady 115 BPM reads 111 on one beat and 116 on the next. A section is as many beats as lie on
/// one straight line but for that, and its BPM is the line's: steady for as long as the track is,
/// and another right on the beat where it changes. A tempo that slides becomes steps.
struct BeatTempos: Sendable, Equatable {
    /// Where each section starts, in seconds of the track's audio, ascending. The first also counts
    /// before it, the last to the track's end.
    let starts: [Double]
    /// The BPM of the section at the same index.
    let bpms: [Double]

    /// One BPM all along.
    init(bpm: Double) {
        starts = [0]
        bpms = [bpm]
    }

    /// The sections of `beats` (ascending, in seconds). `bpm` is the analysis's for the track: a
    /// section at that tempo shows it as it is.
    init(beats: [Double], bpm: Double) {
        var starts: [Double] = []
        var bpms: [Double] = []
        // Across a break the beats lie on no common line: each run between them has its own, and
        // the tempo before a break goes on through it.
        for run in BeatBreaks.runs(of: beats) where run.count >= 2 {
            for section in Self.sections(of: beats[run]) {
                let interval = Self.line(through: beats[section]).interval
                guard interval > 0 else { continue }
                let fitted = 60 / interval
                let next = abs(fitted - bpm) < Self.sameBPM ? bpm : fitted
                if next == bpms.last { continue }
                starts.append(beats[section.lowerBound])
                bpms.append(next)
            }
        }
        if bpms.isEmpty {
            self.init(bpm: bpm)
        } else {
            self.init(starts: starts, bpms: bpms)
        }
    }

    private init(starts: [Double], bpms: [Double]) {
        self.starts = starts
        self.bpms = bpms
    }

    func bpm(at seconds: Double) -> Double {
        var low = 0, high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= seconds { low = mid } else { high = mid - 1 }
        }
        return bpms[low]
    }

    /// The same sections with every BPM times `factor`.
    func multiplied(by factor: Double) -> BeatTempos {
        BeatTempos(starts: starts, bpms: bpms.map { $0 * factor })
    }

    // MARK: Finding the sections

    /// Closer to the track's BPM than the readout shows.
    private static let sameBPM = 0.02
    /// How far beats usually lie off a steady tempo, in seconds: the steps of their times, and a
    /// player's hand.
    private static let usualDeviation = 0.015
    /// What another section costs, in squares of `usualDeviation`: it must bring its beats closer
    /// to a line by more. Lower follows a player's every push, higher runs over short changes.
    /// Tried on analyzed tracks: ones made to a click stay one section, and one that goes from 120
    /// to 105 to 128 BPM reads just that.
    private static let sectionCost = 12.0
    /// The most beats looked back at once, which keeps long mixes quick. Longer sections are put
    /// together afterwards.
    private static let longestLook = 128

    /// Splits `beats` where that costs least: the squares of how far they lie off their section's
    /// line, and `sectionCost` for each. Neighbors share the beat between them, so every gap
    /// belongs to one.
    private static func sections(of beats: ArraySlice<Double>) -> [ClosedRange<Int>] {
        let first = beats.startIndex, count = beats.count
        let scale = 1 / (usualDeviation * usualDeviation)
        var costs = [Double](repeating: .infinity, count: count)
        var previous = [Int](repeating: 0, count: count)
        costs[0] = 0
        beats.withUnsafeBufferPointer { times in
            for end in 1..<count {
                var line = Line()
                line.add(0)
                for start in stride(from: end - 1, through: max(0, end - longestLook), by: -1) {
                    line.add(times[start] - times[end])
                    let cost = line.squares * scale + sectionCost
                    // More beats only lie further off a line.
                    if cost >= costs[end] { break }
                    if costs[start] + cost < costs[end] {
                        costs[end] = costs[start] + cost
                        previous[end] = start
                    }
                }
            }
        }

        var sections: [ClosedRange<Int>] = []
        var end = count - 1
        while end > 0 {
            sections.append(first + previous[end]...first + end)
            end = previous[end]
        }
        // Back to front, so `popLast` gives them in order.
        var result: [ClosedRange<Int>] = []
        var squares: [Double] = []
        while let next = sections.popLast() {
            let own = line(through: beats[next]).squares * scale
            if let last = result.last, let lastSquares = squares.last {
                let whole = last.lowerBound...next.upperBound
                let together = line(through: beats[whole]).squares * scale
                if together <= lastSquares + own + sectionCost {
                    result[result.count - 1] = whole
                    squares[squares.count - 1] = together
                    continue
                }
            }
            result.append(next)
            squares.append(own)
        }
        return result
    }

    private static func line(through beats: ArraySlice<Double>) -> Line {
        var line = Line()
        guard let last = beats.last else { return line }
        for beat in beats.reversed() { line.add(beat - last) }
        return line
    }

    /// The straight line nearest to beats added from the last back, each `time` measured from the
    /// last: small numbers, so rounding does not blur them deep into a long mix.
    private struct Line {
        private var count = 0.0
        private var times = 0.0
        private var timeSquares = 0.0
        private var products = 0.0

        mutating func add(_ time: Double) {
            products -= count * time
            count += 1
            times += time
            timeSquares += time * time
        }

        private var covariance: Double { products + (count - 1) / 2 * times }
        private var variance: Double { count * (count * count - 1) / 12 }

        /// Seconds from one beat to the next; 0 with fewer than two.
        var interval: Double { count >= 2 ? covariance / variance : 0 }
        /// The sum of the squares of how far the beats lie off the line.
        var squares: Double {
            guard count > 2 else { return 0 }
            return max(0, timeSquares - times * times / count - covariance * covariance / variance)
        }
    }
}

/// Where a track's beats pause: a gap much longer than the ones beside it, where the analysis
/// found no beat. A slower part is none, as its gaps are all long.
enum BeatBreaks {
    /// Longer than this many of the gaps beside it.
    private static let ratio = 1.5

    /// Whether the gap after the beat at `index` is a break.
    static func isBreak(after index: Int, in beats: [Double]) -> Bool {
        let gap = beats[index + 1] - beats[index]
        let before = index > 0 ? beats[index] - beats[index - 1] : 0
        let after = index + 2 < beats.count ? beats[index + 2] - beats[index + 1] : 0
        let beside = max(before, after)
        return beside > 0 && gap > beside * ratio
    }

    /// The beats between breaks, in order.
    static func runs(of beats: [Double]) -> [Range<Int>] {
        guard !beats.isEmpty else { return [] }
        var runs: [Range<Int>] = []
        var start = 0
        for index in 0..<(beats.count - 1) where isBreak(after: index, in: beats) {
            runs.append(start..<index + 1)
            start = index + 1
        }
        runs.append(start..<beats.count)
        return runs
    }
}
