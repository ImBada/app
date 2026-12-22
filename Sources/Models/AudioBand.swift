import Foundation
import simd

/// The part of a track's sound a control reacts to (#131), split as the waveform's bands are.
enum AudioBand: Int, CaseIterable, Sendable {
    /// Below 250 Hz: kicks and bass.
    case low
    /// 250 Hz–4 kHz: snares, claps and voices.
    case mid
    /// Above 4 kHz: hi-hats and cymbals.
    case high
    /// The three together, each counting alike, so the bass does not drown the others out.
    case all
}

/// How fast a level falls back after a hit. It rises at once.
enum AudioFall: String, CaseIterable, Sendable {
    case fast, medium, slow

    /// The time in which it falls to about a third.
    var seconds: Double {
        switch self {
        case .fast: return 0.07
        case .medium: return 0.18
        case .slow: return 0.6
        }
    }

    var title: String {
        switch self {
        case .fast: return "Fast"
        case .medium: return "Medium"
        case .slow: return "Slow"
        }
    }
}

/// How loud each band of a track gets, so that its own loud parts read as 1 however the track is
/// mixed: a quiet recording and a loud master move a control alike, and hi-hats move one as far
/// as kicks do.
struct AudioBandScale: Sendable {
    /// The share of the track that is louder than what reads as 1.
    static let loudShare = 0.005
    /// Below this a band is noise and stays low rather than being blown up to full: −60 dBFS, and
    /// 40 dB under the track's loudest band.
    static let floor: Float = 0.001
    static let relativeFloor: Float = 0.01

    /// 1 over each band's loud level.
    private let gains: SIMD3<Float>
    private let allGain: Float

    /// Nil for a track without sound.
    init?(_ bins: ArraySlice<WaveformDetail.Bin>) {
        let loud = Self.loudLevels(bins)
        let loudest = loud.max()
        guard loudest >= Self.floor else { return nil }
        self.init(bins, loud: loud, floor: max(Self.floor, loudest * Self.relativeFloor))
    }

    /// For what a microphone just heard, in any order. When even its loudest band is under
    /// `quietest` it is a quiet room.
    init(_ bins: ArraySlice<WaveformDetail.Bin>, quietest: Float) {
        let loud = Self.loudLevels(bins)
        self.init(bins, loud: loud, floor: max(quietest, loud.max() * Self.relativeFloor))
    }

    private init(_ bins: ArraySlice<WaveformDetail.Bin>, loud: SIMD3<Float>, floor: Float) {
        let gains = 1 / simd_max(loud, SIMD3(repeating: floor))
        self.gains = gains
        // The same for the three together, in steps of a 256th of their most.
        var together = [Int](repeating: 0, count: 257)
        for bin in bins { together[Int(Self.together(bin, gains) * 256)] += 1 }
        let level = Self.loudest(together, of: bins.count) ?? 256
        // Where one band is as loud as it gets, the three are at least 1/√3 together. Less is a
        // quiet room.
        allGain = min(256 / Float(max(level, 1)), 1.75)
    }

    /// Each band's loud level: the share of the bins `loudShare` says is louder.
    private static func loudLevels(_ bins: ArraySlice<WaveformDetail.Bin>) -> SIMD3<Float> {
        var counts = [[Int]](repeating: [Int](repeating: 0, count: 256), count: 3)
        for bin in bins {
            counts[0][Int(bin.low)] += 1
            counts[1][Int(bin.mid)] += 1
            counts[2][Int(bin.high)] += 1
        }
        let levels = counts.map { counts in loudest(counts, of: bins.count).map { amplitudes[$0] } ?? 0 }
        return SIMD3(levels[0], levels[1], levels[2])
    }

    /// The step above which `loudShare` of the `total` counted bins lie.
    private static func loudest(_ counts: [Int], of total: Int) -> Int? {
        let louder = max(1, Int(Double(total) * loudShare))
        var count = 0
        return counts.indices.reversed().first { count += counts[$0]; return count >= louder }
    }

    /// This scale, but at most `factor` times as sensitive as `last`, so that what is heard after
    /// something louder comes up bit by bit.
    func risen(from last: AudioBandScale, atMost factor: Float) -> AudioBandScale {
        AudioBandScale(gains: simd_min(gains, last.gains * factor), allGain: min(allGain, last.allGain * factor))
    }

