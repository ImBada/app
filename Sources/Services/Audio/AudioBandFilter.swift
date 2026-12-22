import Accelerate
import simd

/// Splits audio into the waveform's bands with second-order filters, a block at a time: below
/// 250 Hz, from 250 Hz to 4 kHz and above 4 kHz.
struct AudioBandFilter {
    private var low: vDSP.Biquad<Float>
    private var mid: vDSP.Biquad<Float>
    private var high: vDSP.Biquad<Float>

    /// `floor` cuts what lies below it from the low band: a microphone's offset and rumble.
    init?(rate: Double, floor: Double? = nil) {
        let lowSections = (floor.map { [Self.highPass($0, rate)] } ?? []) + [Self.lowPass(250, rate)]
        guard let low = Self.filter(lowSections),
              let mid = Self.filter([Self.highPass(250, rate), Self.lowPass(4000, rate)]),
              let high = Self.filter([Self.highPass(4000, rate)]) else { return nil }
        self.low = low
        self.mid = mid
        self.high = high
    }

    /// Passes the mean squares of the low, mid and high bands in each `hop` samples of the block to
    /// `body`, with the hop's index.
    mutating func measure(_ block: UnsafeBufferPointer<Float>, hop: Int, _ body: (Int, SIMD3<Float>) -> Void) {
        guard !block.isEmpty else { return }
        low.apply(input: block).withUnsafeBufferPointer { low in
            mid.apply(input: block).withUnsafeBufferPointer { mid in
                high.apply(input: block).withUnsafeBufferPointer { high in
                    for offset in stride(from: 0, to: block.count, by: hop) {
                        let length = vDSP_Length(min(hop, block.count - offset))
                        var level = SIMD3<Float>()
                        vDSP_measqv(low.baseAddress! + offset, 1, &level.x, length)
                        vDSP_measqv(mid.baseAddress! + offset, 1, &level.y, length)
                        vDSP_measqv(high.baseAddress! + offset, 1, &level.z, length)
                        body(offset / hop, level)
                    }
                }
            }
        }
    }

    private static func filter(_ sections: [[Double]]) -> vDSP.Biquad<Float>? {
        vDSP.Biquad(coefficients: sections.flatMap { $0 }, channelCount: 1,
                    sectionCount: vDSP_Length(sections.count), ofType: Float.self)
    }

    /// Butterworth sections (Q = 1/√2) as vDSP takes them: b0, b1, b2, a1, a2 over a0.
    private static func lowPass(_ frequency: Double, _ rate: Double) -> [Double] {
        let w = 2 * Double.pi * frequency / rate
        let alpha = sin(w) / 2.squareRoot()
        let a0 = 1 + alpha
        return [(1 - cos(w)) / 2 / a0, (1 - cos(w)) / a0, (1 - cos(w)) / 2 / a0, -2 * cos(w) / a0, (1 - alpha) / a0]
    }

    private static func highPass(_ frequency: Double, _ rate: Double) -> [Double] {
        let w = 2 * Double.pi * frequency / rate
        let alpha = sin(w) / 2.squareRoot()
        let a0 = 1 + alpha
        return [(1 + cos(w)) / 2 / a0, -(1 + cos(w)) / a0, (1 + cos(w)) / 2 / a0, -2 * cos(w) / a0, (1 - alpha) / a0]
    }
}
