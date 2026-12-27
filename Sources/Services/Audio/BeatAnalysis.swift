import Accelerate
import Foundation

/// What a beat analysis found in a track's audio, in seconds of it.
struct BeatAnalysis: Sendable {
    var bpm: Double?
    var beats: [Double]
    var bars: [Double]
}

/// Finds the beats in a track's 44.1 kHz mono.
protocol BeatAnalyzing: Sendable {
    /// Stored with each result.
    var name: String { get }
    func analyze(_ audio: AnalysisAudio) async throws -> BeatAnalysis
}

enum BeatAnalyzers {
    /// Whether this system has a music analysis. Without one no deck gets a beat grid, so what needs
    /// one does not show.
    static var isSupported: Bool {
        if #available(macOS 27.0, *) { return true }
        return false
    }

    /// The system's music analysis, on macOS 27 and later. Nil before it, where
    /// decks show no tempo or grid, and in tests, which give the waveform theirs.
    static let system: (any BeatAnalyzing)? = {
        #if VJDECK_TESTING
        return nil
        #else
        if #available(macOS 27.0, *) { return MusicUnderstandingBeatAnalyzer() }
        return nil
        #endif
    }()
}

enum BeatGridAnalysis {
    /// The record the waveform cache keeps for `audio`: its grid, or that it has
    /// no beat to draw.
    static func record(for audio: AnalysisAudio, analyzer: any BeatAnalyzing) async throws -> BeatGridRecord {
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        guard RhythmActivity.hasRhythm(audio) else {
            // A cancelled scan stops early and reads as no rhythm: that is no result to keep.
            try Task.checkCancellation()
            return .noRhythm(analyzer: analyzer.name, system: system)
        }
        try Task.checkCancellation()
        let analysis = try await analyzer.analyze(audio)
        try Task.checkCancellation()
        let record = BeatGridRecord(analyzer: analyzer.name, system: system, bpm: analysis.bpm,
                                    beats: analysis.beats, bars: analysis.bars)
        return BeatGrid(record) == nil ? .noRhythm(analyzer: analyzer.name, system: system) : record
    }
}

/// Whether audio has onsets to find beats in. The system's analysis gives a
/// tempo and beats for silence, a held tone and steady noise too (measured:
/// silence 40 BPM, a sine 40, noise 84–89). Their level hardly rises from one
/// moment to the next; music's keeps rising at each note and hit.
enum RhythmActivity {
    static let frameLength = 1024
    /// Quieter frames are silence: they do not count, and a sound rises from here.
    static let floorDecibels: Float = -70
    /// The least sounding audio to find a beat in: a click or two in silence has none.
    static let minimumSoundingSeconds = 2.0
    /// The least rise in level, in decibels per second of sounding audio.
    /// Measured: silence 0, a sine 1.8, steady noise 3, a chord pad 16,
    /// GarageBand demo songs 34–53, speech and a drum loop 120–130.
    static let minimumRise: Float = 10
    /// A jump in from silence counts no more than this.
    private static let maximumFrameRise: Float = 30

    struct Measurement: Equatable {
        var soundingSeconds: Double
        var risePerSecond: Float
    }

    static func hasRhythm(_ audio: AnalysisAudio) -> Bool {
        guard let measurement = measure(audio) else { return false }
        return measurement.soundingSeconds >= minimumSoundingSeconds && measurement.risePerSecond >= minimumRise
    }

    /// Nil when cancelled.
    static func measure(_ audio: AnalysisAudio) -> Measurement? {
        let count = audio.count
        let framesPerBlock = 256
        let blockLength = framesPerBlock * frameLength
        var block = [Float](repeating: 0, count: min(blockLength, max(count, 1)))
        var previous = floorDecibels
        var soundingFrames = 0
        var rise: Float = 0
        var start = 0
        while start + frameLength <= count {
            if Task.isCancelled { return nil }
            let end = min(start + blockLength, count)
            let frames = (end - start) / frameLength
            block.withUnsafeMutableBufferPointer { buffer in
                audio.copy(start..<(start + frames * frameLength), into: buffer.baseAddress!)
                for frame in 0..<frames {
                    var meanSquare: Float = 0
                    vDSP_measqv(buffer.baseAddress! + frame * frameLength, 1, &meanSquare, vDSP_Length(frameLength))
                    let level = 10 * log10(meanSquare + 1e-12)
                    if level >= floorDecibels {
                        soundingFrames += 1
                        rise += min(max(level - previous, 0), maximumFrameRise)
                    }
                    previous = max(level, floorDecibels)
                }
            }
            start += frames * frameLength
        }
        let frameSeconds = Double(frameLength) / WaveformDetail.sampleRate
        let soundingSeconds = Double(soundingFrames) * frameSeconds
        return Measurement(soundingSeconds: soundingSeconds,
                           risePerSecond: soundingFrames > 0 ? rise / Float(soundingSeconds) : 0)
    }
}