    private init(gains: SIMD3<Float>, allGain: Float) {
        self.gains = gains
        self.allGain = allGain
    }

    /// The band's level in the bin, 0…1.
    func level(_ band: AudioBand, in bin: WaveformDetail.Bin) -> Float {
        switch band {
        case .low: return min(1, Self.amplitudes[Int(bin.low)] * gains.x)
        case .mid: return min(1, Self.amplitudes[Int(bin.mid)] * gains.y)
        case .high: return min(1, Self.amplitudes[Int(bin.high)] * gains.z)
        case .all: return min(1, Self.together(bin, gains) * allGain)
        }
    }

    private static func together(_ bin: WaveformDetail.Bin, _ gains: SIMD3<Float>) -> Float {
        let levels = simd_min(SIMD3(amplitudes[Int(bin.low)], amplitudes[Int(bin.mid)], amplitudes[Int(bin.high)]) * gains,
                              SIMD3(repeating: 1))
        return ((levels * levels).sum() / 3).squareRoot()
    }

    /// `BandLevel.amplitude` of every stored level.
    private static let amplitudes = (0...255).map { BandLevel.amplitude(UInt8($0)) }
}

/// The sound at one moment, read once a frame for every control that reacts to it.
struct AudioReading: Sendable {
    enum Sound: Sendable {
        /// The place in a deck's track that is heard then, and how fast the track plays; below 0
        /// backwards.
        case track(WaveformDetail, seconds: Double, speed: Double)
        /// What the microphone heard last.
        case live(LiveSoundLevels.Levels)
    }

    let sound: Sound
    /// How long ago the sound stopped, 0 while it plays.
    var silence: Double = 0

    /// The band's level, 0…1: at once as high as each hit, then falling back over `fall`.
    func level(_ band: AudioBand, fall: AudioFall) -> Float {
        let level: Float
        switch sound {
        case .track(let track, let seconds, let speed):
            level = track.level(band, at: seconds, fall: fall.seconds, speed: speed)
        case .live(let levels):
            level = levels.level(band, fall: fall)
        }
        let now = level * Float(exp(-max(0, silence) / fall.seconds))
        return now < WaveformDetail.quietLevel ? 0 : now
    }
}

extension AudioReading {
    init(track: WaveformDetail, seconds: Double, speed: Double = 1, silence: Double = 0) {
        self.init(sound: .track(track, seconds: seconds, speed: speed), silence: silence)
    }
}

extension WaveformDetail {
    /// A level under this has fallen back to 0.
    static let quietLevel: Float = 0.004
    /// Bins a level holds before it falls. A bin is shorter than a cycle of the bass, whose level
    /// would shake from bin to bin.
    private static let heldBins = 2

    /// The band's level `seconds` into the track, 0…1, falling to about a third in `fall` seconds
    /// at `speed` after each hit. It is worked out from the track alone, looking back over what
    /// played before, so every view agrees on it whenever and however often it draws.
    func level(_ band: AudioBand, at seconds: Double, fall: Double, speed: Double = 1) -> Float {
        guard let scale = bandScale, let first = levels.first, first.count > 0, seconds.isFinite, speed.isFinite,
              first.binDuration > 0 else { return 0 }
        let position = (seconds / first.binDuration).rounded(.down)
        guard position >= 0 || speed < 0, position < Double(first.count) || speed >= 0 else { return 0 }
        // Backwards, what played before comes after.
        let back = speed < 0 ? 1 : -1
        let pace = min(max(abs(speed), 0.05), 20)
        let decay = Float(exp(-first.binDuration / (pace * max(fall, 0.001))))
        var index = Int(min(max(position, 0), Double(first.count - 1)))
        // Past the end of the track its last sound falls on.
        var factor = Float(exp(-abs(position - Double(index)) * first.binDuration / (pace * max(fall, 0.001))))
        var level: Float = 0
        var held = Self.heldBins
        while index >= 0, index < first.count, factor > max(level, Self.quietLevel) {
            level = max(level, scale.level(band, in: bins[first.offset + index]) * factor)
            if held > 0 { held -= 1 } else { factor *= decay }
            index += back
        }
        return level < Self.quietLevel ? 0 : level
    }
}
