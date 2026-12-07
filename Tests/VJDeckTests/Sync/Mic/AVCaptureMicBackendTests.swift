import AVFoundation
import CoreMedia
import XCTest

/// The parts of the AVCaptureSession microphone backend that need no capture
/// device: sample buffer conversion, timestamps, the requested format, the
/// start deadline, the restart decision and default input forwarding.
/// Opening a real microphone is checked by hand.
final class AVCaptureMicBackendTests: XCTestCase {
    private typealias Converter = MicCaptureSampleBufferConverter
    private typealias Status = AVCaptureSessionMicBackend.SessionStatus

    // MARK: - Sample buffer conversion

    func testMonoBufferIsCopiedInBothLayouts() throws {
        let samples = Self.ramp(count: 470, scale: 0.001)
        for interleaved in [true, false] {
            let converter = Converter()
            let sampleBuffer = try makeFloatSampleBuffer(channels: [samples], interleaved: interleaved)

            let buffer = try converter.convert(sampleBuffer).get()

            XCTAssertEqual(Self.channel0(of: buffer), samples, "interleaved \(interleaved)")
            XCTAssertEqual(buffer.format.channelCount, 1)
            XCTAssertEqual(buffer.format.sampleRate, 44_100)
            XCTAssertEqual(buffer.format.commonFormat, .pcmFormatFloat32)
            XCTAssertEqual(converter.sourceFormat?.channelCount, 1)
        }
    }

    func testStereoInterleavedBufferKeepsChannel0() throws {
        let left = Self.ramp(count: 455, scale: 0.001)
        let right = left.map { -$0 - 0.5 }
        let converter = Converter()

        let buffer = try converter.convert(makeFloatSampleBuffer(channels: [left, right], interleaved: true)).get()

        XCTAssertEqual(Self.channel0(of: buffer), left)
        XCTAssertEqual(buffer.format.channelCount, 1)
        XCTAssertEqual(
            converter.sourceFormat,
            Converter.SourceFormat(sampleRate: 44_100, channelCount: 2, isInterleaved: true)
        )
    }

    func testStereoNonInterleavedBufferKeepsChannel0() throws {
        let left = Self.ramp(count: 455, scale: 0.001)
        let right = left.map { -$0 - 0.5 }
        let converter = Converter()

        let buffer = try converter.convert(makeFloatSampleBuffer(channels: [left, right], interleaved: false)).get()

        XCTAssertEqual(Self.channel0(of: buffer), left)
        XCTAssertEqual(
            converter.sourceFormat,
            Converter.SourceFormat(sampleRate: 44_100, channelCount: 2, isInterleaved: false)
        )
    }

    /// Interfaces with more inputs, such as a four-input audio interface.
    func testFourChannelBufferKeepsChannel0() throws {
        let first = Self.ramp(count: 256, scale: 0.002)
        let others = (1...3).map { channel in first.map { $0 + Float(channel) } }
        for interleaved in [true, false] {
            let converter = Converter()
            let sampleBuffer = try makeFloatSampleBuffer(channels: [first] + others, interleaved: interleaved)

            let buffer = try converter.convert(sampleBuffer).get()

            XCTAssertEqual(Self.channel0(of: buffer), first, "interleaved \(interleaved)")
            XCTAssertEqual(converter.sourceFormat?.channelCount, 4)
        }
    }

    func testOutputBufferIsReusedUntilRateOrSizeNeedsAnother() throws {
        let converter = Converter()
        let first = try converter.convert(makeFloatSampleBuffer(channels: [Self.ramp(count: 470, scale: 0.001)])).get()

        let shorter = Self.ramp(count: 455, scale: 0.002)
        let second = try converter.convert(makeFloatSampleBuffer(channels: [shorter])).get()
        XCTAssertTrue(second === first, "same rate and room enough: reused")
        XCTAssertEqual(Self.channel0(of: second), shorter)

        let at48k = Self.ramp(count: 512, scale: 0.003)
        let third = try converter.convert(makeFloatSampleBuffer(channels: [at48k], sampleRate: 48_000)).get()
        XCTAssertFalse(third === first)
        XCTAssertEqual(third.format.sampleRate, 48_000)
        XCTAssertEqual(Self.channel0(of: third), at48k)

        let long = Self.ramp(count: 6_000, scale: 0.0001)
        let fourth = try converter.convert(makeFloatSampleBuffer(channels: [long], sampleRate: 48_000)).get()
        XCTAssertFalse(fourth === third)
        XCTAssertGreaterThanOrEqual(fourth.frameCapacity, 6_000)
        XCTAssertEqual(Self.channel0(of: fourth), long)
    }

