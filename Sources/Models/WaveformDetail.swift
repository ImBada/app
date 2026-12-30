import Foundation

/// The deck strip's waveform: bins at a fixed hop through the audio, at several levels of detail.
/// Level 0 has a bin every `baseHop` samples (about 172 a second); each level after it merges
/// `reduction` bins of the one before, so a zoomed-out strip reads few bins per pixel.
/// A web video's waveform, which only has its fixed number of peaks, has levels without RMS.
final class WaveformDetail: Sendable {
    /// Bump whenever the analysis or the file layout changes, so cached detail
    /// written by an older version is analyzed again.
    static let formatVersion: UInt32 = 1
    static let sampleRate: Double = 44_100
    static let baseHop = 256
    static let reduction = 4
    static let levelCount = 4
    /// Seconds a bin of a file's level 0 covers.
    static let baseBinDuration = Double(baseHop) / sampleRate

    /// One bin as the shader reads it: 8 bytes. `peak` and `rms` are the shader's `half` values,
    /// kept as their bits because Swift has no `Float16` on Intel Macs.
    struct Bin: Equatable {
        /// The largest |sample|, 0…1.
        var peak: UInt16
        /// 0 in a waveform without RMS.
        var rms: UInt16
        /// Band levels from `BandLevel.encode`: below 250 Hz, 250 Hz–4 kHz, above 4 kHz.
        var low: UInt8
        var mid: UInt8
        var high: UInt8
        var reserved: UInt8 = 0

        static let silent = Bin(peak: 0, rms: 0, low: 0, mid: 0, high: 0)

        /// `value` as half-float bits, rounded to nearest even.
        static func half(_ value: Float) -> UInt16 {
            #if arch(arm64)
            return Float16(value).bitPattern
            #else
            let bits = value.bitPattern
            let sign = UInt16(truncatingIfNeeded: (bits >> 16) & 0x8000)
            let exponent = Int((bits >> 23) & 0xFF)
            let mantissa = bits & 0x7F_FFFF
            if exponent == 0xFF { return sign | 0x7C00 | (mantissa != 0 ? 0x200 : 0) } // inf, NaN
            let halfExponent = exponent - 127 + 15
            if halfExponent >= 0x1F { return sign | 0x7C00 } // overflow
            // Normal: drop 13 mantissa bits. Subnormal: shift the full significand further.
            let significand = halfExponent > 0 ? mantissa : mantissa | 0x80_0000
            let shift = halfExponent > 0 ? UInt32(13) : UInt32(14 - halfExponent)
            if shift > 24 { return sign } // below half the smallest subnormal
            var result = (halfExponent > 0 ? UInt32(halfExponent) << 10 : 0) | (significand >> shift)
            let remainder = significand & ((1 << shift) - 1)
            let halfway = UInt32(1) << (shift - 1)
            // A carry into the exponent is right, up to infinity.
            if remainder > halfway || (remainder == halfway && result & 1 != 0) { result += 1 }
            return sign | UInt16(result)
            #endif
        }

        /// The value of half-float bits: 0 or more, and finite.
        static func value(half bits: UInt16) -> Float {
            let exponent = UInt32(bits >> 10), mantissa = UInt32(bits & 0x3FF)
            guard exponent > 0 else { return Float(mantissa) * 0x1p-24 } // subnormal
            return Float(bitPattern: (exponent + 112) << 23 | mantissa << 13)
        }
    }

    struct Level: Equatable {
        /// Seconds each bin covers.
        let binDuration: Double
        /// The level's first bin in `bins`.
        let offset: Int
        let count: Int
    }

    /// The seconds of audio the bins span.
    let duration: Double
    let levels: [Level]
    /// Every level's bins, finest level first.
    let bins: [Bin]
    /// The loudest sample, which normalizing scales to full height.
    let peak: Float
    let hasRMS: Bool
    /// What makes the bands' levels read 0…1, for effects that react to the sound (#131). Nil
    /// without sound, and for a waveform of peaks alone.
    let bandScale: AudioBandScale?

