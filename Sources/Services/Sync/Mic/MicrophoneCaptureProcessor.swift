import AVFoundation
import os

// Auto Sync only needs a stable mono stream for recognition, so this uses
// lightweight linear interpolation instead of AVAudioConverter. It avoids
// device-specific converter setup failures, but is not playback-quality SRC.
private final class MicrophoneSampleRateConverter {
    private static let outputFramePadding: AVAudioFrameCount = 512

    private let sourceStep: Double
    private var nextSourceFramePosition: Double = 0
    private var previousInputSample: Float?
    private var outputSamples: [Float] = []

    init?(inputFormat: AVAudioFormat, targetSampleRate: Double, expectedInputFrameCapacity: AVAudioFrameCount) {
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0,
              targetSampleRate.isFinite, targetSampleRate > 0 else {
            return nil
        }

        self.sourceStep = inputFormat.sampleRate / targetSampleRate
        self.outputSamples.reserveCapacity(Int(Self.outputFrameCapacity(
            forInputFrames: expectedInputFrameCapacity,
            inputSampleRate: inputFormat.sampleRate,
            targetSampleRate: targetSampleRate
        )))
    }

    func convert(_ inputBuffer: AVAudioPCMBuffer, append: (UnsafeBufferPointer<Float>) -> Void) {
        let frameLength = Int(inputBuffer.frameLength)
        guard frameLength > 0, let channelData = inputBuffer.floatChannelData?[0] else { return }

        let inputSamples = UnsafeBufferPointer(start: channelData, count: frameLength)
        outputSamples.removeAll(keepingCapacity: true)

        while nextSourceFramePosition < Double(frameLength) {
            guard let sample = interpolatedSample(at: nextSourceFramePosition, in: inputSamples) else {
                break
            }
            outputSamples.append(sample)
            nextSourceFramePosition += sourceStep
        }

        nextSourceFramePosition -= Double(frameLength)
        previousInputSample = inputSamples[frameLength - 1]

        guard !outputSamples.isEmpty else { return }
        outputSamples.withUnsafeBufferPointer { append($0) }
    }

    private func interpolatedSample(at position: Double, in inputSamples: UnsafeBufferPointer<Float>) -> Float? {
        if position < 0 {
            guard let previousInputSample, let firstSample = inputSamples.first else { return nil }
            let fraction = min(max(position + 1, 0), 1)
            return Self.interpolate(previousInputSample, firstSample, fraction: fraction)
        }

        let lowerIndex = Int(position)
        guard lowerIndex < inputSamples.count else { return nil }

        let fraction = position - Double(lowerIndex)
        if lowerIndex + 1 < inputSamples.count {
            return Self.interpolate(inputSamples[lowerIndex], inputSamples[lowerIndex + 1], fraction: fraction)
        }

        return fraction == 0 ? inputSamples[lowerIndex] : nil
    }

    private static func interpolate(_ lower: Float, _ upper: Float, fraction: Double) -> Float {
        lower + (upper - lower) * Float(fraction)
    }

    private static func outputFrameCapacity(
        forInputFrames inputFrames: AVAudioFrameCount,
        inputSampleRate: Double,
        targetSampleRate: Double
    ) -> AVAudioFrameCount {
        let ratio = targetSampleRate / inputSampleRate
        let convertedFrames = Int(ceil(Double(inputFrames) * ratio))
        return AVAudioFrameCount(max(1, convertedFrames + Int(outputFramePadding)))
    }
}

/// One per capture, used only from that capture's buffer callback, which
/// the backend invokes serially.
final class MicrophoneCaptureProcessor: @unchecked Sendable {
    private static let sampleRateTolerance: Double = 0.5

    private let targetSampleRate: Double
    private let expectedInputFrameCapacity: AVAudioFrameCount
    private let outputFormat: AVAudioFormat
    private var converter: MicrophoneSampleRateConverter?
    private var converterSampleRate: Double?
    private var loggedSampleRate: Double?
    private var loggedChannelCount: AVAudioChannelCount?

    init(targetSampleRate: Double, expectedInputFrameCapacity: AVAudioFrameCount) {
        self.targetSampleRate = targetSampleRate
        self.expectedInputFrameCapacity = expectedInputFrameCapacity
        self.outputFormat = AVAudioFormat(
            standardFormatWithSampleRate: targetSampleRate,
            channels: 1
        )!
    }

    func process(
        _ buffer: AVAudioPCMBuffer,
        at audioTime: AVAudioTime?,
        deliver: (AVAudioPCMBuffer, AVAudioTime?) -> Void
    ) {
        let format = buffer.format
        guard format.sampleRate.isFinite, format.sampleRate > 0,
              format.channelCount > 0 else {
            return
        }

        if loggedChannelCount != format.channelCount ||
            loggedSampleRate.map({ abs($0 - format.sampleRate) >= Self.sampleRateTolerance }) ?? true {
            loggedChannelCount = format.channelCount
            loggedSampleRate = format.sampleRate
            MicCaptureLog.logger.notice("Capture buffer format: \(format.channelCount, privacy: .public)ch @ \(format.sampleRate, privacy: .public)Hz")
        }

        if abs(format.sampleRate - targetSampleRate) >= 0.5 {
            if converterSampleRate != format.sampleRate {
                converter = MicrophoneSampleRateConverter(
                    inputFormat: format,
                    targetSampleRate: targetSampleRate,
                    expectedInputFrameCapacity: expectedInputFrameCapacity
                )
                converterSampleRate = converter == nil ? nil : format.sampleRate
            }
            converter?.convert(buffer) { [outputFormat] convertedSamples in
                Self.deliverBuffer(
                    samples: convertedSamples,
                    format: outputFormat,
                    audioTime: audioTime.flatMap { Self.convertedAudioTime($0, targetSampleRate: targetSampleRate) },
                    deliver: deliver
                )
            }
            return
        }

        converter = nil
        converterSampleRate = nil
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channelData = buffer.floatChannelData?[0] else { return }
        Self.deliverBuffer(
            samples: UnsafeBufferPointer(start: channelData, count: frameCount),
            format: outputFormat,
            audioTime: audioTime.flatMap { Self.convertedAudioTime($0, targetSampleRate: targetSampleRate) },
            deliver: deliver
        )
    }

    private static func deliverBuffer(
        samples: UnsafeBufferPointer<Float>,
        format: AVAudioFormat,
        audioTime: AVAudioTime?,
        deliver: (AVAudioPCMBuffer, AVAudioTime?) -> Void
    ) {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(samples.count)
              ), let destination = buffer.floatChannelData?[0] else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        destination.update(from: samples.baseAddress!, count: samples.count)
        deliver(buffer, audioTime)
    }

    private static func convertedAudioTime(
        _ audioTime: AVAudioTime,
        targetSampleRate: Double
    ) -> AVAudioTime? {
        if audioTime.isHostTimeValid {
            return AVAudioTime(hostTime: audioTime.hostTime)
        }
        guard audioTime.isSampleTimeValid,
              audioTime.sampleRate.isFinite,
              audioTime.sampleRate > 0 else {
            return nil
        }
        let convertedSampleTime = AVAudioFramePosition(
            (Double(audioTime.sampleTime) * targetSampleRate / audioTime.sampleRate).rounded()
        )
        return AVAudioTime(sampleTime: convertedSampleTime, atRate: targetSampleRate)
    }
}