    func testUnsupportedFormatsAreRejected() throws {
        let int16 = AudioStreamBasicDescription(
            mSampleRate: 44_100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var float64 = Self.floatDescription(sampleRate: 44_100, channels: 1, interleaved: true)
        float64.mBitsPerChannel = 64
        float64.mBytesPerFrame = 8
        float64.mBytesPerPacket = 8
        var bigEndian = Self.floatDescription(sampleRate: 44_100, channels: 1, interleaved: true)
        bigEndian.mFormatFlags |= kAudioFormatFlagIsBigEndian

        for description in [int16, float64, bigEndian] {
            let bytes = [UInt8](repeating: 0, count: Int(description.mBytesPerFrame) * 64)
            let sampleBuffer = try makeSampleBuffer(description: description, buffers: [bytes], frameCount: 64)
            guard case .failure(.unsupportedFormat) = Converter().convert(sampleBuffer) else {
                return XCTFail("Expected \(description) to be rejected")
            }
        }

        // Float32 whose frame size does not match a packed layout.
        var padded = Self.floatDescription(sampleRate: 44_100, channels: 2, interleaved: true)
        padded.mBytesPerFrame = 12
        XCTAssertNil(Converter.supportedFormat(padded))
        XCTAssertNotNil(Converter.supportedFormat(Self.floatDescription(sampleRate: 44_100, channels: 2, interleaved: true)))
    }

    // MARK: - Timestamps

    func testTimestampOnTheHostClockIsThatHostTime() throws {
        let hostClock = CMClockGetHostTimeClock()
        let presentationTime = CMClockGetTime(hostClock)

        let audioTime = try XCTUnwrap(MicCaptureTimestamp.audioTime(forPresentationTime: presentationTime, on: hostClock))

        XCTAssertTrue(audioTime.isHostTimeValid)
        XCTAssertEqual(
            AVAudioTime.seconds(forHostTime: audioTime.hostTime),
            presentationTime.seconds,
            accuracy: 1e-6
        )
    }

    /// A timebase stands in for the session's device clock: it is offset
    /// from host time and runs 40 ppm fast, so a time 100 s after its anchor
    /// is 4 ms less than 100 s after it in host time.
    func testTimestampIsConvertedThroughTheDeviceClock() throws {
        let hostClock = CMClockGetHostTimeClock()
        var timebase: CMTimebase?
        XCTAssertEqual(CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: hostClock, timebaseOut: &timebase), noErr)
        let deviceClock = try XCTUnwrap(timebase)
        let anchorHostTime = CMClockGetTime(hostClock)
        let anchorDeviceTime = CMTime(seconds: 1_000, preferredTimescale: 1_000_000_000)
        XCTAssertEqual(
            CMTimebaseSetRateAndAnchorTime(deviceClock, rate: 1.00004, anchorTime: anchorDeviceTime, immediateSourceTime: anchorHostTime),
            noErr
        )

        let presentationTime = CMTimeAdd(anchorDeviceTime, CMTime(seconds: 100, preferredTimescale: 1_000_000_000))
        let audioTime = try XCTUnwrap(MicCaptureTimestamp.audioTime(forPresentationTime: presentationTime, on: deviceClock))

        XCTAssertEqual(
            AVAudioTime.seconds(forHostTime: audioTime.hostTime) - anchorHostTime.seconds,
            100 / 1.00004,
            accuracy: 1e-6
        )
    }

    func testTimestampWithoutClockIsReadAsHostTime() throws {
        // Host ticks read from the system clock come back as the same ticks.
        let ticks = mach_absolute_time()
        let fromTicks = try XCTUnwrap(MicCaptureTimestamp.audioTime(
            forPresentationTime: CMClockMakeHostTimeFromSystemUnits(ticks),
            on: nil
        ))
        // CMTime counts nanoseconds; a tick is 41.7 ns on Apple silicon.
        XCTAssertEqual(Double(fromTicks.hostTime), Double(ticks), accuracy: 1)

        // A time in seconds becomes the host time AVAudioTime gives it.
        let fromSeconds = try XCTUnwrap(MicCaptureTimestamp.audioTime(
            forPresentationTime: CMTime(seconds: 1234.5, preferredTimescale: 1_000_000_000),
            on: nil
        ))
        XCTAssertEqual(Double(fromSeconds.hostTime), Double(AVAudioTime.hostTime(forSeconds: 1234.5)), accuracy: 1)
        XCTAssertEqual(AVAudioTime.seconds(forHostTime: fromSeconds.hostTime), 1234.5, accuracy: 1e-6)
    }

