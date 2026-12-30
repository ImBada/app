import Foundation

/// A shape drawn by hand in the automation settings: points across one period, each with how far
/// the line to the next one bends. Two points at the same place make a jump.
struct FXDrawnShape: Equatable, Sendable {
    struct Point: Equatable, Sendable {
        /// 0 at the period's start, 1 at its end.
        var x: Double
        /// 0 at the bottom, 1 at the top.
        var y: Double
        /// How far toward the next point's height the line is halfway there; 0.5 is straight.
        var bend = 0.5
    }

    /// At least two, in order: the first at 0 and the last at 1.
    private(set) var points: [Point]
    /// Where it moves from the set value unless the automation says otherwise: as the shape it was
    /// drawn over does.
    var move: FXAutomation.Move

    static let bendRange = 0.02...0.98
    /// Drawing adds no points past this many.
    static let pointLimit = 64
    /// How many a record may hold: a later build may allow more.
    private static let recordLimit = 1024

    /// Nil for points that are not a shape: out of order, not from 0 to 1, or off the graph.
    init?(_ points: [Point], move: FXAutomation.Move) {
        guard (2...Self.recordLimit).contains(points.count), points[0].x == 0, points[points.count - 1].x == 1,
              points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) && $0.bend.isFinite }),
              zip(points, points.dropFirst()).allSatisfy({ $0.x <= $1.x }) else { return nil }
        self.points = points.map { Point(x: $0.x, y: $0.y, bend: Self.clampedBend($0.bend)) }
        self.move = move
    }

    /// The points of a preset, to draw on from. Wave's stay within 1% of its cosine.
    init(_ shape: FXAutomation.Shape) {
        move = shape.move
        switch shape {
        case .wave:
            points = [Point(x: 0, y: 1, bend: 0.293), Point(x: 0.25, y: 0.5, bend: 0.707), Point(x: 0.5, y: 0, bend: 0.293),
                      Point(x: 0.75, y: 0.5, bend: 0.707), Point(x: 1, y: 1)]
        case .ramp:
            points = [Point(x: 0, y: 0), Point(x: 1, y: 1)]
        case .gate:
            points = [Point(x: 0, y: 1), Point(x: 0.5, y: 1), Point(x: 0.5, y: 0), Point(x: 1, y: 0)]
        case .pulse, .drawn, .random, .low, .mid, .high, .all:
            points = [Point(x: 0, y: 1, bend: 0.875), Point(x: 1, y: 0)]
        }
    }

    private static func clampedBend(_ bend: Double) -> Double { min(max(bend, bendRange.lowerBound), bendRange.upperBound) }

    // MARK: - Reading

    /// The height at `x`; after the jump where there is one.
    func height(at x: Double) -> Double {
        let index = segment(at: x)
        let from = points[index], to = points[index + 1]
        let width = to.x - from.x
        guard width > 0 else { return to.y }
        return from.y + (to.y - from.y) * Self.bent(min(max((x - from.x) / width, 0), 1), from.bend)
    }

    /// The number of the line at `x`, by the point it starts from.
    func segment(at x: Double) -> Int {
        // The last line that starts at or before `x`.
        var low = 0, high = points.count - 2
        while low < high {
            let middle = (low + high + 1) / 2
            if points[middle].x <= x { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// How far along a line's rise is at `t`, 0...1 of its width: a power curve through `bend`
    /// halfway, so Pulse's fall is one line.
    private static func bent(_ t: Double, _ bend: Double) -> Double {
        if bend == 0.5 { return t }
        return bend < 0.5 ? pow(t, log(bend) / log(0.5)) : 1 - pow(1 - t, log(1 - bend) / log(0.5))
    }

    /// The heights it moves through. A line never passes its ends.
    var heights: ClosedRange<Double> {
        let heights = points.map(\.y)
        return heights.min()!...heights.max()!
    }

    /// Whether the line from point `index` goes straight up or down.
    func isJump(_ index: Int) -> Bool { points[index].x == points[index + 1].x }

    // MARK: - Drawing

    /// The line at `x` cut in two, keeping its look: the bend left of `x`, and the point there with
    /// the bend right of it.
    private func cut(at x: Double) -> (left: Double, point: Point) {
        let from = points[segment(at: x)], to = points[segment(at: x) + 1]
        let y = height(at: x)
        func bend(_ left: Double, _ right: Double, _ start: Double, _ end: Double) -> Double {
            guard abs(end - start) > 0.001 else { return 0.5 }
            return Self.clampedBend((height(at: (left + right) / 2) - start) / (end - start))
        }
        return (bend(from.x, x, from.y, y), Point(x: x, y: y, bend: bend(x, to.x, y, to.y)))
    }

    /// Adds a point on the line at `x`; nil at an end of the line or with the most points there are.
    mutating func addPoint(at x: Double) -> Int? {
        let index = segment(at: x)
        guard points.count < Self.pointLimit, points[index].x < x, x < points[index + 1].x else { return nil }
        let (left, point) = cut(at: x)
        points[index].bend = left
        points.insert(point, at: index + 1)
        return index + 1
    }

    /// Moves a point, not past its neighbors. The first and last stay at the period's ends.
    mutating func movePoint(_ index: Int, to x: Double, _ y: Double) {
        points[index].y = min(max(y, 0), 1)
        guard index > 0, index < points.count - 1 else { return }
        points[index].x = min(max(x, points[index - 1].x), points[index + 1].x)
    }

    /// Moves a jump sideways, not past its neighbors. One at the period's ends stays.
    mutating func moveJump(_ index: Int, to x: Double) {
        guard index > 0, index + 2 < points.count else { return }
        let x = min(max(x, points[index - 1].x), points[index + 2].x)
        points[index].x = x
        points[index + 1].x = x
    }

    /// Bends the line from point `index` so its middle is `y` higher than now.
    mutating func bend(_ index: Int, by y: Double) {
        let rise = points[index + 1].y - points[index].y
        guard abs(rise) > 0.02 else { return }
        points[index].bend = Self.clampedBend(points[index].bend + y / rise)
    }

    /// Removes a point other than the first and last; a straight line takes its place.
    mutating func removePoint(_ index: Int) {
        guard index > 0, index < points.count - 1 else { return }
        points.remove(at: index)
        points[index - 1].bend = 0.5
    }

    /// Puts a line drawn by hand in the place of what it passes over, and leaves the rest. `stroke`
    /// is where the pointer went; going back over itself, the last pass counts.
    mutating func draw(_ stroke: [SIMD2<Double>]) {
        var line = Self.line(along: stroke)
        guard line.count >= 4 else { return }
        // Drawn up to an end, or as good as.
        if line[0].x < 0.02 { line[0].x = 0 }
        if line[line.count - 1].x > 0.98 { line[line.count - 1].x = 1 }
        // Or up to a jump: a sliver of the old shape would be left beside it.
        let jumps = points.indices.dropLast().filter(isJump).map { points[$0].x }
        if let jump = jumps.last(where: { $0 <= line[0].x }), line[0].x - jump < 0.02 { line[0].x = jump }
        if let jump = jumps.first(where: { $0 >= line[line.count - 1].x }), jump - line[line.count - 1].x < 0.02 {
            line[line.count - 1].x = jump
        }
        let start = line[0].x, end = line[line.count - 1].x
        // What stays on both sides, up to the near side of a jump there. It meets the drawn line
        // where it is close, or jumps to it.
        let near = 0.08
        var before: [Point] = [], after: [Point] = []
        if start > 0 {
            before = points.filter { $0.x < start }
            var height = height(at: start)
            if let point = points.first(where: { $0.x == start }) {
                height = point.y
            } else {
                before[before.count - 1].bend = cut(at: start).left
            }
            if abs(height - line[0].y) > near {
                before.append(Point(x: start, y: height))
            } else {
                line[0].y = height
            }
        }
        var bendAfter = 0.5
        if end < 1 {
            after = points.filter { $0.x > end }
            let point = points.last { $0.x == end } ?? cut(at: end).point
            if abs(point.y - line[line.count - 1].y) > near {
                after.insert(point, at: 0)
            } else {
                line[line.count - 1].y = point.y
                bendAfter = point.bend
            }
        }
        let count = max(8, min(40, Self.pointLimit - before.count - after.count))
        let jumped = Self.withJumps(line)
        // Jumps cannot be simplified: too many would leave a flat line.
        let hasRoom = zip(jumped, jumped.dropFirst()).filter { $0.x == $1.x }.count * 4 <= count
        var drawn = Self.simplified(Self.smoothed(hasRoom ? jumped : line), to: count)
        drawn[drawn.count - 1].bend = bendAfter
        points = before + drawn + after
        // Where a jump meets another at the same place, the height between them is never reached.
        for index in points.indices.dropFirst().dropLast().reversed()
        where points[index - 1].x == points[index].x && points[index].x == points[index + 1].x {
            points.remove(at: index)
        }
        // Many small strokes: the whole shape is drawn over with fewer points.
        if points.count > Self.pointLimit {
            points = Self.simplified((0...220).map { Point(x: Double($0) / 220, y: height(at: Double($0) / 220)) },
                                     to: Self.pointLimit * 3 / 4)
        }
    }

    /// A stroke's part drawn straight up or down, give or take the hand's shake, as one jump, which
    /// can be dragged sideways. The stroke's ends stay in place.
    private static func withJumps(_ line: [Point]) -> [Point] {
        var points: [Point] = []
        var index = 0
        while index < line.count {
            // At the period's ends a jump would never be seen.
            guard let (end, middle) = steepPart(of: line, from: index), index > 0 || end < line.count - 1,
                  index > 0 || line[0].x > 0, end < line.count - 1 || line[end].x < 1 else {
                points.append(line[index])
                index += 1
                continue
            }
            let x = index == 0 ? line[0].x : end == line.count - 1 ? line[end].x : middle
            points += [Point(x: x, y: line[index].y), Point(x: x, y: line[end].y)]
            // On from the point after, so a narrow spike keeps a width.
            index = end + 1
        }
        return points
    }

    /// The end and middle of a part that goes nearly straight up or down from `start`, with the
    /// few places where the hand turns into and out of it; nil for any other.
    private static func steepPart(of line: [Point], from start: Int) -> (end: Int, middle: Double)? {
        guard start + 1 < line.count else { return nil }
        let isUp = line[start + 1].y > line[start].y
        /// How far it goes the same way between two places.
        func rise(_ from: Int, _ to: Int) -> Double {
            (line[min(to, line.count - 1)].y - line[max(from, 0)].y) * (isUp ? 1 : -1)
        }
        func isSteep(_ index: Int) -> Bool { rise(index, index + 1) > 0.04 }
        func isTurning(_ index: Int) -> Bool { rise(index, index + 1) > 0.005 }
        var first = start
        while first < start + 6, !isSteep(first), isTurning(first) { first += 1 }
        // A turn has a beginning; a slope that leads here stays one.
        guard isSteep(first), first == start || !isTurning(start - 1) else { return nil }
        var last = first + 1, index = last
        while index < line.count, rise(index - 1, index) >= 0, (line[index].x - line[first].x) * steps < 4.5 {
            if isSteep(index - 1) { last = index }
            index += 1
        }
        // How far the line goes on the same way beside it, and how far it turns back.
        let height = rise(first, last), width = (line[last].x - line[first].x) * steps
        func before(_ places: Int, _ way: Double) -> Double { (1...places).map { way * rise(first - $0, first) }.max() ?? 0 }
        func after(_ places: Int, _ way: Double) -> Double { (1...places).map { way * rise(last, last + $0) }.max() ?? 0 }
        // Too low, or a piece of a wider slope.
        guard height > max(steep, 0.07 * width), max(before(4, 1), after(4, 1)) < height / 4 else { return nil }
        // Or a side of a bump, which turns back at once, or of a wave, which does so on both sides.
        // Where the stroke ends before that, the other side tells. A pulse stays level for a while
        // and a decay turns back slowly. A narrow spike may turn back.
        if width >= 2.5 {
            let isBump = max(before(7, -1), after(7, -1)) > 0.6 * height
            let isWave = min(before(9, -1), after(9, -1)) > 0.2 * height
                || first < 9 && after(9, -1) > 0.6 * height || last + 9 >= line.count && before(9, -1) > 0.6 * height
            if isBump || isWave { return nil }
        }
        var end = last
        while end < last + 6, isTurning(end) { end += 1 }
        return (isTurning(end) ? last : end, (line[first].x + line[last].x) / 2)
    }

    /// How many places across the period a stroke is read at.
    private static let steps = 220.0
    /// A height difference between two of them that is meant.
    private static let steep = 0.15

    /// The stroke as heights at even places.
    private static func line(along stroke: [SIMD2<Double>]) -> [Point] {
        var heights: [Int: Double] = [:]
        for (index, to) in stroke.enumerated() {
            let from = stroke[max(0, index - 1)]
            let count = max(1, Int((abs(to.x - from.x) * steps).rounded(.up)))
            for step in 1...count {
                let place = from + (to - from) * (Double(step) / Double(count))
                heights[Int((min(max(place.x, 0), 1) * steps).rounded())] = min(max(place.y, 0), 1)
            }
        }
        // A hand that ends a line straight down slips back a little: what it passed first, just
        // outside the stroke's end, is not kept.
        if let end = stroke.last, let first = heights.keys.min(), let last = heights.keys.max(), last - first > 15 {
            let end = Int((min(max(end.x, 0), 1) * steps).rounded())
            heights = heights.filter { last - end < 6 ? $0.key <= end : end - first < 6 ? $0.key >= end : true }
            // It reached the graph's end before that: its last height goes on to there.
            let near = Int(steps * 0.02)
            if last - end < 6, last >= Int(steps) - near { heights[Int(steps)] = heights[end] }
            if end - first < 6, first <= near { heights[0] = heights[end] }
        }
        return heights.sorted { $0.key < $1.key }.map { Point(x: Double($0.key) / steps, y: $0.value) }
    }

    /// The hand's shake smoothed a little, but for the jumps.
    private static func smoothed(_ line: [Point]) -> [Point] {
        line.indices.map { index in
            let before = line[max(0, index - 1)].y, after = line[min(line.count - 1, index + 1)].y
            var point = line[index]
            if abs(before - point.y) <= steep, abs(after - point.y) <= steep {
                point.y = (before + 2 * point.y + after) / 4
            }
            return point
        }
    }

    /// A line as at most `count` points.
    private static func simplified(_ line: [Point], to count: Int) -> [Point] {
        var tolerance = 0.02
        var simple = simplified(line[...], tolerance)
        while simple.count > count {
            tolerance *= 1.4
            simple = simplified(line[...], tolerance)
        }
        return simple
    }

    /// The fewest of a line's points that stay within `tolerance` of its height (Ramer–Douglas–Peucker).
    private static func simplified(_ line: ArraySlice<Point>, _ tolerance: Double) -> [Point] {
        guard let first = line.first, let last = line.last, line.count > 2 else { return Array(line) }
        var farthest = line.startIndex, distance = 0.0
        for index in line.indices.dropFirst().dropLast() {
            let straight = first.y + (last.y - first.y) * (line[index].x - first.x) / (last.x - first.x)
            let off = abs(line[index].y - straight)
            if off > distance { (farthest, distance) = (index, off) }
        }
        guard distance > tolerance else { return [first, last] }
        return simplified(line[...farthest], tolerance).dropLast() + simplified(line[farthest...], tolerance)
    }
}

extension FXDrawnShape: Codable {
    private enum CodingKeys: String, CodingKey { case points, move }

    /// Points as [x, y] or [x, y, bend]. Ones that are not a shape fail, so the record is kept as read.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let records = try container.decode([[Double]].self, forKey: .points)
        let points = records.compactMap { record in
            (2...3).contains(record.count) ? Point(x: record[0], y: record[1], bend: record.count > 2 ? record[2] : 0.5) : nil
        }
        guard points.count == records.count,
              let shape = Self(points, move: try container.decodeIfPresent(FXAutomation.Move.self, forKey: .move) ?? .up) else {
            throw DecodingError.dataCorruptedError(forKey: .points, in: container, debugDescription: "Not a shape")
        }
        self = shape
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(points.map { $0.bend == 0.5 ? [$0.x, $0.y] : [$0.x, $0.y, $0.bend] }, forKey: .points)
        try container.encode(move, forKey: .move)
    }
}
