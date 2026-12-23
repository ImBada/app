import Accelerate
import CoreGraphics
import Foundation

/// The distance from each texel to the nearest edge of a drawing, negative
/// inside, top row first (Felzenszwalb and Huttenlocher, "Distance Transforms
/// of Sampled Functions", 2012). Edges sit where the coverage crosses a half,
/// so they stay smooth between texels.
struct FXDistanceField {
    let width: Int
    let height: Int
    private(set) var values: [Float]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        values = [Float](repeating: 0, count: width * height)
    }

    /// In texels, from what `draw` paints white. Without ink, every distance is `far`.
    init(width: Int, height: Int, draw: (CGContext) -> Void) {
        self.init(width: width, height: height)
        var coverage = [UInt8](repeating: 0, count: width * height)
        coverage.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.setShouldSmoothFonts(false)
            draw(context)
        }
        // Squared distances to the ink, and to the gaps in it.
        var outside = [Float](repeating: Self.unknown, count: values.count)
        var inside = [Float](repeating: 0, count: values.count)
        for index in coverage.indices where coverage[index] > 0 {
            let edge = 0.5 - Float(coverage[index]) / 255
            outside[index] = edge > 0 ? edge * edge : 0
            inside[index] = coverage[index] == 255 ? Self.unknown : edge < 0 ? edge * edge : 0
        }
        Self.transform(&outside, width: width, height: height)
        Self.transform(&inside, width: width, height: height)
        for index in values.indices {
            values[index] = min(outside[index].squareRoot(), Self.far) - min(inside[index].squareRoot(), Self.far)
        }
    }

    /// Past every size drawn, and within a half float.
    static let far: Float = 10_000
    private static let unknown: Float = 1e20

    mutating func scale(by factor: Float) {
        vDSP.multiply(factor, values, result: &values)
    }

    mutating func set(_ value: Float, x: Int, y: Int) {
        values[y * width + x] = value
    }

    /// Copies `field` in with its top left at (`x`, `y`).
    mutating func place(_ field: FXDistanceField, x: Int, y: Int) {
        for row in 0..<field.height {
            let start = (y + row) * width + x
            values.replaceSubrange(start..<start + field.width,
                                   with: field.values[row * field.width..<(row + 1) * field.width])
        }
    }

    /// Each texel the mean of `factor` × `factor` of this one's, fewer at the right and bottom edges.
    func reduced(by factor: Int) -> FXDistanceField {
        var small = FXDistanceField(width: (width + factor - 1) / factor, height: (height + factor - 1) / factor)
        for y in 0..<small.height {
            let rows = y * factor..<min((y + 1) * factor, height)
            for x in 0..<small.width {
                let columns = x * factor..<min((x + 1) * factor, width)
                var sum: Float = 0
                for row in rows { for column in columns { sum += values[row * width + column] } }
                small.values[y * small.width + x] = sum / Float(rows.count * columns.count)
            }
        }
        return small
    }

    /// Close to a Gaussian blur: three means over `radius` texels on each side, along rows and
    /// columns. The edges go on outside. A straight edge stays where it is, as the distance
    /// to it is a slope, and only creases and corners soften.
    mutating func soften(radius: Int) {
        for _ in 0..<3 {
            values = Self.means(values, count: width, lines: height, radius: radius)
            values = Self.means(values, count: height, lines: width, radius: radius)
        }
    }

    /// Of every line, which come out as columns.
    private static func means(_ values: [Float], count: Int, lines: Int, radius: Int) -> [Float] {
        var result = [Float](repeating: 0, count: values.count)
        for line in 0..<lines {
            let start = line * count
            func value(_ i: Int) -> Float { values[start + min(max(i, 0), count - 1)] }
            var sum: Float = 0
            for i in -radius...radius { sum += value(i) }
            for i in 0..<count {
                result[i * lines + line] = sum / Float(2 * radius + 1)
                sum += value(i + radius + 1) - value(i - radius)
            }
        }
        return result
    }

    /// For an `r16Float` texture. `Float16` does not exist on Intel.
    func halfFloats() -> [UInt16] {
        var source = values
        var halves = [UInt16](repeating: 0, count: values.count)
        source.withUnsafeMutableBytes { from in
            halves.withUnsafeMutableBytes { to in
                var input = vImage_Buffer(data: from.baseAddress, height: vImagePixelCount(height),
                                          width: vImagePixelCount(width), rowBytes: width * 4)
                var output = vImage_Buffer(data: to.baseAddress, height: vImagePixelCount(height),
                                           width: vImagePixelCount(width), rowBytes: width * 2)
                vImageConvert_PlanarFtoPlanar16F(&input, &output, 0)
            }
        }
        return halves
    }

    /// Down each column, then along each row, all columns or rows at once.
    private static func transform(_ squares: inout [Float], width: Int, height: Int) {
        squares.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let base = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: width) { x in
                lower(base + x, count: height, stride: width)
            }
            DispatchQueue.concurrentPerform(iterations: height) { y in
                lower(base + y * width, count: width, stride: 1)
            }
        }
    }

    /// Replaces each value with the least, over all i, of the value at i plus
    /// the squared distance to i: the lower envelope of a parabola at each i.
    private static func lower(_ values: UnsafeMutablePointer<Float>, count: Int, stride: Int) {
        withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * count + 1) { floats in
            withUnsafeTemporaryAllocation(of: Int.self, capacity: count) { vertices in
                let source = floats.baseAddress!
                // Where each parabola of the envelope takes over from the one before it.
                let starts = source + count
                let at = vertices.baseAddress!
                var known = false
                for i in 0..<count {
                    source[i] = values[i * stride]
                    known = known || source[i] < unknown
                }
                guard known else { return }
                var last = 0
                at[0] = 0
                starts[0] = -.infinity
                starts[1] = .infinity
                for q in 1..<count {
                    var start: Float
                    repeat {
                        let r = at[last]
                        start = ((source[q] - source[r]) + Float(q * q - r * r)) / Float(2 * (q - r))
                        if start > starts[last] { break }
                        last -= 1
                    } while last >= 0
                    last += 1
                    at[last] = q
                    starts[last] = start
                    starts[last + 1] = .infinity
                }
                var k = 0
                for q in 0..<count {
                    while starts[k + 1] < Float(q) { k += 1 }
                    let r = at[k]
                    values[q * stride] = source[r] + Float((q - r) * (q - r))
                }
            }
        }
    }
}