    init(duration: Double, levels: [Level], bins: [Bin], peak: Float, hasRMS: Bool) {
        self.duration = duration
        self.levels = levels
        self.bins = bins
        self.peak = peak
        self.hasRMS = hasRMS
        bandScale = hasRMS ? levels.first.flatMap { AudioBandScale(bins[$0.offset..<$0.offset + $0.count]) } : nil
    }

    /// Builds the levels from per-bin values of level 0, each `binDuration` long.
    /// `meanSquares` and the band arrays hold mean squares; all arrays have the same count.
    convenience init?(duration: Double, peaks: [Float], meanSquares: [Float],
                      low: [Float], mid: [Float], high: [Float],
                      binDuration baseBinDuration: Double = baseBinDuration, hasRMS: Bool = true,
                      maxLevels: Int = levelCount) {
        let count = peaks.count
        guard count > 0, meanSquares.count == count, low.count == count,
              mid.count == count, high.count == count else { return nil }
        let (levels, bins) = Self.merged(peaks: peaks, meanSquares: meanSquares, low: low, mid: mid, high: high,
                                         binDuration: baseBinDuration, maxLevels: maxLevels)
        self.init(duration: duration, levels: levels, bins: bins, peak: peaks.max() ?? 0, hasRMS: hasRMS)
    }

    /// The levels from per-bin values of level 0, and their bins.
    private static func merged(peaks: [Float], meanSquares: [Float], low: [Float], mid: [Float], high: [Float],
                               binDuration baseBinDuration: Double, maxLevels: Int) -> ([Level], [Bin]) {
        var levels: [Level] = []
        var bins: [Bin] = []
        bins.reserveCapacity(peaks.count + peaks.count / 3 + levelCount)
        var level = (peaks: peaks, meanSquares: meanSquares, low: low, mid: mid, high: high)
        var binDuration = baseBinDuration
        for index in 0..<maxLevels {
            let levelCount = level.peaks.count
            levels.append(Level(binDuration: binDuration, offset: bins.count, count: levelCount))
            for i in 0..<levelCount {
                bins.append(Bin(
                    peak: Bin.half(min(level.peaks[i], 1)),
                    rms: Bin.half(min(level.meanSquares[i].squareRoot(), 1)),
                    low: BandLevel.encode(meanSquare: level.low[i]),
                    mid: BandLevel.encode(meanSquare: level.mid[i]),
                    high: BandLevel.encode(meanSquare: level.high[i])
                ))
            }
            guard index + 1 < maxLevels, levelCount > 1 else { break }
            level = (reduced(level.peaks, by: max), reduced(level.meanSquares, by: +, average: true),
                     reduced(level.low, by: +, average: true), reduced(level.mid, by: +, average: true),
                     reduced(level.high, by: +, average: true))
            binDuration *= Double(reduction)
        }
        return (levels, bins)
    }

    /// The bins for a smooth waveform (`AppSettings.smoothWaveform`), in the same levels: level 0
    /// smoothed as `WaveformSmoothing` says, and the others merged from it.
    ///
    /// A bin is shorter than a cycle of the bass, so the level swings from bin to bin with the
    /// sound wave itself: a comb of spikes a pixel or two wide, which shimmers as it scrolls.
    /// Peaks hold on between cycles, falling slowly, so a hit still rises at once.
    func smoothedBins() -> [Bin] {
        guard let first = levels.first, first.count > 0 else { return bins }
        let base = bins[first.offset..<first.offset + first.count]
        let kept = Float(exp(-first.binDuration / WaveformSmoothing.peakFall))
        var held: Float = 0
        let peaks = Self.blurred(base.map { bin -> Float in
            held = max(Bin.value(half: bin.peak), held * kept)
            return held
        }, sigma: WaveformSmoothing.peakBlur / first.binDuration)
        func power(_ value: (Bin) -> Float) -> [Float] {
            Self.blurred(base.map(value), sigma: WaveformSmoothing.powerBlur / first.binDuration)
        }
        // The wider blur would bring the RMS out of the peaks ahead of a hit.
        let meanSquares = zip(power { bin in
            let value = Bin.value(half: bin.rms)
            return value * value
        }, peaks).map { min($0, $1 * $1) }
        var low = power { BandLevel.powers[Int($0.low)] }
        var mid = power { BandLevel.powers[Int($0.mid)] }
        var high = power { BandLevel.powers[Int($0.high)] }
        // Where the sound stops, a held peak outlasts the bands: it keeps the last color they gave
        // it, not that of the noise a lossy file leaves after a cut. A peak that sounds with no
        // band measured stays without one.
        for (i, bin) in base.enumerated().dropFirst()
        where peaks[i] > WaveformSmoothing.quietPeak && Bin.value(half: bin.peak) < WaveformSmoothing.quietPeak
            && max(low[i], mid[i], high[i]) < WaveformSmoothing.quietPeak * WaveformSmoothing.quietPeak {
            (low[i], mid[i], high[i]) = (low[i - 1], mid[i - 1], high[i - 1])
        }
        let (smoothedLevels, smoothed) = Self.merged(
            peaks: peaks, meanSquares: meanSquares,
            low: low, mid: mid, high: high, binDuration: first.binDuration, maxLevels: levels.count)
        // A damaged cache file can hold levels that do not follow from the first.
        return smoothedLevels == levels ? smoothed : bins
    }

