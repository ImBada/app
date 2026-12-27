import Foundation

/// Where a track's beats fall, to jump in it without losing the beat and to set points on beats.
///
/// The analysis's beat times come in steps of 10 to 20 ms. A jump that went by them would be off by
/// as much, so each beat is moved onto the line through the ones around it that share its tempo.
struct BeatPlaces: Sendable {
    /// Ascending, in seconds of the track's audio.
    let beats: [Double]
    /// The time from the beat at the same index to the next. Across a break it is that of the beats
    /// before it: the count goes on through the break, and starts anew on the beat after it.
    private let intervals: [Double]

    init?(_ grid: BeatGrid) {
        let beats = Self.smoothed(grid.beats, tempos: grid.tempos)
        guard beats.count >= 2 else { return nil }
        var intervals = zip(beats.dropFirst(), beats).map { $0 - $1 }
        for index in intervals.indices where BeatBreaks.isBreak(after: index, in: beats) {
            intervals[index] = 60 / grid.tempos.bpm(at: beats[index])
        }
        intervals.append(60 / grid.tempos.bpm(at: beats[beats.count - 1]))
        guard intervals.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        self.beats = beats
        self.intervals = intervals
    }

    /// How far `seconds` is from the last beat to the next, 0 up to 1.
    func phase(at seconds: Double) -> Double {
        let segment = segment(at: seconds)
        let beats = (seconds - segment.origin) / segment.interval
        return beats - beats.rounded(.down)
    }

    /// The time from one beat to the next at `seconds`.
    func interval(at seconds: Double) -> Double { segment(at: seconds).interval }

    /// The place nearest `target` that is as far from its beat as `playing` is from its own, so that a
    /// jump there goes on with the beat: up to half a beat off. Nil where `range` has no such place.
    func place(nearest target: Double, inStepWith playing: Double, in range: Range<Double>) -> Double? {
        let phase = phase(at: playing)
        let nearest = place(nearest: target, phase: phase)
        if range.contains(nearest) { return nearest }
        // One beat further in.
        let interval = interval(at: nearest)
        let inside = place(nearest: nearest < range.lowerBound ? nearest + interval : nearest - interval, phase: phase)
        return range.contains(inside) ? inside : nil
    }

    /// The beat nearest `seconds`. Nil before the first beat and after the last, where there is none to set a point on.
    func beat(nearest seconds: Double) -> Double? {
        guard seconds >= beats[0] - intervals[0] / 2,
              seconds <= beats[beats.count - 1] + intervals[beats.count - 1] / 2 else { return nil }
        return place(nearest: seconds, phase: 0)
    }

    // MARK: Between two beats

    /// From one beat to the next, before the first or after the last: beats `interval` apart, one of them at `origin`.
    private struct Segment {
        let origin: Double
        let interval: Double
        let range: Range<Double>
    }

    /// `index` is the beat it starts on, -1 before the first.
    private func segment(_ index: Int) -> Segment {
        if index < 0 { return Segment(origin: beats[0], interval: intervals[0], range: -.infinity..<beats[0]) }
        let end = index + 1 < beats.count ? beats[index + 1] : .infinity
        return Segment(origin: beats[index], interval: intervals[index], range: beats[index]..<end)
    }

    private func segmentIndex(at seconds: Double) -> Int {
        var low = 0, high = beats.count
        while low < high {
            let mid = (low + high) / 2
            if beats[mid] <= seconds { low = mid + 1 } else { high = mid }
        }
        return low - 1
    }

    private func segment(at seconds: Double) -> Segment { segment(segmentIndex(at: seconds)) }

    private func place(nearest target: Double, phase: Double) -> Double {
        let index = segmentIndex(at: target)
        var nearest = target
        var distance = Double.infinity
        for neighbor in max(-1, index - 1)...min(beats.count - 1, index + 1) {
            let segment = segment(neighbor)
            func beats(to seconds: Double) -> Double { (seconds - segment.origin) / segment.interval - phase }
            // The first and the last one in the segment, which leaves out its end.
            let first = beats(to: segment.range.lowerBound).rounded(.up)
            let last = beats(to: segment.range.upperBound).rounded(.up) - 1
            guard first <= last else { continue }
            let place = segment.origin + (min(last, max(first, beats(to: target).rounded())) + phase) * segment.interval
            if abs(place - target) < distance {
                nearest = place
                distance = abs(place - target)
            }
        }
        return nearest
    }

    // MARK: The beats without their steps

    /// How many beats on either side a beat is moved in line with.
    private static let reach = 8

    private static func smoothed(_ beats: [Double], tempos: BeatTempos) -> [Double] {
        var result = beats
        for run in BeatBreaks.runs(of: beats) {
            // Within a run too, only beats of one tempo lie on one line.
            var start = run.lowerBound
            while start < run.upperBound {
                let bpm = tempos.bpm(at: beats[start])
                var end = start + 1
                while end < run.upperBound, tempos.bpm(at: beats[end]) == bpm { end += 1 }
                for index in start..<end {
                    result[index] = onLine(beats, at: index, from: max(start, index - reach), to: min(end, index + reach + 1))
                }
                start = end
            }
        }
        // Where two lines meet, a beat may land on or past the next.
        for index in result.indices.dropFirst() where result[index] <= result[index - 1] { return beats }
        return result
    }

    /// Where the straight line nearest to the beats `from..<to` has the one at `index`.
    private static func onLine(_ beats: [Double], at index: Int, from: Int, to: Int) -> Double {
        let count = Double(to - from)
        guard count >= 3 else { return beats[index] }
        // From the beat itself, so that rounding does not blur it deep into a long mix.
        let origin = beats[index]
        let middle = Double(from + to - 1) / 2
        var sum = 0.0, products = 0.0
        for other in from..<to {
            sum += beats[other] - origin
            products += (Double(other) - middle) * (beats[other] - origin)
        }
        let slope = products / (count * (count * count - 1) / 12)
        return origin + sum / count + slope * (Double(index) - middle)
    }
}
