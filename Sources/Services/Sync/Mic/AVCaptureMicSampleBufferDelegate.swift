import AVFoundation
import CoreMedia
import os

/// Converts and forwards the session's sample buffers. Its state is only
/// used on the sample-buffer queue, which calls it serially.
final class AVCaptureMicSampleBufferDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate,
    @unchecked Sendable {
    private let generation: UInt64
    private let synchronizationClock: () -> CMClock?
    private let events: AVCaptureMicSessionEvents
    private let deliverBuffer: @Sendable (AVAudioPCMBuffer, AVAudioTime?) -> Void
    private let converter = MicCaptureSampleBufferConverter()
    /// The session's synchronization clock, which the timestamps are on.
    /// It exists only once the session runs, so it is read with the first
    /// buffer.
    private var clock: CMClock?
    private var didLogMissingClock = false
    private var didRecordFirstBuffer = false
    private var loggedFormat: MicCaptureSampleBufferConverter.SourceFormat?
    private var loggedFailure: MicCaptureSampleBufferConverter.ConversionError?

    /// `synchronizationClock` reads the session's clock; it must not keep
    /// the session alive.
    init(
        generation: UInt64,
        synchronizationClock: @escaping () -> CMClock?,
        events: AVCaptureMicSessionEvents,
        deliverBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime?) -> Void
    ) {
        self.generation = generation
        self.synchronizationClock = synchronizationClock
        self.events = events
        self.deliverBuffer = deliverBuffer
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        process(sampleBuffer)
    }

    /// Converts and delivers one sample buffer, and records the first one
    /// the open waits for.
    func process(_ sampleBuffer: CMSampleBuffer) {
        if clock == nil {
            clock = synchronizationClock()
            if clock == nil, !didLogMissingClock {
                didLogMissingClock = true
                MicCaptureLog.logger.notice("[gen \(self.generation, privacy: .public)] No synchronization clock yet; reading timestamps as host time")
            }
        }

        let result = converter.convert(sampleBuffer)
        if !didRecordFirstBuffer {
            // A format the converter cannot read fails the open; a buffer
            // without samples is skipped and the open waits for the next.
            switch result {
            case .success:
                didRecordFirstBuffer = true
                events.recordFirstBuffer(unusableReason: nil)
            case .failure(let error) where error.isFormatProblem:
                didRecordFirstBuffer = true
                events.recordFirstBuffer(unusableReason: error.description)
            case .failure:
                break
            }
        }

        switch result {
        case .success(let buffer):
            if let format = converter.sourceFormat, format != loggedFormat {
                loggedFormat = format
                MicCaptureLog.logger.notice("[gen \(self.generation, privacy: .public)] Capture format: \(format.description, privacy: .public); \(buffer.frameLength, privacy: .public) frames in this buffer")
            }
            let audioTime = MicCaptureTimestamp.audioTime(
                forPresentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                on: clock
            )
            deliverBuffer(buffer, audioTime)
        case .failure(let error):
            if error != loggedFailure {
                loggedFailure = error
                MicCaptureLog.logger.error("[gen \(self.generation, privacy: .public)] Dropped a sample buffer: \(error.description, privacy: .public)")
            }
        }
    }
}

enum MicCaptureTimestamp {
    /// The host time of a capture presentation time. Capture timestamps are
    /// on the session's synchronization clock, an audio device clock that
    /// drifts from host time by the device's clock error (about 4 µs per
    /// second on the built-in microphone), so they are converted through
    /// that clock. Without a clock the time is read as host time directly.
    /// nil for a time that has no host time.
    static func audioTime(forPresentationTime presentationTime: CMTime, on clock: CMClockOrTimebase?) -> AVAudioTime? {
        guard presentationTime.isValid, presentationTime.isNumeric else { return nil }
        let hostTime = clock.map {
            CMSyncConvertTime(presentationTime, from: $0, to: CMClockGetHostTimeClock())
        } ?? presentationTime
        guard hostTime.isValid, hostTime.isNumeric, hostTime.seconds > 0 else { return nil }
        return AVAudioTime(hostTime: CMClockConvertHostTimeToSystemUnits(hostTime))
    }
}