    /// `values` under a Gaussian of `sigma` bins; past the ends, the end values go on.
    private static func blurred(_ values: [Float], sigma: Double) -> [Float] {
        let reach = Int((3 * sigma).rounded(.up))
        // Narrower than the bins, as with a long web video: nothing to blur.
        guard sigma > 0.25, let end = values.indices.last else { return values }
        let bell = (-reach...reach).map { Float(exp(-0.5 * pow(Double($0) / sigma, 2))) }
        let sum = bell.reduce(0, +)
        let weights = bell.map { $0 / sum }
        return values.indices.map { i in
            var value: Float = 0
            for (k, weight) in weights.enumerated() { value += weight * values[min(max(i + k - reach, 0), end)] }
            return value
        }
    }

    /// A web video's waveform: levels of its peaks, colored by its band ratios. A short
    /// clip's peaks are dense, so a zoomed-out pixel reads a coarser level as with a file;
    /// they go on down to a bin or two, so even a clip of a second fits the widest span.
    convenience init?(legacy waveform: WaveformData) {
        let count = waveform.samples.count
        let duration = waveform.duration
        guard count > 0, duration.isFinite, duration > 0 else { return nil }
        let hasBands = waveform.bands.count == count
        let peaks = waveform.samples.map { min(abs($0), 1) }
        var low = [Float](repeating: 0, count: count)
        var mid = low, high = low
        if hasBands {
            // The ratios say which band is loudest, not how loud: scale them by the peak.
            for i in 0..<count {
                let band = waveform.bands[i]
                low[i] = (band.low * peaks[i]) * (band.low * peaks[i])
                mid[i] = (band.mid * peaks[i]) * (band.mid * peaks[i])
                high[i] = (band.high * peaks[i]) * (band.high * peaks[i])
            }
        }
        self.init(duration: duration, peaks: peaks, meanSquares: [Float](repeating: 0, count: count),
                  low: low, mid: mid, high: high, binDuration: duration / Double(count), hasRMS: false,
                  maxLevels: 8)
    }

