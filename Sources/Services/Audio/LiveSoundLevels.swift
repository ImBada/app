import AVFoundation
import os
import QuartzCore
import simd

/// The microphone's band levels (#131), measured as it sends audio, with the waveform's bands and
/// bins. There is no telling what comes, so a level cannot be looked up ahead as a deck's is: each
/// reading is what was heard last. Audio arrives on the capture's queue; any thread reads the
/// levels, which are three numbers per band by then.
final class LiveSoundLevels: @unchecked Sendable {
    /// Every band's level at one moment, for each `AudioFall`.
    struct Levels: Sendable {
        /// Low, Mid, High and All, in `AudioBand`'s order.
        fileprivate(set) var fast = SIMD4<Float>()
        fileprivate(set) var medium = SIMD4<Float>()
        fileprivate(set) var slow = SIMD4<Float>()

        func level(_ band: AudioBand, fall: AudioFall) -> Float {
            switch fall {
            case .fast: return fast[band.rawValue]
            case .medium: return medium[band.rawValue]
            case .slow: return slow[band.rawValue]
            }
        }
    }

    /// How much of what was just heard says how loud each band gets: a level reads as 1 where it is
    /// about as loud as the loudest parts of this long.
    static let loudnessMemory: Double = 20
    /// Quieter than this reads low instead of being blown up to full, so that the noise of a quiet
    /// room moves nothing: −46 dBFS.
    static let quietest: Float = 0.005
    /// How fast the levels of a sound that got quieter come back up, as a factor a second: 3 dB.
    /// A louder one reads as 1 at once.
    static let gainRise: Double = 1.41
    /// Audio comes in pieces, some devices' long ones. After this long without any it has stopped.
    static let longestPiece: Double = 0.15
    /// Below this is a microphone's offset and rumble.
    private static let lowestFrequency: Double = 20
    /// How often the loudness is worked out again, in bins: every 0.2 s.
    private static let scaleInterval = 32

    private struct Published {
        var levels = Levels()
        /// When they were heard, in `CACurrentMediaTime` seconds.
        var time: CFTimeInterval = -.infinity
    }

    private let published = OSAllocatedUnfairLock(initialState: Published())

    /// Held while audio is added. One capture's queue adds it at a time, but the next capture may
    /// begin while the last one's final piece is still being added.
    private let measuring = NSLock()
    /// When the capture that sends the audio began, which tells one from the next.
    private var captureStart: CFTimeInterval?
    private var filter = AudioBandFilter(rate: WaveformDetail.sampleRate, floor: lowestFrequency)
    /// Samples short of a bin.
    private var rest: [Float] = []
    /// The bins of `loudnessMemory`, the oldest at `oldest` once they are all there.
    private var bins: [WaveformDetail.Bin] = []
    private var oldest = 0
    private var binsUntilScale = 0
    private var scale: AudioBandScale?
    /// The levels of the last two bins, which hold before they fall, and of each fall what fell
    /// from the ones before.
    private var held: (SIMD4<Float>, SIMD4<Float>) = (.zero, .zero)
    private var falling = Levels()

    private static let memoryBins = Int(loudnessMemory / WaveformDetail.baseBinDuration)
    private static let decays = AudioFall.allCases.map { Float(exp(-WaveformDetail.baseBinDuration / $0.seconds)) }

