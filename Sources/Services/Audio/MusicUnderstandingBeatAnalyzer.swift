import AVFAudio
import CoreMedia
import Foundation
import MusicUnderstanding

/// Finds beats with the system's music analysis. The framework is weak-linked,
/// so the app still launches on systems before macOS 27.
@available(macOS 27.0, *)
struct MusicUnderstandingBeatAnalyzer: BeatAnalyzing {
    let name = "MusicUnderstanding"

    func analyze(_ audio: AnalysisAudio) async throws -> BeatAnalysis {
        let reader = Reader(audio: audio)
        let session = MusicUnderstandingSession(audioProvider: reader.buffers())
        let result = try await withTaskCancellationHandler {
            try await session.analyze(for: Set<AnalysisType>([AnalysisType.rhythm]))
        } onCancel: {
            reader.stop()
            Task { await session.cancel() }
        }
        try Task.checkCancellation()
        if let error = reader.failure { throw error }
        guard let rhythm = result.rhythm else { return BeatAnalysis(bpm: nil, beats: [], bars: []) }
        return BeatAnalysis(bpm: rhythm.beatsPerMinute.map(Double.init),
                            beats: rhythm.beats.map(\.seconds), bars: rhythm.bars.map(\.seconds))
    }

    /// Hands the analysis the audio a second at a time, copied from the shared
    /// PCM as it is asked for, so no second copy of the whole track is made.
    private final class Reader: @unchecked Sendable {
        private static let chunkFrames = 44_100
        private let audio: AnalysisAudio
        private let format: AVAudioFormat
        private let lock = NSLock()
        private var offset = 0
        private var stopped = false
        private var error: Error?

        init(audio: AnalysisAudio) {
            self.audio = audio
            format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: WaveformDetail.sampleRate,
                                   channels: 1, interleaved: false)!
        }

        /// Why the audio ended early, if it did.
        var failure: Error? {
            lock.withLock { error }
        }

        func stop() {
            lock.withLock { stopped = true }
        }

        func buffers() -> AsyncStream<AVReadOnlyAudioPCMBuffer> {
            AsyncStream(unfolding: { [self] in nextBuffer() })
        }

        private func nextBuffer() -> AVReadOnlyAudioPCMBuffer? {
            let range: Range<Int>? = lock.withLock {
                guard !stopped, error == nil, offset < audio.count else { return nil }
                let start = offset
                offset = min(start + Self.chunkFrames, audio.count)
                return start..<offset
            }
            guard let range else { return nil }
            do {
                return try AVReadOnlyAudioPCMBuffer(format: format, frameCapacity: range.count) { list in
                    let buffers = UnsafeMutableAudioBufferListPointer(list)
                    guard let data = buffers[0].mData else { return }
                    audio.copy(range, into: data.assumingMemoryBound(to: Float.self))
                    buffers[0].mDataByteSize = UInt32(range.count * MemoryLayout<Float>.size)
                }
            } catch {
                lock.withLock { self.error = error }
                return nil
            }
        }
    }
}