    private static func reduced(_ values: [Float], by combine: (Float, Float) -> Float,
                                average: Bool = false) -> [Float] {
        let count = (values.count + reduction - 1) / reduction
        var result = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let start = i * reduction
            let end = min(start + reduction, values.count)
            var value = values[start]
            for j in (start + 1)..<max(end, start + 1) { value = combine(value, values[j]) }
            result[i] = average ? value / Float(end - start) : value
        }
        return result
    }

    // MARK: Level choice

    /// The level a pixel covering `secondsPerPixel` reads, the coarser one it fades
    /// into, and how far (0…1). A level is read at 1–4 bins a pixel; finer than one
    /// bin a pixel, level 0 is interpolated. Near the top of a level's range it fades
    /// into the next, so zooming never switches levels in one frame.
    struct LevelChoice: Equatable {
        let level: Int
        let next: Int
        let blend: Double
    }

    func levelChoice(secondsPerPixel: Double) -> LevelChoice {
        let last = levels.count - 1
        guard last > 0, let first = levels.first, secondsPerPixel > 0, first.binDuration > 0 else {
            return LevelChoice(level: 0, next: 0, blend: 0)
        }
        let position = log(secondsPerPixel / first.binDuration) / log(Double(Self.reduction))
        guard position > 0 else { return LevelChoice(level: 0, next: 0, blend: 0) }
        guard position < Double(last) else { return LevelChoice(level: last, next: last, blend: 0) }
        let level = Int(position)
        let fraction = position - Double(level)
        // smoothstep(0.75, 1, fraction)
        let t = min(max((fraction - 0.75) / 0.25, 0), 1)
        return LevelChoice(level: level, next: level + 1, blend: t * t * (3 - 2 * t))
    }

    // MARK: File

    private static let magic: UInt32 = 0x4457_4A56 // "VJWD"

    /// The binary cache file: a versioned header, the levels, then the bins.
    func encoded() -> Data {
        var data = Data()
        func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
        append(Self.magic.littleEndian)
        append(Self.formatVersion.littleEndian)
        append(duration.bitPattern.littleEndian)
        append(peak.bitPattern.littleEndian)
        append(UInt32(hasRMS ? 1 : 0).littleEndian)
        append(UInt32(levels.count).littleEndian)
        for level in levels {
            append(level.binDuration.bitPattern.littleEndian)
            append(UInt32(level.offset).littleEndian)
            append(UInt32(level.count).littleEndian)
        }
        append(UInt32(bins.count).littleEndian)
        bins.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    /// Nil for a file from another format version, or one that is cut short or inconsistent.
    static func decode(_ data: Data) -> WaveformDetail? {
        var cursor = 0
        func read<T: FixedWidthInteger>(_: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard cursor + size <= data.count else { return nil }
            var value: T = 0
            withUnsafeMutableBytes(of: &value) { data.copyBytes(to: $0, from: (data.startIndex + cursor)..<(data.startIndex + cursor + size)) }
            cursor += size
            return T(littleEndian: value)
        }
        guard read(UInt32.self) == magic, read(UInt32.self) == formatVersion,
              let durationBits = read(UInt64.self), let peakBits = read(UInt32.self),
              let rmsFlag = read(UInt32.self), let levelCount = read(UInt32.self),
              levelCount > 0, levelCount <= Self.levelCount else { return nil }
        var levels: [Level] = []
        for _ in 0..<levelCount {
            guard let binDuration = read(UInt64.self), let offset = read(UInt32.self),
                  let count = read(UInt32.self) else { return nil }
            levels.append(Level(binDuration: Double(bitPattern: binDuration), offset: Int(offset), count: Int(count)))
        }
        guard let binCount = read(UInt32.self).map(Int.init),
              data.count - cursor == binCount * MemoryLayout<Bin>.stride else { return nil }
        let duration = Double(bitPattern: durationBits)
        // Each level's bins cover what the analysis makes them cover; anything else is damage.
        guard duration.isFinite, duration > 0,
              levels.enumerated().allSatisfy({ index, level in
                  level.binDuration == baseBinDuration * pow(Double(reduction), Double(index))
                      && level.count > 0 && level.offset + level.count <= binCount
              }) else {
            return nil
        }
        var bins = [Bin](repeating: .silent, count: binCount)
        bins.withUnsafeMutableBytes { buffer in
            data.copyBytes(to: buffer, from: (data.startIndex + cursor)..<data.endIndex)
        }
        return WaveformDetail(duration: duration, levels: levels, bins: bins,
                              peak: Float(bitPattern: peakBits), hasRMS: rmsFlag != 0)
    }
}

/// How much a smooth waveform is smoothed, in seconds.
enum WaveformSmoothing {
    /// A peak falls to about a third in this time: longer than a cycle of the bass.
    static let peakFall = 0.04
    /// The Gaussian over the peaks after that.
    static let peakBlur = 0.004
    /// The Gaussian over the RMS and the bands.
    static let powerBlur = 0.01
    /// A peak this low, 0…1, is hardly drawn.
    static let quietPeak: Float = 0.01
}

/// A band's mean square stored in a byte: −72 dBFS and below at 0, 0 dBFS at 255.
enum BandLevel {
    static let floorDecibels: Float = -72

