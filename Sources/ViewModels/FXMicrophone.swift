import AVFoundation
import Combine
import QuartzCore

/// The microphone the effects react to (#131). It listens only while asked to (`FXAudioModel`),
/// with the input chosen in Settings, on the capture Auto Sync uses too (SharedMicCaptureBackend),
/// and tries again by itself while it cannot: a microphone plugged back in is heard again.
@MainActor
final class FXMicrophone {
    enum State: Equatable {
        case off
        case starting
        case on
        /// Why it cannot be heard, for the window.
        case failed(String)
    }

    nonisolated let levels = LiveSoundLevels()
    private(set) var state = State.off {
        didSet { if state != oldValue { didChange() } }
    }
    /// What the input it opened means for a deck that plays to a headset.
    private(set) var notice: MicInputNotice? {
        didSet { if notice != oldValue { didChange() } }
    }
    /// After `state` or `notice` changes.
    var didChange: () -> Void = {}

    private let capture: AudioSyncMicrophoneCapturing
    private let now: () -> CFTimeInterval
    /// Between attempts after a failure.
    private let retryDelay: Duration
    /// How often it checks that audio still comes.
    private let checkInterval: Duration
    /// Audio that stays away this long has stopped, as for Auto Sync.
    private static let silenceTimeout: Double = 2.5

    private var listening: Task<Void, Never>?
    /// The failure the capture reported since it last started.
    private var failure: String?
    private var inputSubscription: AnyCancellable?

    /// `input` defaults to the microphone chosen in Settings.
    init(capture: AudioSyncMicrophoneCapturing = MicCaptureService(),
         input: AnyPublisher<AudioDeviceSelection, Never>? = nil,
         retryDelay: Duration = .seconds(5), checkInterval: Duration = .seconds(1),
         now: @escaping () -> CFTimeInterval = { CACurrentMediaTime() }) {
        self.capture = capture
        self.retryDelay = retryDelay
        self.checkInterval = checkInterval
        self.now = now
        capture.setAudioBufferHandler { [levels, weak capture] buffer, _ in
            levels.add(buffer, captureStart: capture?.captureActivity().captureStartedHostTime)
        }
        capture.setCaptureFailureHandler { [weak self] failure in
            Task { @MainActor in self?.failure = failure.message }
        }
        capture.setInputNoticeHandler { [weak self] notice in
            Task { @MainActor in
                guard let self, self.listening != nil else { return }
                self.notice = notice
            }
        }
        inputSubscription = (input ?? AppSettings.shared.$selectedInputDevice.eraseToAnyPublisher())
            .sink { [weak self] selection in
                guard let self else { return }
                self.capture.selectDevice(selection)
                self.retry()
            }
    }

    var isListening: Bool { listening != nil }

    func setListening(_ isOn: Bool) {
        guard isOn != isListening else { return }
        if isOn {
            state = .starting
            listening = Task { [weak self] in await self?.listen() }
        } else {
            listening?.cancel()
            listening = nil
            capture.stopCapture()
            notice = nil
            state = .off
        }
    }

    /// Does not wait for the next attempt after a failure.
    func retry() {
        guard case .failed = state else { return }
        setListening(false)
        setListening(true)
    }

    private func listen() async {
        while !Task.isCancelled {
            failure = nil
            do {
                try await capture.startContinuousCapture()
                guard !Task.isCancelled else { return }
                state = .on
                while failure == nil {
                    try await Task.sleep(for: checkInterval)
                    if failure == nil, hasStopped { failure = "Microphone stopped sending audio" }
                }
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            // Ends the capture before the next attempt; the levels fall by themselves.
            capture.stopCapture()
            notice = nil
            state = .failed(failure ?? "Microphone not available")
            try? await Task.sleep(for: retryDelay)
        }
    }

    /// The capture restarts by itself after a device change; only silence outside of that counts.
    private var hasStopped: Bool {
        let activity = capture.captureActivity()
        guard !activity.isRestarting else { return false }
        return now() - max(levels.lastHeardAt, activity.captureStartedHostTime ?? -.infinity) > Self.silenceTimeout
    }
}