    func testTimestampWithoutHostTimeIsNil() {
        let hostClock = CMClockGetHostTimeClock()
        XCTAssertNil(MicCaptureTimestamp.audioTime(forPresentationTime: .invalid, on: hostClock))
        XCTAssertNil(MicCaptureTimestamp.audioTime(forPresentationTime: .indefinite, on: hostClock))
        XCTAssertNil(MicCaptureTimestamp.audioTime(forPresentationTime: CMTime(seconds: -1, preferredTimescale: 1_000), on: nil))
    }

    // MARK: - Requested format

    func testAudioSettingsAskForFloat32AtTheAnalysisRateWithTheDeviceChannels() {
        let settings = AVCaptureSessionMicBackend.audioSettings

        XCTAssertEqual((settings[AVFormatIDKey] as? NSNumber)?.uint32Value, kAudioFormatLinearPCM)
        XCTAssertEqual((settings[AVSampleRateKey] as? NSNumber)?.doubleValue, 44_100)
        XCTAssertEqual((settings[AVSampleRateKey] as? NSNumber)?.doubleValue, MicCaptureService.targetSampleRate)
        XCTAssertEqual((settings[AVLinearPCMIsFloatKey] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((settings[AVLinearPCMBitDepthKey] as? NSNumber)?.intValue, 32)
        XCTAssertEqual((settings[AVLinearPCMIsNonInterleaved] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((settings[AVLinearPCMIsBigEndianKey] as? NSNumber)?.boolValue, false)
        XCTAssertNil(settings[AVNumberOfChannelsKey], "one channel would mix the device's channels down")
        XCTAssertEqual(settings.count, 6)
    }

    // MARK: - Start deadline

    /// The open stops waiting a little before the service's start timeout,
    /// and the system default lookup leaves time to start the fallback.
    func testOpenGivesUpBeforeTheStartDeadline() {
        let deadline: UInt64 = 10_000_000_000
        let margin = UInt64(AVCaptureSessionMicBackend.deadlineMargin * 1_000_000_000)
        let reserve = UInt64(AVCaptureSessionMicBackend.fallbackStartReserve * 1_000_000_000)

        // Room to close the session after giving up: stopRunning() takes
        // tens of milliseconds, more on a Bluetooth headset.
        XCTAssertGreaterThanOrEqual(AVCaptureSessionMicBackend.deadlineMargin, 1)
        XCTAssertEqual(AVCaptureSessionMicBackend.giveUpTime(startDeadline: deadline), deadline - margin)
        XCTAssertEqual(
            AVCaptureSessionMicBackend.giveUpTime(startDeadline: deadline, reserving: AVCaptureSessionMicBackend.fallbackStartReserve),
            deadline - margin - reserve
        )
        XCTAssertEqual(AVCaptureSessionMicBackend.giveUpTime(startDeadline: margin / 2), 0)
    }

    /// The open reports no audio on its own only with at least
    /// `minimumFirstBufferWait` to wait; otherwise the service times out.
    func testFirstBufferWaitEndsBeforeTheStartDeadlineOrIsLeftToTheService() {
        let second: UInt64 = 1_000_000_000
        let deadline = 10 * second
        let giveUp = AVCaptureSessionMicBackend.giveUpTime(startDeadline: deadline)
        let minimumWait = UInt64(AVCaptureSessionMicBackend.minimumFirstBufferWait * 1_000_000_000)

        XCTAssertEqual(
            AVCaptureSessionMicBackend.firstBufferDeadline(startDeadline: deadline, startRunningEnded: 2 * second),
            giveUp
        )
        XCTAssertEqual(
            AVCaptureSessionMicBackend.firstBufferDeadline(startDeadline: deadline, startRunningEnded: giveUp - minimumWait),
            giveUp
        )
        XCTAssertNil(AVCaptureSessionMicBackend.firstBufferDeadline(
            startDeadline: deadline,
            startRunningEnded: giveUp - minimumWait + 1
        ))
        XCTAssertNil(AVCaptureSessionMicBackend.firstBufferDeadline(startDeadline: deadline, startRunningEnded: deadline))
    }

    // MARK: - Device lookup

    func testSelectedDeviceIsFoundOnceAVFoundationListsIt() throws {
        let world = LookupWorld(coreAudio: ["usb"], listedFrom: ["usb": 0.3])
        let outcome = try world.lookup.wait(for: .selected(uid: "usb"), until: world.seconds(5), generation: 1, isCurrent: { true })

        guard case .found(let device, let uid) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(device, "usb")
        XCTAssertEqual(uid, "usb")
        XCTAssertEqual(world.elapsed, 0.3, accuracy: 0.051)
    }

    func testSelectedDeviceThatAVFoundationNeverListsWaitsUntilTheDeadline() throws {
        let world = LookupWorld(coreAudio: ["usb"], listedFrom: [:])
        let outcome = try world.lookup.wait(for: .selected(uid: "usb"), until: world.seconds(3), generation: 1, isCurrent: { true })

        guard case .notListed(let uid) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(uid, "usb")
        XCTAssertEqual(world.elapsed, 3, accuracy: 0.001)
    }

    /// A selected device that Core Audio loses fails the wait at the next
    /// check instead of at the deadline.
    func testSelectedDeviceThatDisconnectsEndsTheWaitEarly() throws {
        let world = LookupWorld(coreAudio: ["usb"], listedFrom: [:])
        world.at(0.7) { _ = $0.coreAudio.remove("usb") }
        let outcome = try world.lookup.wait(for: .selected(uid: "usb"), until: world.seconds(8), generation: 1, isCurrent: { true })

        guard case .disconnected = outcome else { return XCTFail("\(outcome)") }
        let recheck = CaptureDeviceLookup<String>.recheckInterval
        XCTAssertGreaterThanOrEqual(world.elapsed, 0.7)
        XCTAssertLessThanOrEqual(world.elapsed, 0.7 + recheck + 0.051)
    }

    /// A default input that moves while AVFoundation does not list it yet is
    /// followed, so the old default is not opened even once it is listed.
    func testSystemDefaultLookupFollowsTheDefaultWhenItMoves() throws {
        let world = LookupWorld(coreAudio: ["headset", "usb"], defaultInput: "headset", listedFrom: ["headset": 1.5, "usb": 1.2])
        world.at(0.6) { $0.defaultInput = "usb" }
        let outcome = try world.lookup.wait(for: .systemDefault(uid: "headset"), until: world.seconds(5), generation: 1, isCurrent: { true })

        guard case .found(let device, let uid) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(device, "usb")
        XCTAssertEqual(uid, "usb")
        XCTAssertEqual(world.elapsed, 1.2, accuracy: 0.051)
    }

    func testSystemDefaultLookupReportsTheLatestDefaultWhenNoneIsListed() throws {
        let world = LookupWorld(coreAudio: ["headset", "usb"], defaultInput: "headset", listedFrom: [:])
        world.at(2.2) { $0.defaultInput = "usb" }
        let outcome = try world.lookup.wait(for: .systemDefault(uid: "headset"), until: world.seconds(3), generation: 1, isCurrent: { true })

        guard case .notListed(let uid) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(uid, "usb")
    }

    func testLookupStopsWhenTheStartIsAbandoned() {
        let world = LookupWorld(coreAudio: ["usb"], listedFrom: [:])
        XCTAssertThrowsError(try world.lookup.wait(
            for: .selected(uid: "usb"),
            until: world.seconds(5),
            generation: 1,
            isCurrent: { world.elapsed < 0.4 }
        )) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(world.elapsed, 0.4, accuracy: 0.051)
    }

    // MARK: - System default check after subscribing

    func testSystemDefaultCheckAfterSubscribing() {
        typealias Backend = AVCaptureSessionMicBackend
        let listed: Set<String> = ["built-in", "headset"]
        func reason(lookedUp: String?, opened: String, current: String?) -> Backend.DefaultInputCheckReason? {
            Backend.defaultInputCheckReason(lookedUpUID: lookedUp, openedUID: opened, currentUID: current, isListed: listed.contains)
        }

        XCTAssertNil(reason(lookedUp: "headset", opened: "headset", current: "headset"))
        XCTAssertEqual(reason(lookedUp: "headset", opened: "headset", current: "built-in"), .changedWhileOpening)
        XCTAssertEqual(reason(lookedUp: "headset", opened: "headset", current: nil), .changedWhileOpening)
        // Fell back to AVFoundation's default while it did not list the
        // default: wait for the listing, then restart once.
        XCTAssertNil(reason(lookedUp: "usb", opened: "built-in", current: "usb"))
        XCTAssertEqual(reason(lookedUp: "headset", opened: "built-in", current: "headset"), .nowListed)
        XCTAssertNil(reason(lookedUp: nil, opened: "built-in", current: nil))
    }

    // MARK: - Restart decision

    func testRestartDecision() {
        let healthy = Status(isRunning: true, hadRuntimeError: false, isDeviceConnected: true, systemDefault: nil)
        XCTAssertFalse(AVCaptureSessionMicBackend.needsRestart(healthy))

        var stopped = healthy
        stopped.isRunning = false
        XCTAssertTrue(AVCaptureSessionMicBackend.needsRestart(stopped))

        // The session still reports running after a runtime error.
        var failed = healthy
        failed.hadRuntimeError = true
        XCTAssertTrue(AVCaptureSessionMicBackend.needsRestart(failed))

        var disconnected = healthy
        disconnected.isDeviceConnected = false
        XCTAssertTrue(AVCaptureSessionMicBackend.needsRestart(disconnected))
    }

    func testRestartDecisionFollowsTheSystemDefaultInput() {
        func status(opened: String, current: String?) -> Status {
            Status(
                isRunning: true,
                hadRuntimeError: false,
                isDeviceConnected: true,
                systemDefault: .init(openedDeviceUID: opened, currentDefaultUID: current)
            )
        }

        XCTAssertFalse(AVCaptureSessionMicBackend.needsRestart(status(opened: "BuiltInMicrophoneDevice", current: "BuiltInMicrophoneDevice")))
        XCTAssertTrue(AVCaptureSessionMicBackend.needsRestart(status(opened: "BuiltInMicrophoneDevice", current: "headset-uid")))
        XCTAssertTrue(AVCaptureSessionMicBackend.needsRestart(status(opened: "BuiltInMicrophoneDevice", current: nil)))

        var failed = status(opened: "BuiltInMicrophoneDevice", current: "BuiltInMicrophoneDevice")
        failed.hadRuntimeError = true
        XCTAssertTrue(AVCaptureSessionMicBackend.needsRestart(failed))
    }

    /// The handle's check takes the chooser's pick for the selection. A
    /// system default capture restarts when the pick moved off its input,
    /// not when Core Audio's default moved to a skipped headset microphone;
    /// any capture it keeps takes the pick's notice.
    func testConfigurationCheckFollowsTheChoiceAndKeepsItsNotice() {
        func check(
            opened: String,
            followsSystemDefault: Bool = true,
            connected: Bool = true,
            _ choice: MicInputChoice
        ) -> AVCaptureSessionMicBackend.ConfigurationCheckOutcome {
            AVCaptureSessionMicBackend.configurationCheck(
                isRunning: true,
                hadRuntimeError: false,
                isDeviceConnected: connected,
                openedDeviceUID: opened,
                followsSystemDefault: followsSystemDefault,
                choice: choice
            ).outcome
        }
        let builtIn = "BuiltInMicrophoneDevice"
        let headset = "50-1B-6A-3B-4D-71:input"

        // A headset that became the default input is skipped: capture stays.
        XCTAssertEqual(
            check(opened: builtIn, MicInputChoice(uid: builtIn, skippedUID: headset)),
            .keep(.headsetMicrophoneSkipped)
        )
        XCTAssertEqual(check(opened: builtIn, MicInputChoice(uid: builtIn)), .keep(nil))
        // No deck plays to the headset any more: its microphone is the pick.
        XCTAssertEqual(check(opened: builtIn, MicInputChoice(uid: headset)), .restart)
        // A deck moved onto the headset whose microphone is open.
        XCTAssertEqual(
            check(opened: headset, MicInputChoice(uid: builtIn, skippedUID: headset)),
            .restart
        )
        XCTAssertEqual(check(opened: builtIn, MicInputChoice(uid: nil)), .restart)

        // A selected microphone stays as chosen; its notice follows the decks.
        XCTAssertEqual(
            check(opened: headset, followsSystemDefault: false, MicInputChoice(uid: headset, isDeckHeadsetMicrophone: true)),
            .keep(.headsetMicrophoneInUse)
        )
        XCTAssertEqual(check(opened: headset, followsSystemDefault: false, MicInputChoice(uid: headset)), .keep(nil))
        XCTAssertEqual(
            check(opened: headset, followsSystemDefault: false, connected: false, MicInputChoice(uid: headset)),
            .restart
        )

        let (status, _) = AVCaptureSessionMicBackend.configurationCheck(
            isRunning: true,
            hadRuntimeError: false,
            isDeviceConnected: true,
            openedDeviceUID: builtIn,
            followsSystemDefault: true,
            choice: MicInputChoice(uid: builtIn, skippedUID: headset)
        )
        XCTAssertEqual(status.systemDefault, .init(openedDeviceUID: builtIn, currentDefaultUID: builtIn))
    }

    // MARK: - Default input forwarding

    func testDefaultInputChangeReachesEverySubscriberUntilItUnsubscribes() {
        let forwarder = DefaultInputChangeForwarder()
        let first = CallCounter()
        let second = CallCounter()
        let firstSubscription = forwarder.subscribe(generation: 1) { first.record() }
        let secondSubscription = forwarder.subscribe(generation: 2) { second.record() }
        XCTAssertNotEqual(firstSubscription, secondSubscription)
        XCTAssertEqual(forwarder.subscriberCount, 2)

        forwarder.forward()
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 1)

        forwarder.unsubscribe(firstSubscription)
        forwarder.forward()
        XCTAssertEqual(first.count, 1, "no callback after close")
        XCTAssertEqual(second.count, 2)

        forwarder.unsubscribe(secondSubscription)
        forwarder.unsubscribe(secondSubscription)
        forwarder.forward()
        XCTAssertEqual(second.count, 2)
        XCTAssertEqual(forwarder.subscriberCount, 0)
    }

    /// A callback that is running holds up `unsubscribe`, so once a capture
    /// has closed no callback of it runs.
    func testUnsubscribeWaitsForARunningCallback() {
        let forwarder = DefaultInputChangeForwarder()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let forwarded = DispatchSemaphore(value: 0)
        let unsubscribed = DispatchSemaphore(value: 0)
        let counter = CallCounter()
        let subscription = forwarder.subscribe(generation: 1) {
            counter.record()
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }

        DispatchQueue.global().async {
            forwarder.forward()
            forwarded.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "the callback never ran")
        DispatchQueue.global().async {
            forwarder.unsubscribe(subscription)
            unsubscribed.signal()
        }
        let returnedEarly = unsubscribed.wait(timeout: .now() + 0.2) == .success
        XCTAssertFalse(returnedEarly, "unsubscribe returned while the callback was running")

        release.signal()
        if !returnedEarly {
            XCTAssertEqual(unsubscribed.wait(timeout: .now() + 5), .success)
        }
        XCTAssertEqual(forwarded.wait(timeout: .now() + 5), .success)
        forwarder.forward()
        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(forwarder.subscriberCount, 0)
    }

    // MARK: - Errors

    /// Format problems fail the open; a buffer without samples is skipped
    /// and the open waits for the next one.
    func testOnlyFormatProblemsFailTheFirstBuffer() {
        XCTAssertTrue(Converter.ConversionError.noFormatDescription.isFormatProblem)
        XCTAssertTrue(Converter.ConversionError.unsupportedFormat("'lpcm' 44100.0Hz").isFormatProblem)
        XCTAssertFalse(Converter.ConversionError.noAudioData(-12_731).isFormatProblem)
    }

    func testFirstBufferWithoutSamplesIsSkippedAndTheNextOneOpens() throws {
        let events = AVCaptureMicSessionEvents()
        let delivered = CallCounter()
        let delegate = AVCaptureMicSampleBufferDelegate(
            generation: 1,
            synchronizationClock: { nil },
            events: events,
            deliverBuffer: { _, _ in delivered.record() }
        )
        let description = Self.floatDescription(sampleRate: 44_100, channels: 1, interleaved: true)

        let empty = try makeSampleBuffer(description: description, buffers: [], frameCount: 64)
        guard case .failure(.noAudioData) = Converter().convert(empty) else {
            return XCTFail("Expected a buffer without audio data")
        }
        delegate.process(empty)
        XCTAssertNil(events.state.firstBuffer, "the open keeps waiting")
        XCTAssertEqual(delivered.count, 0)

        delegate.process(try makeFloatSampleBuffer(channels: [Self.ramp(count: 64, scale: 0.01)]))
        let firstBuffer = try XCTUnwrap(events.state.firstBuffer)
        XCTAssertNil(firstBuffer.unusableReason)
        XCTAssertEqual(delivered.count, 1)
    }

    func testFirstBufferInAnUnsupportedFormatFailsTheOpen() throws {
        let events = AVCaptureMicSessionEvents()
        let delivered = CallCounter()
        let delegate = AVCaptureMicSampleBufferDelegate(
            generation: 1,
            synchronizationClock: { nil },
            events: events,
            deliverBuffer: { _, _ in delivered.record() }
        )
        var int16 = Self.floatDescription(sampleRate: 44_100, channels: 1, interleaved: true)
        int16.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        int16.mBitsPerChannel = 16
        int16.mBytesPerFrame = 2
        int16.mBytesPerPacket = 2

        delegate.process(try makeSampleBuffer(
            description: int16,
            buffers: [[UInt8](repeating: 0, count: 128)],
            frameCount: 64
        ))
        let firstBuffer = try XCTUnwrap(events.state.firstBuffer)
        XCTAssertTrue(firstBuffer.unusableReason?.hasPrefix("unsupported format") == true, "\(String(describing: firstBuffer.unusableReason))")
        XCTAssertEqual(delivered.count, 0)
    }

    /// The status line stays short; format details and names stay out of
    /// the public log or the status respectively.
    func testShortErrorDescriptions() {
        let format = MicCaptureService.CaptureError.unsupportedInputFormat("'lpcm' 44100.0Hz 2ch 16bit flags 0xc 4 bytes/frame")
        XCTAssertEqual(format.errorDescription, "Microphone audio format isn't supported")
        XCTAssertEqual(
            format.logDescription,
            "Microphone audio format isn't supported ('lpcm' 44100.0Hz 2ch 16bit flags 0xc 4 bytes/frame)"
        )

        let notReady = MicCaptureService.CaptureError.inputNotReady(name: "Jane's AirPods")
        XCTAssertEqual(notReady.errorDescription, "Microphone “Jane's AirPods” isn't available yet")
        XCTAssertEqual(notReady.logDescription, "Microphone isn't available yet")
        XCTAssertEqual(MicCaptureService.CaptureError.inputNotReady(name: nil).errorDescription, "Microphone isn't available yet")

        XCTAssertEqual(
            MicCaptureService.CaptureError.noAudioAfterStart(seconds: 9.5).errorDescription,
            "Microphone started but sent no audio within 9.5 seconds"
        )
    }

    /// Public logs show system errors by domain and code only; their
    /// descriptions can name the device.
    func testCaptureErrorLogDescriptionsLeaveOutSystemErrorDescriptions() {
        let error = NSError(
            domain: AVFoundationErrorDomain,
            code: -11_814,
            userInfo: [NSLocalizedDescriptionKey: "Cannot use Jane's AirPods"]
        )
        let setup = MicCaptureService.CaptureError.captureSetupFailed(error)
        let start = MicCaptureService.CaptureError.captureStartFailed(error)

        XCTAssertEqual(setup.logDescription, "Microphone could not be opened (AVFoundationErrorDomain -11814)")
        XCTAssertEqual(start.logDescription, "Microphone capture failed to start (AVFoundationErrorDomain -11814)")
        XCTAssertEqual(setup.errorDescription, "Microphone could not be opened: Cannot use Jane's AirPods")
        XCTAssertEqual(
            MicCaptureService.CaptureError.captureStartFailed(nil).logDescription,
            "Microphone capture failed to start"
        )
    }

    // MARK: - Helpers

    /// Core Audio and AVFoundation for `CaptureDeviceLookup`, on a simulated
    /// clock that only its `sleep` advances.
    private final class LookupWorld: @unchecked Sendable {
        struct State {
            var coreAudio: Set<String>
            var defaultInput: String?
        }

        private var state: State
        private let listedFrom: [String: TimeInterval]
        private var changes: [(at: TimeInterval, change: (inout State) -> Void)] = []
        private var now: UInt64 = 1_000_000_000_000
        private let start: UInt64

        /// A device is listed by AVFoundation from `listedFrom[uid]` seconds on.
        init(coreAudio: Set<String>, defaultInput: String? = nil, listedFrom: [String: TimeInterval]) {
            state = State(coreAudio: coreAudio, defaultInput: defaultInput)
            self.listedFrom = listedFrom
            start = now
        }

        var elapsed: TimeInterval { Double(now - start) / 1_000_000_000 }

        func seconds(_ seconds: TimeInterval) -> UInt64 {
            start + UInt64(seconds * 1_000_000_000)
        }

        /// Changes Core Audio once the clock reaches `seconds`.
        func at(_ seconds: TimeInterval, _ change: @escaping (inout State) -> Void) {
            changes.append((seconds, change))
        }

        var lookup: CaptureDeviceLookup<String> {
            CaptureDeviceLookup(
                device: { [self] uid in
                    guard state.coreAudio.contains(uid), let from = listedFrom[uid], elapsed >= from else { return nil }
                    return uid
                },
                defaultInputUID: { [self] in state.defaultInput },
                coreAudioHasDevice: { [self] in state.coreAudio.contains($0) },
                now: { [self] in now },
                sleep: { [self] in advance($0) }
            )
        }

        private func advance(_ seconds: TimeInterval) {
            XCTAssertGreaterThan(seconds, 0)
            now += UInt64((seconds * 1_000_000_000).rounded())
            let due = changes.filter { $0.at <= elapsed }
            changes.removeAll { $0.at <= elapsed }
            for change in due {
                change.change(&state)
            }
        }
    }

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }

        func record() {
            lock.lock()
            calls += 1
            lock.unlock()
        }
    }

    private static func ramp(count: Int, scale: Float) -> [Float] {
        (0..<count).map { Float($0) * scale }
    }

    private static func channel0(of buffer: AVAudioPCMBuffer) -> [Float] {
        guard let data = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }

    private static func floatDescription(
        sampleRate: Double,
        channels: UInt32,
        interleaved: Bool
    ) -> AudioStreamBasicDescription {
        let bytesPerFrame = UInt32(MemoryLayout<Float>.size) * (interleaved ? channels : 1)
        var flags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        if !interleaved {
            flags |= kAudioFormatFlagIsNonInterleaved
        }
        return AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    /// A Float32 sample buffer as a capture output delivers it: one buffer
    /// of interleaved frames, or one buffer per channel.
    private func makeFloatSampleBuffer(
        channels: [[Float]],
        sampleRate: Double = 44_100,
        interleaved: Bool = false
    ) throws -> CMSampleBuffer {
        let frameCount = channels[0].count
        let description = Self.floatDescription(
            sampleRate: sampleRate,
            channels: UInt32(channels.count),
            interleaved: interleaved
        )
        let planes: [[Float]] = interleaved
            ? [(0..<frameCount).flatMap { frame in channels.map { $0[frame] } }]
            : channels
        let buffers = planes.map { plane in plane.withUnsafeBytes { [UInt8]($0) } }
        return try makeSampleBuffer(description: description, buffers: buffers, frameCount: frameCount)
    }

    private func makeSampleBuffer(
        description: AudioStreamBasicDescription,
        buffers: [[UInt8]],
        frameCount: Int
    ) throws -> CMSampleBuffer {
        var description = description
        var formatDescription: CMAudioFormatDescription?
        XCTAssertEqual(
            CMAudioFormatDescriptionCreate(
                allocator: nil,
                asbd: &description,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDescription
            ),
            noErr
        )

        var sampleBuffer: CMSampleBuffer?
        XCTAssertEqual(
            CMAudioSampleBufferCreateWithPacketDescriptions(
                allocator: nil,
                dataBuffer: nil,
                dataReady: false,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: try XCTUnwrap(formatDescription),
                sampleCount: frameCount,
                presentationTimeStamp: CMTime(value: 0, timescale: CMTimeScale(description.mSampleRate)),
                packetDescriptions: nil,
                sampleBufferOut: &sampleBuffer
            ),
            noErr
        )
        let result = try XCTUnwrap(sampleBuffer)
        // Without buffers the sample buffer has no audio data.
        guard !buffers.isEmpty else { return result }

        let isInterleaved = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let list = AudioBufferList.allocate(maximumBuffers: buffers.count)
        defer {
            list.forEach { $0.mData?.deallocate() }
            free(list.unsafeMutablePointer)
        }
        for (index, bytes) in buffers.enumerated() {
            let data = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 16)
            bytes.withUnsafeBytes { data.copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }
            list[index] = AudioBuffer(
                mNumberChannels: isInterleaved ? description.mChannelsPerFrame : 1,
                mDataByteSize: UInt32(bytes.count),
                mData: data
            )
        }
        // Copies the samples into a block buffer the sample buffer owns.
        XCTAssertEqual(
            CMSampleBufferSetDataBufferFromAudioBufferList(
                result,
                blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil,
                flags: 0,
                bufferList: list.unsafePointer
            ),
            noErr
        )
        return result
    }
}