    /// Mono audio at `WaveformDetail.sampleRate`, as MicCaptureService sends it, from the capture
    /// that began at `captureStart`; nil if that is over already.
    func add(_ buffer: AVAudioPCMBuffer, captureStart: CFTimeInterval?) {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        add(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)), at: CACurrentMediaTime(),
            captureStart: captureStart)
    }

    func add(_ samples: UnsafeBufferPointer<Float>, at time: CFTimeInterval, captureStart: CFTimeInterval?) {
        measuring.lock()
        defer { measuring.unlock() }
        if let captureStart, captureStart != self.captureStart {
            self.captureStart = captureStart
            forgetLoudness()
            cutOff()
        }
        let silence = time - published.withLock { $0.time } - Self.longestPiece
        if silence > 0 {
            fall(for: silence)
            cutOff()
        }
        rest.append(contentsOf: samples)
        let hop = WaveformDetail.baseHop
        let ready = rest.count / hop * hop
        if ready > 0 {
            rest.withUnsafeBufferPointer { rest in
                filter?.measure(UnsafeBufferPointer(rebasing: rest[..<ready]), hop: hop) { _, meanSquares in
                    add(meanSquares)
                }
            }
            rest.removeFirst(ready)
        }
        let levels = self.levels
        published.withLock { $0 = Published(levels: levels, time: time) }
    }

    /// The highest of what is held and what fell.
    private var levels: Levels {
        var levels = falling
        let top = simd_max(held.0, held.1)
        levels.fast = simd_max(levels.fast, top)
        levels.medium = simd_max(levels.medium, top)
        levels.slow = simd_max(levels.slow, top)
        return levels
    }

    /// When audio last came; −∞ before any did.
    var lastHeardAt: CFTimeInterval { published.withLock { $0.time } }

    /// What is heard at `time` (`CACurrentMediaTime` seconds): the latest levels, falling once
    /// audio stopped coming.
    func reading(at time: CFTimeInterval) -> AudioReading? {
        let last = published.withLock { $0 }
        let silence = max(0, time - last.time - Self.longestPiece)
        guard silence < FXAudioListener.longestFall else { return nil }
        return AudioReading(sound: .live(last.levels), silence: silence)
    }

    /// Another capture may be another microphone: how loud the last one was says nothing about it.
    /// The levels fall on from where they are.
    private func forgetLoudness() {
        bins.removeAll(keepingCapacity: true)
        oldest = 0
        binsUntilScale = 0
        scale = nil
    }

    /// What was heard before does not run on into the audio that comes next, which would be a hit.
    private func cutOff() {
        filter = AudioBandFilter(rate: WaveformDetail.sampleRate, floor: Self.lowestFrequency)
        rest.removeAll(keepingCapacity: true)
    }

    /// The levels go on from where they fell to (`reading(at:)`) in the time no audio came.
    private func fall(for silence: Double) {
        falling = levels
        held = (.zero, .zero)
        falling.fast *= Float(exp(-silence / AudioFall.fast.seconds))
        falling.medium *= Float(exp(-silence / AudioFall.medium.seconds))
        falling.slow *= Float(exp(-silence / AudioFall.slow.seconds))
    }

    private func add(_ meanSquares: SIMD3<Float>) {
        let bin = WaveformDetail.Bin(peak: 0, rms: 0, low: BandLevel.encode(meanSquare: meanSquares.x),
                                     mid: BandLevel.encode(meanSquare: meanSquares.y),
                                     high: BandLevel.encode(meanSquare: meanSquares.z))
        if bins.count < Self.memoryBins {
            bins.append(bin)
        } else {
            bins[oldest] = bin
            oldest = (oldest + 1) % bins.count
        }
        if binsUntilScale == 0 {
            binsUntilScale = Self.scaleInterval
            let next = AudioBandScale(bins[...], quietest: Self.quietest)
            let rise = Float(pow(Self.gainRise, Double(Self.scaleInterval) * WaveformDetail.baseBinDuration))
            scale = scale.map { next.risen(from: $0, atMost: rise) } ?? next
        }
        binsUntilScale -= 1
        guard let scale else { return }
        // As `WaveformDetail.level` looks back: a bin and the next two keep its level, then it falls.
        falling.fast = simd_max(falling.fast * Self.decays[0], held.0)
        falling.medium = simd_max(falling.medium * Self.decays[1], held.0)
        falling.slow = simd_max(falling.slow * Self.decays[2], held.0)
        held = (held.1, SIMD4(scale.level(.low, in: bin), scale.level(.mid, in: bin),
                              scale.level(.high, in: bin), scale.level(.all, in: bin)))
    }
}
