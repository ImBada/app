import AVFoundation
import XCTest

/// Several services on one microphone capture (#131): Auto Sync's decks and the effects.
/// `FakeMicBackend` stands in for the microphone.
final class SharedMicCaptureBackendTests: XCTestCase {
    private typealias FakeMicBackend = MicCaptureServiceLifecycleTests.FakeMicBackend

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var buffers = 0
        private var failures: [String] = []

        init(_ service: MicCaptureService) {
            service.setAudioBufferHandler { [weak self] _, _ in self?.add { $0.buffers += 1 } }
            service.setCaptureFailureHandler { [weak self] failure in self?.add { $0.failures.append(failure.message) } }
        }

        private func add(_ change: (Heard) -> Void) {
            lock.lock()
            change(self)
            lock.unlock()
        }

        var count: Int { lock.withLock { buffers } }
        var messages: [String] { lock.withLock { failures } }
    }

    private func service(on shared: SharedMicCaptureBackend, startTimeout: TimeInterval = 10) -> MicCaptureService {
        MicCaptureService(backend: shared,
                          deviceDirectory: AudioDeviceDirectory(query: FakeAudioDeviceQuery(resolvesNumberedUIDs: true)),
                          deckOutputs: DeckOutputSelections(), builtInMicrophoneIsOff: { false },
                          permissionCheck: { true }, startTimeout: startTimeout)
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(4)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting until \(what)", line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testServicesShareOneCaptureAndTheLastToStopClosesIt() async throws {
        let backend = FakeMicBackend()
        let shared = SharedMicCaptureBackend(backend)
        let sync = service(on: shared), effects = service(on: shared)
        let syncHeard = Heard(sync), effectsHeard = Heard(effects)
        try await sync.startContinuousCapture()
        try await effects.startContinuousCapture()
        XCTAssertEqual(backend.openCount, 1)
        let handle = try XCTUnwrap(backend.handle(0))
        handle.push(MicCaptureServiceLifecycleTests.makeBuffer())
        XCTAssertEqual([syncHeard.count, effectsHeard.count], [1, 1])

        sync.stopCapture()
        handle.push(MicCaptureServiceLifecycleTests.makeBuffer())
        XCTAssertEqual([syncHeard.count, effectsHeard.count], [1, 2], "the other goes on without a gap")
        try await sync.startContinuousCapture()
        XCTAssertEqual(backend.openCount, 1)
        effects.stopCapture()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(handle.closeCount, 0)
        sync.stopCapture()
        try await waitUntil("the capture closed") { handle.closeCount == 1 }

        try await effects.startContinuousCapture()
        XCTAssertEqual(backend.openCount, 2)
        effects.stopCapture()
        try await waitUntil("the next closed") { backend.handle(1)?.closeCount == 1 }
        XCTAssertEqual(handle.closeCount, 1)
        XCTAssertEqual(syncHeard.messages + effectsHeard.messages, [])
    }

    func testOneThatChangesItsInputLeavesTheOtherItsAudio() async throws {
        let backend = FakeMicBackend()
        let shared = SharedMicCaptureBackend(backend)
        let sync = service(on: shared), effects = service(on: shared)
        let syncHeard = Heard(sync), effectsHeard = Heard(effects)
        try await sync.startContinuousCapture()
        try await effects.startContinuousCapture()
        sync.selectDevice(.numbered(7))
        try await waitUntil("the other input opened") { backend.handle(1) != nil }
        XCTAssertEqual(backend.openedUIDs, [nil, FakeAudioDeviceQuery.numberedUID(7)])
        let first = try XCTUnwrap(backend.handle(0)), second = try XCTUnwrap(backend.handle(1))
        XCTAssertEqual(first.closeCount, 0)
        first.push(MicCaptureServiceLifecycleTests.makeBuffer())
        XCTAssertEqual([syncHeard.count, effectsHeard.count], [0, 1])
        try await waitUntil("Auto Sync hears the new one") {
            second.push(MicCaptureServiceLifecycleTests.makeBuffer())
            return syncHeard.count > 0
        }
        XCTAssertEqual(effectsHeard.count, 1)
        // The setting reaches both, one after the other.
        effects.selectDevice(.numbered(7))
        try await waitUntil("the first input closed") { first.closeCount == 1 }
        try await waitUntil("both hear the new one") {
            second.push(MicCaptureServiceLifecycleTests.makeBuffer())
            return effectsHeard.count > 1
        }
        XCTAssertEqual(backend.openCount, 2)
        sync.stopCapture()
        effects.stopCapture()
        try await waitUntil("it closed") { second.closeCount == 1 }
    }

    func testACaptureThatNeedsARestartIsOpenedOnceMoreForAll() async throws {
        let backend = FakeMicBackend()
        let shared = SharedMicCaptureBackend(backend)
        let services = (0..<3).map { _ in service(on: shared) }
        let heard = services.map(Heard.init)
        for service in services { try await service.startContinuousCapture() }
        let first = try XCTUnwrap(backend.handle(0))
        first.needsRestart = true
        first.fireConfigurationChangeNow()
        try await waitUntil("the next capture opened") { backend.handle(1) != nil }
        try await waitUntil("the first closed") { first.closeCount == 1 }
        let second = try XCTUnwrap(backend.handle(1))
        try await waitUntil("all hear it") {
            second.push(MicCaptureServiceLifecycleTests.makeBuffer())
            return heard.allSatisfy { $0.count > 0 }
        }
        XCTAssertEqual(backend.openCount, 2)

        // A change that keeps the capture keeps everyone on it.
        second.fireConfigurationChangeNow()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(backend.openCount, 2)
        XCTAssertEqual(second.closeCount, 0)
        XCTAssertEqual(heard.flatMap(\.messages), [])
        services.forEach { $0.stopCapture() }
        try await waitUntil("it closed") { second.closeCount == 1 }
    }

    func testAStalledCaptureIsLeftByAllWhenOneOpensAgain() async throws {
        let backend = FakeMicBackend()
        let shared = SharedMicCaptureBackend(backend)
        let sync = service(on: shared), effects = service(on: shared)
        let syncHeard = Heard(sync), effectsHeard = Heard(effects)
        try await sync.startContinuousCapture()
        try await effects.startContinuousCapture()
        // Silent without any notification, until Auto Sync's watchdog starts it again.
        try await Task.sleep(for: .seconds(SharedMicCaptureBackend.stallTime + 0.1))
        sync.stopCapture()
        try await sync.startContinuousCapture()
        XCTAssertEqual(backend.openCount, 2)
        let second = try XCTUnwrap(backend.handle(1))
        try await waitUntil("both hear the new one") {
            second.push(MicCaptureServiceLifecycleTests.makeBuffer())
            return syncHeard.count > 0 && effectsHeard.count > 0
        }
        try await waitUntil("the stalled one closed") { backend.handle(0)?.closeCount == 1 }
        XCTAssertEqual(backend.openCount, 2)
        sync.stopCapture()
        effects.stopCapture()
        try await waitUntil("it closed") { second.closeCount == 1 }
    }

    func testAStartThatIsStoppedLeavesTheOpenToTheOther() async throws {
        let backend = FakeMicBackend(stalledOpens: 1)
        backend.checksIsCurrentAfterStall = true
        let shared = SharedMicCaptureBackend(backend)
        let sync = service(on: shared), effects = service(on: shared)
        let effectsHeard = Heard(effects)
        let first = Task { try await sync.startContinuousCapture() }
        try await waitUntil("the open began") { backend.openCount == 1 }
        let second = Task { try await effects.startContinuousCapture() }
        // Behind the first one's open.
        try await Task.sleep(for: .milliseconds(100))
        sync.stopCapture()
        try await first.value
        backend.releaseStalls()
        try await second.value
        XCTAssertEqual(backend.openCount, 1)
        let handle = try XCTUnwrap(backend.handle(0))
        try await waitUntil("the other hears it") {
            handle.push(MicCaptureServiceLifecycleTests.makeBuffer())
            return effectsHeard.count > 0
        }
        XCTAssertEqual(handle.closeCount, 0)
        effects.stopCapture()
        try await waitUntil("it closed") { handle.closeCount == 1 }

        // Stopped while it waits, the second leaves the open to the first.
        backend.stallOpen(1)
        let third = Task { try await sync.startContinuousCapture() }
        try await waitUntil("the next open began") { backend.openCount == 2 }
        let fourth = Task { try await effects.startContinuousCapture() }
        try await Task.sleep(for: .milliseconds(100))
        effects.stopCapture()
        try await fourth.value
        backend.releaseOpen(1)
        try await third.value
        sync.stopCapture()
        try await waitUntil("it closed") { backend.handle(1)?.closeCount == 1 }
    }

    func testAnOpenThatFailedIsTriedAgainForTheNext() async throws {
        let backend = FakeMicBackend(stalledOpens: 1)
        backend.failNextOpen = true
        let shared = SharedMicCaptureBackend(backend)
        let sync = service(on: shared), effects = service(on: shared)
        let first = Task { try await sync.startContinuousCapture() }
        try await waitUntil("the open began") { backend.openCount == 1 }
        let second = Task { try await effects.startContinuousCapture() }
        try await Task.sleep(for: .milliseconds(100))
        backend.releaseStalls()
        do {
            try await first.value
            XCTFail("the first start has the error")
        } catch {}
        try await second.value
        XCTAssertEqual(backend.openCount, 2)
        effects.stopCapture()
        try await waitUntil("it closed") { backend.handle(1)?.closeCount == 1 }
    }

    /// Without the time to find out itself, the one that waited says why the open failed.
    func testAFailureTooLateToTryAgainIsTheOthersToo() async throws {
        let backend = FakeMicBackend()
        backend.teardownBeforeNoAudioFailure = 0
        let shared = SharedMicCaptureBackend(backend)
        let sync = service(on: shared, startTimeout: 1.5), effects = service(on: shared, startTimeout: 1.5)
        func error(of start: Task<Void, Error>) async -> String? {
            do { try await start.value; return nil } catch { return error.localizedDescription }
        }
        let first = Task { try await effects.startContinuousCapture() }
        try await waitUntil("the open began") { backend.openCount == 1 }
        let second = Task { try await sync.startContinuousCapture() }
        let errors = [await error(of: first), await error(of: second)]
        XCTAssertEqual(errors, [String?](repeating: "Microphone started but sent no audio within 1 second", count: 2))
        XCTAssertEqual(backend.openCount, 1)
    }

    /// The input changed while the first opened it, and the first stopped before it checked that.
    func testAChangeBeforeOneJoinedIsCheckedThoughTheFirstLeft() async throws {
        let backend = FakeMicBackend(stalledOpens: 1)
        backend.configureHandle = { $0.needsRestart = $0.index == 0 }
        let shared = SharedMicCaptureBackend(backend)
        let sync = service(on: shared), effects = service(on: shared)
        let first = Task { try await effects.startContinuousCapture() }
        try await waitUntil("the open began") { backend.openCount == 1 }
        backend.requestOfOpen(0)?.configurationChanged()
        let second = Task { try await sync.startContinuousCapture() }
        try await Task.sleep(for: .milliseconds(100))
        effects.stopCapture()
        try await first.value
        backend.releaseStalls()
        try await second.value
        try await waitUntil("the next capture opened") { backend.handle(1) != nil }
        try await waitUntil("the first closed") { backend.handle(0)?.closeCount == 1 }
        sync.stopCapture()
        try await waitUntil("it closed") { backend.handle(1)?.closeCount == 1 }
        XCTAssertEqual(backend.openCount, 2)
    }

    /// One stuck in Core Audio holds the others up only as long as its own start may take.
    func testAStuckOpenIsNotWaitedForPastItsDeadline() async throws {
        let backend = FakeMicBackend(stalledOpens: 1)
        let shared = SharedMicCaptureBackend(backend)
        let sync = service(on: shared, startTimeout: 0.4), effects = service(on: shared, startTimeout: 3)
        let first = Task { try await sync.startContinuousCapture() }
        try await waitUntil("the open began") { backend.openCount == 1 }
        try await effects.startContinuousCapture()
        XCTAssertEqual(backend.openCount, 2)
        do {
            try await first.value
            XCTFail("the first start timed out")
        } catch {}
        backend.releaseStalls()
        try await waitUntil("the late one closed") { backend.handle(0)?.closeCount == 1 }
        XCTAssertEqual(backend.handle(1)?.closeCount, 0)
        effects.stopCapture()
        try await waitUntil("it closed") { backend.handle(1)?.closeCount == 1 }
    }
}