    static func encode(meanSquare: Float) -> UInt8 {
        guard meanSquare > 0, meanSquare.isFinite else { return 0 }
        let decibels = 10 * log10(meanSquare)
        let level = (decibels - floorDecibels) / -floorDecibels
        return UInt8((min(max(level, 0), 1) * 255).rounded())
    }

    /// The band's RMS amplitude.
    static func amplitude(_ level: UInt8) -> Float {
        guard level > 0 else { return 0 }
        let decibels = Float(level) / 255 * -floorDecibels + floorDecibels
        return pow(10, decibels / 20)
    }

    /// The mean square of every stored level.
    static let powers = (0...255).map { level -> Float in
        let value = amplitude(UInt8(level))
        return value * value
    }
}

/// How much of the audio the deck strip shows, in seconds at 1×.
enum WaveformZoom {
    static let defaultsKey = "VJDeck.waveformZoomSeconds"
    /// The zoom before it was in seconds: the number of bars across the strip,
    /// out of 5000 for the whole track.
    static let legacyDefaultsKey = "VJDeck.waveformZoom"
    static let stops: [Double] = [2, 2.5, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30]
    static let defaultSeconds: Double = 10

    /// The stored zoom. An old bar count is read as for a four-minute track,
    /// where 200 bars showed about ten seconds.
    static func stored(in defaults: UserDefaults = .standard) -> Double {
        if let seconds = defaults.object(forKey: defaultsKey) as? Double { return nearestStop(seconds) }
        if let bars = defaults.object(forKey: legacyDefaultsKey) as? Int, bars > 0 {
            return nearestStop(Double(bars) * 240 / 5000)
        }
        return defaultSeconds
    }

    static func nearestStop(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return defaultSeconds }
        return stops.min { abs(log($0 / seconds)) < abs(log($1 / seconds)) } ?? defaultSeconds
    }

    /// The stop `steps` away; positive shows more seconds (zooms out).
    static func step(_ seconds: Double, by steps: Int) -> Double {
        let index = stops.firstIndex(of: nearestStop(seconds)) ?? 0
        return stops[min(max(index + steps, 0), stops.count - 1)]
    }

    static func label(_ seconds: Double) -> String {
        seconds == seconds.rounded() ? "\(Int(seconds))s" : String(format: "%.1fs", seconds)
    }
}

/// How the deck waveform is colored.
enum WaveformColorStyle: String, CaseIterable, Codable, Sendable {
    /// Bass, mids and highs each as their own envelope, overlaid: bass blue,
    /// mids amber, highs white. The default.
    case threeBand
    /// Bass red, mids green and highs blue: the band balance sets the hue at one
    /// perceived brightness, and loudness sets how bright it is.
    case energy
    /// The band balance straight into red, green and blue, like the look before
    /// levels. The bands are now measured as filtered power, not the loudest FFT
    /// bin, so broadband highs such as cymbals show bluer than they did.
    case classic

    static let defaultsKey = "waveformColorStyle"
    static let standard = WaveformColorStyle.threeBand

    /// The stored style, or the default when none is stored or it is unknown.
    static func stored(in defaults: UserDefaults = .standard) -> WaveformColorStyle {
        defaults.string(forKey: defaultsKey).flatMap(WaveformColorStyle.init(rawValue:)) ?? standard
    }

    var shaderValue: Int32 {
        switch self {
        case .energy: 0
        case .classic: 1
        case .threeBand: 2
        }
    }
}

/// Where the deck waveform's playhead sits across the strip.
enum WaveformPlayheadPosition: String, CaseIterable, Codable, Sendable {
    /// Toward the left, like a CDJ-3000: more of what is coming is in view. The default.
    case left
    /// In the middle, as much behind as ahead.
    case center

    static let defaultsKey = "waveformPlayheadPosition"
    static let standard = WaveformPlayheadPosition.left

    /// The stored position, or the default when none is stored or it is unknown.
    static func stored(in defaults: UserDefaults = .standard) -> WaveformPlayheadPosition {
        defaults.string(forKey: defaultsKey).flatMap(WaveformPlayheadPosition.init(rawValue:)) ?? standard
    }

    /// The playhead's distance from the strip's left edge, as a fraction of its width.
    var fraction: Double {
        switch self {
        case .left: 0.28
        case .center: 0.5
        }
    }
}
