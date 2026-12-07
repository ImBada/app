import AVFoundation
import CoreAudio
import CoreMedia

/// Turns capture sample buffers into mono Float32 buffers that hold
/// channel 0 at the source rate. One per capture, used serially. The output
/// buffer is reused, so each result is only valid until the next call.
final class MicCaptureSampleBufferConverter {
    struct SourceFormat: Equatable, CustomStringConvertible {
        let sampleRate: Double
        let channelCount: UInt32
        let isInterleaved: Bool

        var description: String {
            let layout = channelCount == 1 ? "" : isInterleaved ? " interleaved" : " non-interleaved"
            return "\(channelCount)ch @ \(sampleRate)Hz Float32\(layout)"
        }
    }

    enum ConversionError: Error, Equatable, CustomStringConvertible {
        case noFormatDescription
        case unsupportedFormat(String)
        case noAudioData(OSStatus)

        /// The buffer's format cannot be read, so later buffers cannot be
        /// either; `.noAudioData` concerns this buffer only.
        var isFormatProblem: Bool {
            switch self {
            case .noFormatDescription, .unsupportedFormat: return true
            case .noAudioData: return false
            }
        }

        var description: String {
            switch self {
            case .noFormatDescription: return "no audio format description"
            case .unsupportedFormat(let format): return "unsupported format \(format)"
            case .noAudioData(let status): return "no audio data (OSStatus \(status))"
            }
        }
    }

    /// Enough for any capture buffer seen so far (about 470 frames), so the
    /// output buffer is normally allocated once.
    private static let minimumFrameCapacity: AVAudioFrameCount = 4096

    /// The format of the last buffer converted.
    private(set) var sourceFormat: SourceFormat?
    private var outputBuffer: AVAudioPCMBuffer?
    private var bufferListStorage: UnsafeMutableRawPointer?
    private var bufferListCapacity = 0

    deinit {
        bufferListStorage?.deallocate()
    }

    func convert(_ sampleBuffer: CMSampleBuffer) -> Result<AVAudioPCMBuffer, ConversionError> {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return .failure(.noFormatDescription)
        }
        let asbd = description.pointee
        guard let format = Self.supportedFormat(asbd) else {
            return .failure(.unsupportedFormat(Self.summary(asbd)))
        }

        var bufferListSize = 0
        var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard status == noErr, bufferListSize > 0 else { return .failure(.noAudioData(status)) }

        let bufferList = reusableBufferList(byteCount: bufferListSize)
        var blockBuffer: CMBlockBuffer?
        status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: bufferList,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return .failure(.noAudioData(status)) }

        // The block buffer owns the samples the list points into.
        return withExtendedLifetime(blockBuffer) {
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            // Channel 0 is the first buffer: on its own when non-interleaved,
            // every `stride`-th sample when interleaved.
            guard let first = buffers.first, let data = first.mData else {
                return .failure(.noAudioData(noErr))
            }
            let stride = format.isInterleaved ? Int(format.channelCount) : 1
            let framesInBuffer = Int(first.mDataByteSize) / (stride * MemoryLayout<Float>.size)
            let frameCount = min(CMSampleBufferGetNumSamples(sampleBuffer), framesInBuffer)
            guard frameCount > 0,
                  let output = reusableOutputBuffer(sampleRate: format.sampleRate, frameCount: AVAudioFrameCount(frameCount)),
                  let destination = output.floatChannelData?[0] else {
                return .failure(.noAudioData(noErr))
            }

            let source = data.assumingMemoryBound(to: Float.self)
            if stride == 1 {
                destination.update(from: source, count: frameCount)
            } else {
                for frame in 0..<frameCount {
                    destination[frame] = source[frame * stride]
                }
            }
            output.frameLength = AVAudioFrameCount(frameCount)
            sourceFormat = format
            return .success(output)
        }
    }

    /// Native-endian, packed linear PCM Float32 only, which is what
    /// `AVCaptureSessionMicBackend.audioSettings` asks for.
    static func supportedFormat(_ asbd: AudioStreamBasicDescription) -> SourceFormat? {
        let flags = asbd.mFormatFlags
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              flags & kAudioFormatFlagIsFloat != 0,
              flags & kAudioFormatFlagIsBigEndian == 0,
              asbd.mBitsPerChannel == 32,
              asbd.mFramesPerPacket == 1,
              asbd.mChannelsPerFrame > 0,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0 else {
            return nil
        }
        let isInterleaved = flags & kAudioFormatFlagIsNonInterleaved == 0
        let samplesPerFrame = isInterleaved ? asbd.mChannelsPerFrame : 1
        guard asbd.mBytesPerFrame == samplesPerFrame * UInt32(MemoryLayout<Float>.size) else { return nil }
        return SourceFormat(
            sampleRate: asbd.mSampleRate,
            channelCount: asbd.mChannelsPerFrame,
            isInterleaved: isInterleaved
        )
    }

    private static func summary(_ asbd: AudioStreamBasicDescription) -> String {
        let id = asbd.mFormatID
        let bytes = [24, 16, 8, 0].map { UInt8((id >> $0) & 0xFF) }
        let formatID = bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
            ? String(decoding: bytes, as: UTF8.self)
            : String(format: "0x%08x", id)
        return "'\(formatID)' \(asbd.mSampleRate)Hz \(asbd.mChannelsPerFrame)ch \(asbd.mBitsPerChannel)bit flags 0x\(String(asbd.mFormatFlags, radix: 16)) \(asbd.mBytesPerFrame) bytes/frame"
    }

    private func reusableBufferList(byteCount: Int) -> UnsafeMutablePointer<AudioBufferList> {
        if byteCount > bufferListCapacity {
            bufferListStorage?.deallocate()
            bufferListStorage = UnsafeMutableRawPointer.allocate(
                byteCount: byteCount,
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            bufferListCapacity = byteCount
        }
        return bufferListStorage!.bindMemory(to: AudioBufferList.self, capacity: 1)
    }

    private func reusableOutputBuffer(sampleRate: Double, frameCount: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let outputBuffer,
           outputBuffer.format.sampleRate == sampleRate,
           outputBuffer.frameCapacity >= frameCount {
            return outputBuffer
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: max(frameCount, Self.minimumFrameCapacity)
              ) else {
            return nil
        }
        outputBuffer = buffer
        return buffer
    }
}
