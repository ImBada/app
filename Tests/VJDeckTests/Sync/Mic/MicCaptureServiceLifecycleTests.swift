import AVFoundation
import Combine
import CoreAudio
import CoreFoundation
import QuartzCore
import XCTest

/// Regression tests for vjdeck/app#11. A Core Audio call that stalls while
/// Auto Sync is starting or stopping (seen with a Bluetooth output and a
/// selected input device) must not freeze the UI when the operator stops
/// Auto Sync or picks another input device. Both calls arrive on the main
/// thread in the app (`SyncViewModel.stopSync()` and the input-device
/// setting observer).
///
/// A fake backend stands in for the capture session, so these tests never request
/// microphone permission or open an audio device. Stalls release themselves
/// after a few seconds and every wait is bounded, so a regression fails an
/// assertion instead of hanging the test run.
final class MicCaptureServiceLifecycleTests: XCTestCase {
    /// Main-thread time allowed for a stop or device change during a stall.
    private let mainThreadBudget: TimeInterval = 0.25
    /// pper bound for every wait on background work.
    private let waitTimeout: TimeInterval = 3

    // MARK: - Main thread stays responsive

    func testStopDuringStalledOpenDoesNotBlockMainThread() {
        XCTAssertTrue(Thread.isMainThread)
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        let start = startInBackground(service)
        waitUntil("open entered") { backend.openCount == 1 }

        let elapsed = measureMainThreadCall { service.stopCapture() }

        XCTAssertLessThan(
            elapsed,
            mainThreadBudget,
            "stopCapture() held the main thread for \(Self.format(elapsed)) while the open was stalled"
        )
        // The stopped start returns without waiting for the stalled open.
        wait(for: [start.finished], timeout: 1)
        XCTAssertNil(start.error)
    }

    func testDeviceChangeDuringStalledOpenDoesNotBlockMainThreadAndRestartsWithNewDevice() {
        XCTAssertTrue(Thread.isMainThread)
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        let start = startInBackground(service)
        waitUntil("open entered") { backend.openCount == 1 }

        let elapsed = measureMainThreadCall { service.selectDevice(42) }
        backend.releaseStalls()

        XCTAssertLessThan(
            elapsed,
            mainThreadBudget,
            "selectDevice(_:) held the main thread for \(Self.format(elapsed)) while the open was stalled"
        )
        wait(for: [start.finished], timeout: waitTimeout)
        XCTAssertNil(start.error)
        // The device change restarts capture once the stall clears.
        waitUntil("restart opened a handle") { backend.handle(1) != nil }
        XCTAssertEqual(backend.openedUIDs, [nil, FakeAudioDeviceQuery.numberedUID(42)])
        let stale = backend.handle(0)
        waitUntil("stale handle closed") { stale?.closeCount == 1 }
        assertCloseOfOpen(0, finishesBeforeOpen: 1, in: backend)

        let recorder = BufferRecorder(service)
        let restarted = backend.handle(1)
        waitUntil("restart completed") {
            restarted?.push(Self.makeBuffer())
            return recorder.count > 0
        }
        XCTAssertEqual(restarted?.closeCount, 0)
    }

    func testStopWithStalledCloseDoesNotBlockMainThread() {
        let backend = FakeMicBackend()
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        startAndWait(service)
        let handle = backend.handle(0)
        handle?.stallsClose = true

        let elapsed = measureMainThreadCall { service.stopCapture() }

        XCTAssertLessThan(
            elapsed,
            mainThreadBudget,
            "stopCapture() held the main thread for \(Self.format(elapsed)) while close was stalled"
        )
        waitUntil("close entered") { handle?.closeCalls == 1 }
        backend.releaseStalls()
        waitUntil("close finished") { handle?.closeCount == 1 }
    }

    func testStartQueuedBehindStalledCloseTimesOutAsBusy() {
        let backend = FakeMicBackend()
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 1)
        startAndWait(service)
        let handle = backend.handle(0)
        handle?.stallsClose = true
        service.stopCapture()
        waitUntil("close entered") { handle?.closeCalls == 1 }

        // The timeout covers the wait on the lifecycle queue, not just the
        // open, and says the device is busy when the open never began.
        let start = startInBackground(service)
        wait(for: [start.finished], timeout: waitTimeout)
        guard case .deviceBusy? = start.error as? MicCaptureService.CaptureError else {
            return XCTFail("Expected deviceBusy, got \(String(describing: start.error))")
        }

        backend.releaseStalls()
        waitUntil("close finished") { handle?.closeCount == 1 }
        // The timed-out start's open is skipped once the queue drains.
        startAndWait(service)
        XCTAssertEqual(backend.openCount, 2)
        XCTAssertEqual(backend.maxConcurrentOpens, 1)
        assertCloseOfOpen(0, finishesBeforeOpen: 1, in: backend)
        service.stopCapture()
    }

    func testDeviceChangeWithStalledCloseDoesNotBlockMainThreadAndReopensWithNewDevice() {
        let backend = FakeMicBackend()
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        startAndWait(service)
        let handle = backend.handle(0)
        handle?.stallsClose = true

        let elapsed = measureMainThreadCall { service.selectDevice(42) }

        XCTAssertLessThan(
            elapsed,
            mainThreadBudget,
            "selectDevice(_:) held the main thread for \(Self.format(elapsed)) while close was stalled"
        )
        waitUntil("close entered") { handle?.closeCalls == 1 }
        XCTAssertEqual(backend.openCount, 1, "the new device must not open before the old capture closed")
        backend.releaseStalls()
        waitUntil("reopened") { backend.handle(1) != nil }
        XCTAssertEqual(backend.openedUIDs, [nil, FakeAudioDeviceQuery.numberedUID(42)])
        XCTAssertEqual(handle?.closeCount, 1)
        assertCloseOfOpen(0, finishesBeforeOpen: 1, in: backend)
    }

    // MARK: - Start timeout

    func testStalledOpenTimesOut() {
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 0.3)

        let start = startInBackground(service)
        wait(for: [start.finished], timeout: waitTimeout)

        guard case .startTimedOut(let seconds)? = start.error as? MicCaptureService.CaptureError else {
            return XCTFail("Expected startTimedOut, got \(String(describing: start.error))")
        }
        XCTAssertEqual(seconds, 0.3)
        XCTAssertEqual(
            start.error?.localizedDescription,
            "Microphone did not start within 0.3 seconds. The audio device may not be responding."
        )
        let elapsed = start.elapsed ?? .infinity
        XCTAssertGreaterThanOrEqual(elapsed, 0.25)
        XCTAssertLessThan(elapsed, 2)
    }

    func testStartTimeoutMessageDerivesFromTimeout() {
        XCTAssertEqual(
            MicCaptureService.CaptureError.startTimedOut(seconds: 10).localizedDescription,
            "Microphone did not start within 10 seconds. The audio device may not be responding."
        )
    }

    func testOpenFinishingAfterTimeoutIsClosedOnceAndDoesNotLeaveServiceCapturing() async throws {
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 1)
        let recorder = BufferRecorder(service)

        do {
            try await withDeadline { try await service.startContinuousCapture() }
            XCTFail("Expected the stalled start to time out")
        } catch MicCaptureService.CaptureError.startTimedOut {
            // Expected.
        }

        backend.releaseStalls()
        let late = try await backend.waitForHandle(0)
        try await waitUntilAsync("late handle closed") { late.closeCount == 1 }
        late.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, 0)

        // The service is idle: stop has nothing to close and a fresh start opens a new handle.
        service.stopCapture()
        try await withDeadline { try await service.startContinuousCapture() }
        XCTAssertEqual(backend.openCount, 2)
        let fresh = try await backend.waitForHandle(1)
        fresh.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, 1)

        service.stopCapture()
        try await waitUntilAsync("fresh handle closed") { fresh.closeCount == 1 }
        XCTAssertEqual(late.closeCount, 1)
    }

    // MARK: - Late opens and stale buffers

    func testOpenFinishingAfterStopIsClosedOnceAndDeliversNoBuffers() {
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        let recorder = BufferRecorder(service)
        let start = startInBackground(service)
        waitUntil("open entered") { backend.openCount == 1 }

        service.stopCapture()
        wait(for: [start.finished], timeout: 1)
        XCTAssertNil(start.error)
        backend.releaseStalls()

        waitUntil("late handle created") { backend.handle(0) != nil }
        let late = backend.handle(0)
        waitUntil("late handle closed") { late?.closeCount == 1 }
        late?.push(Self.makeBuffer())
        settle(0.2)
        XCTAssertEqual(late?.closeCount, 1)
        XCTAssertEqual(recorder.count, 0)
    }

    func testNewStartQueuedBehindStalledOpenSucceedsAfterRelease() {
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let permission = PermissionCounter()
        let service = makeService(backend: backend, permission: permission)
        defer { service.stopCapture() }
        let recorder = BufferRecorder(service)
        let first = startInBackground(service)
        waitUntil("first open entered") { backend.openCount == 1 }
        service.stopCapture()
        wait(for: [first.finished], timeout: 1)

        let second = startInBackground(service)
        waitUntil("second open queued behind the stalled one") {
            permission.count == 2 && backend.contextLogCount == 2
        }
        XCTAssertEqual(backend.openCount, 1)
        backend.releaseStalls()

        wait(for: [second.finished], timeout: waitTimeout)
        XCTAssertNil(second.error)
        XCTAssertEqual(backend.openCount, 2)
        XCTAssertEqual(backend.maxConcurrentOpens, 1)
        let stale = backend.handle(0)
        waitUntil("stale handle closed") { stale?.closeCount == 1 }
        assertCloseOfOpen(0, finishesBeforeOpen: 1, in: backend)
        let current = backend.handle(1)
        current?.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, 1)
        XCTAssertEqual(current?.closeCount, 0)
    }

    func testStartStopChurnWhileOpenStalledOpensDeviceOnce() {
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let permission = PermissionCounter()
        let service = makeService(backend: backend, permission: permission)

        let first = startInBackground(service)
        waitUntil("first open entered") { backend.openCount == 1 }
        service.stopCapture()
        let second = startInBackground(service)
        // The second start has begun and queued (or will skip) its open.
        waitUntil("second start began") { permission.count == 2 }
        service.stopCapture()
        wait(for: [first.finished, second.finished], timeout: waitTimeout)

        backend.releaseStalls()
        waitUntil("late handle closed") { backend.handle(0)?.closeCount == 1 }
        // A fresh start drains the serial queue behind the skipped open.
        startAndWait(service)
        XCTAssertEqual(backend.openCount, 2, "the stopped second start must not open the device")
        service.stopCapture()
    }

    func testNoBufferCallbacksAfterStop() async throws {
        let backend = FakeMicBackend()
        let service = makeService(backend: backend)
        let recorder = BufferRecorder(service)

        try await withDeadline { try await service.startContinuousCapture() }
        let handle = try await backend.waitForHandle(0)
        handle.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, 1)
        XCTAssertEqual(recorder.lastFrameLength, 256)

        service.stopCapture()
        handle.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, 1)
        try await waitUntilAsync("handle closed") { handle.closeCount == 1 }
    }

    // MARK: - Cancellation and failures

    func testCancellingStalledStartThrowsCancellationAndClosesLateOpen() async throws {
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)

        let task = Task { try await service.startContinuousCapture() }
        try await waitUntilAsync("open entered") { backend.openCount == 1 }
        task.cancel()
        do {
            try await withDeadline { try await task.value }
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        backend.releaseStalls()
        let late = try await backend.waitForHandle(0)
        try await waitUntilAsync("late handle closed") { late.closeCount == 1 }

        try await withDeadline { try await service.startContinuousCapture() }
        XCTAssertEqual(backend.openCount, 2)
        service.stopCapture()
    }

    func testOpenFailureIsReportedAndAllowsRestart() async throws {
        let backend = FakeMicBackend()
        backend.failNextOpen = true
        let service = makeService(backend: backend)

        do {
            try await withDeadline { try await service.startContinuousCapture() }
            XCTFail("Expected the open failure")
        } catch MicCaptureService.CaptureError.captureStartFailed {
            // The backend error is propagated.
        }

        try await withDeadline { try await service.startContinuousCapture() }
        XCTAssertEqual(backend.openCount, 2)
        let handle = try await backend.waitForHandle(1)
        service.stopCapture()
        try await waitUntilAsync("handle closed") { handle.closeCount == 1 }
    }

    func testAbandonedOpenThatHonorsIsCurrentLeavesNoHandle() {
        let backend = FakeMicBackend(stalledOpens: 1)
        backend.checksIsCurrentAfterStall = true
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        let start = startInBackground(service)
        waitUntil("open entered") { backend.openCount == 1 }

        service.stopCapture()
        wait(for: [start.finished], timeout: 1)
        XCTAssertNil(start.error)
        backend.releaseStalls()
        waitUntil("abandoned open returned") { backend.activeOpens == 0 }

        startAndWait(service)
        XCTAssertNil(backend.handle(0), "the abandoned open must not create a handle")
        XCTAssertNotNil(backend.handle(1))
        service.stopCapture()
    }

    func testDeviceRestartFailureIsReported() {
        let backend = FakeMicBackend()
        let service = makeService(backend: backend)
        let failures = FailureRecorder(service)
        startAndWait(service)
        backend.failNextOpen = true

        service.selectDevice(7)

        waitUntil("failure reported") { !failures.messages.isEmpty }
        // The status shows the error as a failed start does; the log adds
        // the restart context.
        XCTAssertEqual(failures.messages, ["Microphone capture failed to start"])
        XCTAssertEqual(failures.logMessages, ["Input-device restart failed: Microphone capture failed to start"])
        XCTAssertEqual(backend.openedUIDs, [nil, FakeAudioDeviceQuery.numberedUID(7)])
        XCTAssertEqual(backend.handle(0)?.closeCount, 1)
    }

    /// The backend gets the deadline of the service's start timer, so it
    /// can use all the time a Bluetooth headset may need and still report
    /// its own error before the timer reports a generic timeout.
    func testOpenGetsTheStartDeadline() throws {
        let backend = FakeMicBackend()
        let service = makeService(backend: backend, startTimeout: 5)
        defer { service.stopCapture() }
        let before = MicCaptureLog.now()
        startAndWait(service)
        let after = MicCaptureLog.now()

        let deadline = try XCTUnwrap(backend.openedStartDeadlines.first)
        XCTAssertGreaterThanOrEqual(deadline, before + 5_000_000_000)
        XCTAssertLessThanOrEqual(deadline, after + 5_000_000_000)
    }

    /// The backend gives up early enough that closing its session, which
    /// can take a while on a Bluetooth headset, still ends before the start
    /// timeout.
    func testOpenFailingJustBeforeTheStartDeadlineReportsItsOwnError() {
        let backend = FakeMicBackend()
        backend.teardownBeforeNoAudioFailure = 0.3
        let service = makeService(backend: backend, startTimeout: 2)

        let start = startInBackground(service)
        wait(for: [start.finished], timeout: waitTimeout)
        guard case .noAudioAfterStart? = start.error as? MicCaptureService.CaptureError else {
            return XCTFail("Expected noAudioAfterStart, got \(String(describing: start.error))")
        }
        XCTAssertGreaterThan(start.elapsed ?? 0, 0.9, "the open waits until shortly before the deadline")

        // The start timer finds the start already over.
        settle(0.5)
        XCTAssertEqual(service.captureActivity(), .init(isRestarting: false, captureStartedHostTime: nil))
        startAndWait(service)
        XCTAssertEqual(backend.openCount, 2)
        service.stopCapture()
    }

    func testSelectDeviceWhileIdleNeverOpensTheMicrophone() {
        let backend = FakeMicBackend()
        let service = makeService(backend: backend)

        service.selectDevice(5)
        service.selectDevice(nil)
        service.selectDevice(9)
        settle(0.2)
        XCTAssertEqual(backend.openCount, 0)

        startAndWait(service)
        XCTAssertEqual(backend.openedUIDs, [FakeAudioDeviceQuery.numberedUID(9)])
        service.stopCapture()
    }

    // MARK: - Configuration changes

    func testConfigurationChangeNeedingRestartReopensCapture() async throws {
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.needsRestart = $0.index == 0 }
        let service = makeService(backend: backend)
        let recorder = BufferRecorder(service)
        try await withDeadline { try await service.startContinuousCapture() }
        let first = try await backend.waitForHandle(0)

        first.triggerConfigurationChanges()

        let second = try await backend.waitForHandle(1)
        try await waitUntilAsync("first handle closed") { first.closeCount == 1 }
        XCTAssertEqual(first.checkCount, 1)
        assertCloseOfOpen(0, finishesBeforeOpen: 1, in: backend)
        try await waitUntilAsync("restart completed") {
            second.push(Self.makeBuffer())
            return recorder.count > 0
        }
        let count = recorder.count
        first.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, count)

        service.stopCapture()
        try await waitUntilAsync("second handle closed") { second.closeCount == 1 }
        XCTAssertEqual(backend.openCount, 2)
    }

    func testConfigurationChangeNotNeedingRestartKeepsCaptureAndDebounces() async throws {
        let backend = FakeMicBackend()
        let service = makeService(backend: backend)
        let recorder = BufferRecorder(service)
        try await withDeadline { try await service.startContinuousCapture() }
        let handle = try await backend.waitForHandle(0)

        // One burst from one thread is debounced into one check.
        handle.triggerConfigurationChanges(count: 3)

        try await waitUntilAsync("checked") { handle.checkCount >= 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(handle.checkCount, 1)
        XCTAssertEqual(backend.openCount, 1)
        XCTAssertEqual(handle.closeCount, 0)
        handle.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, 1)

        service.stopCapture()
        try await waitUntilAsync("handle closed") { handle.closeCount == 1 }
    }

    func testConfigurationRestartFailureIsReported() {
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.needsRestart = true }
        let service = makeService(backend: backend)
        let failures = FailureRecorder(service)
        startAndWait(service)
        backend.failNextOpen = true

        backend.handle(0)?.triggerConfigurationChanges()

        waitUntil("failure reported") { !failures.messages.isEmpty }
        XCTAssertEqual(failures.messages, ["Microphone capture failed to start"])
        XCTAssertEqual(
            failures.logMessages,
            ["Restart after input configuration change failed: Microphone capture failed to start"]
        )
    }

    func testConfigurationRestartBudgetStopsCaptureAndReportsFailure() {
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.needsRestart = true }
        let service = makeService(backend: backend)
        let failures = FailureRecorder(service)
        let recorder = BufferRecorder(service)
        startAndWait(service)

        let limit = MicCaptureService.configurationRestartLimit
        for index in 0..<limit {
            backend.handle(index)?.triggerConfigurationChanges()
            waitUntil("restart \(index + 1)") { backend.handle(index + 1) != nil }
            waitUntil("handle \(index) closed") { backend.handle(index)?.closeCount == 1 }
        }
        // Every restart within the budget brought capture back.
        waitUntil("last restart capturing") {
            backend.handle(limit)?.push(Self.makeBuffer())
            return recorder.count > 0
        }
        XCTAssertFalse(service.captureActivity().isRestarting)

        backend.handle(limit)?.triggerConfigurationChanges()

        waitUntil("failure reported") { !failures.messages.isEmpty }
        XCTAssertEqual(
            failures.messages,
            ["Audio input kept reconfiguring (3 restarts within 10 seconds); microphone capture stopped"]
        )
        // The watchdog stays quiet until the budget failure is reported.
        XCTAssertEqual(failures.restartingAtReport, [true])
        waitUntil("budget restart ended") { !service.captureActivity().isRestarting }
        waitUntil("last handle closed") { backend.handle(limit)?.closeCount == 1 }
        settle(0.3)
        XCTAssertEqual(backend.openCount, limit + 1)

        // A real stop ends the session and resets the budget.
        service.stopCapture()
        startAndWait(service)
        backend.handle(limit + 1)?.triggerConfigurationChanges()
        waitUntil("restart after reset") { backend.handle(limit + 2) != nil }
        XCTAssertEqual(failures.messages.count, 1)
        service.stopCapture()
    }

    /// A3: a newer configuration change landing while a restart check is
    /// deciding must not cancel the restart after it stopped the capture.
    func testConfigurationChangeDuringRestartCheckDoesNotLeaveCaptureStopped() {
        let backend = FakeMicBackend()
        backend.configureHandle = { handle in
            guard handle.index == 0 else { return }
            handle.needsRestart = true
            handle.onCheck = { [weak handle] in handle?.fireConfigurationChangeNow() }
        }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        let recorder = BufferRecorder(service)
        startAndWait(service)

        backend.handle(0)?.triggerConfigurationChanges()

        waitUntil("restarted") { backend.handle(1) != nil }
        let restarted = backend.handle(1)
        waitUntil("restart delivers audio") {
            restarted?.push(Self.makeBuffer())
            return recorder.count > 0
        }
        // The superseded change for the old generation does nothing later.
        settle(0.4)
        XCTAssertEqual(backend.openCount, 2)
        XCTAssertEqual(restarted?.closeCount, 0)
        XCTAssertEqual(backend.handle(0)?.closeCount, 1)
    }

    /// A3 variant: a device selection landing while a restart check is
    /// deciding wins, and capture comes back on the new device.
    func testDeviceSelectionDuringRestartCheckRestartsWithNewDevice() {
        let backend = FakeMicBackend()
        let serviceBox = ServiceBox()
        backend.configureHandle = { handle in
            guard handle.index == 0 else { return }
            handle.needsRestart = true
            handle.onCheck = { serviceBox.service?.selectDevice(42) }
        }
        let service = makeService(backend: backend)
        serviceBox.service = service
        defer { service.stopCapture() }
        let recorder = BufferRecorder(service)
        startAndWait(service)

        backend.handle(0)?.triggerConfigurationChanges()

        waitUntil("restarted") { backend.handle(1) != nil }
        let restarted = backend.handle(1)
        waitUntil("restart delivers audio") {
            restarted?.push(Self.makeBuffer())
            return recorder.count > 0
        }
        settle(0.4)
        XCTAssertEqual(backend.openedUIDs, [nil, FakeAudioDeviceQuery.numberedUID(42)])
        XCTAssertEqual(restarted?.closeCount, 0)
    }

    /// A4: while the lifecycle queue is wedged in a check, later changes do
    /// not queue more Core Audio checks, and nothing runs after a stop.
    func testWedgedCheckDoesNotPileUpChecks() {
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.stallsCheck = true }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        startAndWait(service)
        let handle = backend.handle(0)

        handle?.triggerConfigurationChanges()
        waitUntil("check entered") { handle?.checkCount == 1 }
        for _ in 0..<4 {
            handle?.triggerConfigurationChanges()
            settle(0.25)
        }
        service.stopCapture()
        backend.releaseStalls()

        waitUntil("handle closed") { handle?.closeCount == 1 }
        settle(0.2)
        XCTAssertEqual(handle?.checkCount, 1)
        XCTAssertEqual(handle?.maxConcurrentChecks, 1)
        XCTAssertEqual(backend.openCount, 1)
    }

    /// A4: changes that arrive while a check is wedged coalesce into a single
    /// recheck once it returns, instead of one queued check per change.
    func testChangesDuringWedgedCheckCoalesceIntoOneRecheck() {
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.stallsCheck = true }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        startAndWait(service)
        let handle = backend.handle(0)

        handle?.triggerConfigurationChanges()
        waitUntil("check entered") { handle?.checkCount == 1 }
        for _ in 0..<4 {
            handle?.triggerConfigurationChanges()
            settle(0.25)
        }
        backend.releaseStalls()

        waitUntil("recheck ran") { handle?.checkCount == 2 }
        settle(0.4)
        XCTAssertEqual(handle?.checkCount, 2)
        XCTAssertEqual(handle?.maxConcurrentChecks, 1)
        XCTAssertEqual(backend.openCount, 1)
        XCTAssertEqual(handle?.closeCount, 0)
    }

    /// A4: a change posted just before a wedged check returns is covered by
    /// the recheck, so its debounce waking afterwards does not check again.
    func testRecheckCoversChangeWhoseDebounceWakesAfterIt() {
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.stallsCheck = true }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        startAndWait(service)
        let handle = backend.handle(0)

        handle?.triggerConfigurationChanges()
        waitUntil("check entered") { handle?.checkCount == 1 }
        handle?.triggerConfigurationChanges()
        // Lets this change's debounce ask the wedged check for a recheck.
        settle(0.4)
        // The recheck starts and ends well before this change's debounce.
        handle?.fireConfigurationChangeNow()
        backend.releaseStalls()

        waitUntil("recheck ran") { (handle?.checkCount ?? 0) >= 2 }
        settle(0.5)
        XCTAssertEqual(handle?.checkCount, 2)
        XCTAssertEqual(handle?.maxConcurrentChecks, 1)
        XCTAssertEqual(backend.openCount, 1)
        XCTAssertEqual(handle?.closeCount, 0)
    }

    /// A5: a change posted while the same generation is still starting is
    /// checked once the start completes.
    func testConfigurationChangeDuringStartIsCheckedAfterStart() {
        let backend = FakeMicBackend()
        backend.configureHandle = { handle in
            guard handle.index == 0 else { return }
            handle.needsRestart = true
            handle.fireConfigurationChangeNow()
        }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        startAndWait(service)

        waitUntil("checked and restarted") { backend.handle(1) != nil }
        XCTAssertEqual(backend.handle(0)?.checkCount, 1)
        waitUntil("first handle closed") { backend.handle(0)?.closeCount == 1 }
        settle(0.3)
        XCTAssertEqual(backend.openCount, 2)
    }

    // MARK: - Restarts after device changes

    func testDeviceRestartTimeoutIsReportedOnceAndLateOpenIsClosed() {
        let backend = FakeMicBackend()
        backend.stallOpen(1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 1)
        let failures = FailureRecorder(service)
        startAndWait(service)

        service.selectDevice(42)

        waitUntil("failure reported") { !failures.messages.isEmpty }
        XCTAssertEqual(failures.messages, [
            "Microphone did not start within 1 second. The audio device may not be responding."
        ])
        XCTAssertEqual(failures.logMessages, [
            "Input-device restart failed: Microphone did not start within 1 second. " +
                "The audio device may not be responding."
        ])
        backend.releaseOpen(1)
        waitUntil("late handle closed") { backend.handle(1)?.closeCount == 1 }
        XCTAssertEqual(backend.handle(0)?.closeCount, 1)
        settle(0.2)
        XCTAssertEqual(failures.messages.count, 1)

        // Idle again: a new start opens the selected device.
        startAndWait(service)
        XCTAssertEqual(backend.openedUIDs, [nil, FakeAudioDeviceQuery.numberedUID(42), FakeAudioDeviceQuery.numberedUID(42)])
        XCTAssertEqual(backend.maxConcurrentOpens, 1)
        service.stopCapture()
        waitUntil("new handle closed") { backend.handle(2)?.closeCount == 1 }
    }

    func testStopDuringStalledDeviceRestartReportsNothing() {
        let backend = FakeMicBackend()
        backend.stallOpen(1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 1)
        let failures = FailureRecorder(service)
        startAndWait(service)

        service.selectDevice(42)
        waitUntil("restart open entered") { backend.openCount == 2 }
        service.stopCapture()

        // Past the restart's start timeout.
        settle(1.3)
        XCTAssertEqual(failures.messages, [])
        backend.releaseOpen(1)
        waitUntil("late handle closed") { backend.handle(1)?.closeCount == 1 }
        settle(0.2)
        XCTAssertEqual(backend.openCount, 2)
        XCTAssertEqual(failures.messages, [])
        XCTAssertEqual(backend.handle(0)?.closeCount, 1)
    }

    func testSelectDeviceDuringPermissionCheckRestartsOnTheNewDevice() {
        let backend = FakeMicBackend()
        let permission = PermissionCounter(blocksFrom: 0)
        defer { permission.release() }
        let service = makeService(backend: backend, permission: permission)
        defer { service.stopCapture() }
        let failures = FailureRecorder(service)
        let recorder = BufferRecorder(service)
        let first = startInBackground(service)
        waitUntil("permission requested") { permission.count == 1 }

        service.selectDevice(42)

        waitUntil("restart requested permission") { permission.count == 2 }
        permission.release()
        // The original start was replaced and returns quietly.
        wait(for: [first.finished], timeout: waitTimeout)
        XCTAssertNil(first.error)
        waitUntil("restart opened") { backend.handle(0) != nil }
        settle(0.2)
        XCTAssertEqual(backend.openedUIDs, [FakeAudioDeviceQuery.numberedUID(42)])
        backend.handle(0)?.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, 1)
        XCTAssertEqual(failures.messages, [])
    }

    /// Re-selecting the current device (the settings observer fires
    /// with the current value) must not restart capture.
    func testSelectingTheCurrentDeviceAgainKeepsCapture() {
        let backend = FakeMicBackend()
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        service.selectDevice(5)
        startAndWait(service)

        service.selectDevice(5)
        XCTAssertFalse(service.captureActivity().isRestarting)
        settle(0.2)
        XCTAssertEqual(backend.openedUIDs, [FakeAudioDeviceQuery.numberedUID(5)])
        XCTAssertEqual(backend.handle(0)?.closeCount, 0)

        service.selectDevice(nil)
        waitUntil("restarted on the system default") { backend.handle(1) != nil }
        service.selectDevice(nil)
        settle(0.2)
        XCTAssertEqual(backend.openedUIDs, [FakeAudioDeviceQuery.numberedUID(5), nil])
        XCTAssertEqual(backend.handle(1)?.closeCount, 0)
    }

    // MARK: - Device UIDs (vjdeck/app#11)

    /// A saved device ID can point at another device after a reboot or a
    /// Bluetooth reconnect, so the selection is a UID resolved at open time.
    /// A selected microphone that is not connected fails the start instead
    /// of capturing from another one (a headset's microphone would switch
    /// the headset into its call profile).
    func testSelectedMicrophoneThatIsNotConnectedFailsStartWithoutOpening() {
        let devices = FakeAudioDeviceQuery()
        let backend = FakeMicBackend()
        let service = makeService(backend: backend, devices: devices)
        service.selectDevice(.device(uid: "usb-mic", name: "USB Mic"))

        let start = startInBackground(service)
        wait(for: [start.finished], timeout: waitTimeout)

        guard case .selectedDeviceNotConnected(let name)? = start.error as? MicCaptureService.CaptureError else {
            return XCTFail("Expected selectedDeviceNotConnected, got \(String(describing: start.error))")
        }
        XCTAssertEqual(name, "USB Mic")
        XCTAssertEqual(
            start.error?.localizedDescription,
            "Selected microphone “USB Mic” isn't connected"
        )
        XCTAssertEqual(
            MicCaptureService.CaptureError.selectedDeviceNotConnected(name: "USB Mic").logDescription,
            "Selected microphone isn't connected",
            "logged descriptions leave out device names"
        )
        settle(0.1)
        XCTAssertEqual(backend.openCount, 0, "no microphone may be opened in place of the selected one")
        XCTAssertEqual(service.captureActivity(), .init(isRestarting: false, captureStartedHostTime: nil))

        // Once connected, the next start opens it under its current ID.
        devices.add(.init(id: 31, uid: "usb-mic", name: "USB Mic", inputChannels: 1))
        startAndWait(service)
        XCTAssertEqual(backend.openedUIDs, ["usb-mic"])
        XCTAssertEqual(devices.mainThreadCalls, 0, "UIDs must be resolved off the main thread")
        service.stopCapture()
    }

    func testSelectedMicrophoneOpensUnderItsCurrentID() {
        let devices = FakeAudioDeviceQuery([
            .init(id: 12, uid: "built-in", name: "MacBook Microphone", inputChannels: 1),
            .init(id: 31, uid: "usb-mic", name: "USB Mic", inputChannels: 2)
        ])
        let backend = FakeMicBackend()
        let service = makeService(backend: backend, devices: devices)
        defer { service.stopCapture() }

        let selection = AudioDeviceSelection.device(uid: "usb-mic", name: "USB Mic")
        let elapsed = measureMainThreadCall { service.selectDevice(selection) }
        XCTAssertEqual(devices.lookups, 0, "selecting a device must not query Core Audio")
        XCTAssertLessThan(elapsed, mainThreadBudget)
        startAndWait(service)

        XCTAssertEqual(backend.openedUIDs, ["usb-mic"])
        XCTAssertEqual(devices.mainThreadCalls, 0)
    }

    /// A Bluetooth microphone that reconnects comes back under a new ID. The
    /// configuration-change restart finds it connected and opens it by its
    /// UID again, without a failure.
    func testConfigurationRestartReopensAMicrophoneThatReconnectedUnderANewID() {
        let devices = FakeAudioDeviceQuery([.init(id: 31, uid: "headset", name: "Headset", inputChannels: 1)])
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.needsRestart = $0.index == 0 }
        let service = makeService(backend: backend, devices: devices)
        defer { service.stopCapture() }
        let failures = FailureRecorder(service)
        service.selectDevice(.device(uid: "headset", name: "Headset"))
        startAndWait(service)

        devices.remove(uid: "headset")
        devices.add(.init(id: 47, uid: "headset", name: "Headset", inputChannels: 1))
        backend.handle(0)?.triggerConfigurationChanges()

        waitUntil("restarted") { backend.handle(1) != nil }
        XCTAssertEqual(backend.openedUIDs, ["headset", "headset"])
        XCTAssertEqual(failures.messages, [])
        XCTAssertEqual(devices.mainThreadCalls, 0)
    }

    func testConfigurationRestartWhileSelectedMicrophoneIsGoneReportsItWithoutFallingBack() {
        let devices = FakeAudioDeviceQuery([.init(id: 31, uid: "headset", name: "Headset", inputChannels: 1)])
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.needsRestart = true }
        let service = makeService(backend: backend, devices: devices)
        defer { service.stopCapture() }
        let failures = FailureRecorder(service)
        service.selectDevice(.device(uid: "headset", name: "Headset"))
        startAndWait(service)

        devices.remove(uid: "headset")
        backend.handle(0)?.triggerConfigurationChanges()

        waitUntil("failure reported") { !failures.messages.isEmpty }
        // The one-line status names the device; the public log does not.
        XCTAssertEqual(failures.messages, ["Selected microphone “Headset” isn't connected"])
        XCTAssertEqual(
            failures.logMessages,
            ["Restart after input configuration change failed: Selected microphone isn't connected"]
        )
        XCTAssertEqual(backend.openCount, 1)
        XCTAssertEqual(backend.handle(0)?.closeCount, 1)
    }

    /// Selections compare by UID: the settings observer re-sending the same
    /// device, even under a new name, keeps capture running, and the newest
    /// name is the one an error shows.
    func testReselectingTheSameMicrophoneUnderANewNameKeepsCapture() {
        let devices = FakeAudioDeviceQuery([.init(id: 31, uid: "usb-mic", name: "USB Mic", inputChannels: 1)])
        let backend = FakeMicBackend()
        let service = makeService(backend: backend, devices: devices)
        service.selectDevice(.device(uid: "usb-mic", name: "USB Mic"))
        startAndWait(service)

        service.selectDevice(.device(uid: "usb-mic", name: "Studio Mic"))
        XCTAssertFalse(service.captureActivity().isRestarting)
        settle(0.2)
        XCTAssertEqual(backend.openCount, 1)
        XCTAssertEqual(backend.handle(0)?.closeCount, 0)

        service.stopCapture()
        devices.remove(uid: "usb-mic")
        let start = startInBackground(service)
        wait(for: [start.finished], timeout: waitTimeout)
        XCTAssertEqual(
            start.error?.localizedDescription,
            "Selected microphone “Studio Mic” isn't connected"
        )
    }

    /// The backend names the microphone in `inputNotReady` and
    /// `selectedDeviceNotConnected`, so a restart after a rename passes it
    /// the new name.
    func testRestartAfterARenameOpensWithTheNewName() {
        let devices = FakeAudioDeviceQuery([.init(id: 31, uid: "usb-mic", name: "USB Mic", inputChannels: 1)])
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.needsRestart = $0.index == 0 }
        let service = makeService(backend: backend, devices: devices)
        defer { service.stopCapture() }
        let failures = FailureRecorder(service)
        service.selectDevice(.device(uid: "usb-mic", name: "USB Mic"))
        startAndWait(service)

        service.selectDevice(.device(uid: "usb-mic", name: "Studio Mic"))
        backend.handle(0)?.triggerConfigurationChanges()

        waitUntil("restarted") { backend.handle(1) != nil }
        XCTAssertEqual(backend.openedUIDs, ["usb-mic", "usb-mic"])
        XCTAssertEqual(backend.openedSelections.map(\.name), ["USB Mic", "Studio Mic"])
        XCTAssertEqual(failures.messages, [])
    }

    /// AppSettings re-sends the selected microphone when the device list
    /// shows it under a new name. Through the real view model and
    /// orchestrator that keeps capture running; another device restarts it.
    @MainActor
    func testAutoSyncKeepsCaptureWhenTheSelectedMicrophoneIsRenamed() async throws {
        let devices = FakeAudioDeviceQuery([
            .init(id: 31, uid: "usb-mic", name: "USB Mic", inputChannels: 1),
            .init(id: 32, uid: "studio-mic", name: "Studio Mic", inputChannels: 1)
        ])
        let backend = FakeMicBackend()
        let service = makeService(backend: backend, devices: devices)
        let inputDevice = CurrentValueSubject<AudioDeviceSelection, Never>(
            .device(uid: "usb-mic", name: "USB Mic")
        )
        let harness = await makeAutoSyncHarness(service: service, inputDevice: inputDevice.eraseToAnyPublisher())
        defer { harness.tearDown() }
        harness.viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { _ in })
        try await waitOnMain("capture started") { service.captureActivity().captureStartedHostTime != nil }
        XCTAssertEqual(backend.openedUIDs, ["usb-mic"])

        inputDevice.send(.device(uid: "usb-mic", name: "Bada's USB Mic"))
        XCTAssertFalse(service.captureActivity().isRestarting)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(backend.openCount, 1)
        XCTAssertEqual(backend.handle(0)?.closeCount, 0)
        XCTAssertFalse(harness.viewModel.isFailed, "\(harness.viewModel.state)")

        inputDevice.send(.device(uid: "studio-mic", name: "Studio Mic"))
        try await waitOnMain("restarted on the other microphone") { backend.handle(1) != nil }
        XCTAssertEqual(backend.openedUIDs, ["usb-mic", "studio-mic"])
        XCTAssertEqual(backend.handle(0)?.closeCount, 1)
    }

    /// The status line has one line: a restart that finds the microphone
    /// gone names it there, without the start error's advice.
    @MainActor
    func testAutoSyncStatusNamesAMicrophoneThatDisappearedDuringARestart() async throws {
        let devices = FakeAudioDeviceQuery([.init(id: 31, uid: "headset", name: "Headset", inputChannels: 1)])
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.needsRestart = true }
        let service = makeService(backend: backend, devices: devices)
        let inputDevice = CurrentValueSubject<AudioDeviceSelection, Never>(
            .device(uid: "headset", name: "Headset")
        )
        let harness = await makeAutoSyncHarness(service: service, inputDevice: inputDevice.eraseToAnyPublisher())
        defer { harness.tearDown() }
        harness.viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { _ in })
        try await waitOnMain("capture started") { service.captureActivity().captureStartedHostTime != nil }

        devices.remove(uid: "headset")
        backend.handle(0)?.triggerConfigurationChanges()

        try await waitOnMain("failure shown") { harness.viewModel.isFailed }
        XCTAssertEqual(harness.viewModel.errorMessage, "Auto Sync failed: Selected microphone “Headset” isn't connected")
        XCTAssertEqual(backend.openCount, 1, "no other microphone is opened")
    }

    // MARK: - Headset microphones (vjdeck/app#16)

    private static let builtInMic = FakeAudioDeviceQuery.Device(
        id: 96, uid: "BuiltInMicrophoneDevice", name: "MacBook Air Microphone", inputChannels: 1,
        transportType: kAudioDeviceTransportTypeBuiltIn
    )
    private static let builtInSpeakers = FakeAudioDeviceQuery.Device(
        id: 101, uid: "BuiltInSpeakerDevice", name: "MacBook Air Speakers", outputChannels: 2,
        transportType: kAudioDeviceTransportTypeBuiltIn
    )
    private static let headsetMic = FakeAudioDeviceQuery.Device(
        id: 120, uid: "50-1B-6A-3B-4D-71:input", name: "JBL Tour Pro 3", inputChannels: 1,
        transportType: kAudioDeviceTransportTypeBluetooth
    )
    private static let headsetOutput = FakeAudioDeviceQuery.Device(
        id: 121, uid: "50-1B-6A-3B-4D-71:output", name: "JBL Tour Pro 3", outputChannels: 2,
        transportType: kAudioDeviceTransportTypeBluetooth
    )

    /// A connected headset that macOS made the default input and output,
    /// and one deck playing to the system default.
    private func headsetSetup() -> (FakeAudioDeviceQuery, DeckOutputSelections) {
        let devices = FakeAudioDeviceQuery(
            [Self.builtInMic, Self.builtInSpeakers, Self.headsetMic, Self.headsetOutput],
            defaultInputDeviceID: Self.headsetMic.id,
            defaultOutputDeviceID: Self.headsetOutput.id
        )
        let decks = DeckOutputSelections()
        _ = decks.add(.systemDefault)
        return (devices, decks)
    }

    func testSystemDefaultOpensTheBuiltInMicrophoneWhileADeckPlaysToTheHeadset() {
        let (devices, decks) = headsetSetup()
        let backend = FakeMicBackend()
        let service = makeService(backend: backend, devices: devices, deckOutputs: decks)
        defer { service.stopCapture() }
        let notices = NoticeRecorder(service)

        startAndWait(service)

        XCTAssertEqual(
            backend.chosenInputs,
            [MicInputChoice(uid: Self.builtInMic.uid, skippedUID: Self.headsetMic.uid)]
        )
        XCTAssertEqual(notices.notices, [.headsetMicrophoneSkipped], "reported before the start returns")
        XCTAssertEqual(devices.mainThreadCalls, 0, "the choice reads Core Audio off the main thread")
    }

    /// A headset that connects during capture becomes the default input,
    /// which makes the capture check its input. While a deck plays to the
    /// headset, capture stays on the built-in microphone and the status says
    /// why; once no deck does, the system default opens the headset's.
    func testHeadsetBecomingTheDefaultInputDuringCaptureIsSkippedWithoutARestart() {
        let devices = FakeAudioDeviceQuery(
            [Self.builtInMic, Self.builtInSpeakers],
            defaultInputDeviceID: Self.builtInMic.id,
            defaultOutputDeviceID: Self.builtInSpeakers.id
        )
        let decks = DeckOutputSelections()
        let deck = decks.add(.systemDefault)
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.followsSystemDefault = true }
        let service = makeService(backend: backend, devices: devices, deckOutputs: decks)
        defer { service.stopCapture() }
        let notices = NoticeRecorder(service)
        let failures = FailureRecorder(service)
        startAndWait(service)
        XCTAssertEqual(backend.chosenInputs, [MicInputChoice(uid: Self.builtInMic.uid)])
        XCTAssertEqual(notices.notices, [])

        devices.add(Self.headsetMic)
        devices.add(Self.headsetOutput)
        devices.setDefaultInputDeviceID(Self.headsetMic.id)
        devices.setDefaultOutputDeviceID(Self.headsetOutput.id)
        backend.handle(0)?.triggerConfigurationChanges()

        waitUntil("skip reported") { notices.notices == [.headsetMicrophoneSkipped] }
        // The notice arrives during the check; restarting clears when it finishes.
        waitUntil("check finished") { !service.captureActivity().isRestarting }
        XCTAssertEqual(backend.openCount, 1, "capture stays on the built-in microphone")
        XCTAssertEqual(backend.handle(0)?.closeCount, 0)

        // The registry tells capture; nothing else changed.
        decks.update(deck, to: .device(uid: Self.builtInSpeakers.uid, name: Self.builtInSpeakers.name))

        waitUntil("restarted") { backend.handle(1) != nil }
        XCTAssertEqual(backend.chosenInputs.map(\.uid), [Self.builtInMic.uid, Self.headsetMic.uid])
        waitUntil("notice cleared") { notices.notices == [.headsetMicrophoneSkipped, nil] }
        XCTAssertEqual(failures.messages, [])
        XCTAssertEqual(devices.mainThreadCalls, 0)
    }

    /// A deck that moves onto the headset whose microphone System Default
    /// opened moves capture to the built-in microphone, and closing that
    /// deck moves it back; no Core Audio change is involved.
    func testDeckMovingOntoOrOffTheHeadsetMovesSystemDefaultCapture() {
        let devices = FakeAudioDeviceQuery(
            [Self.builtInMic, Self.builtInSpeakers, Self.headsetMic, Self.headsetOutput],
            defaultInputDeviceID: Self.headsetMic.id,
            defaultOutputDeviceID: Self.headsetOutput.id
        )
        let decks = DeckOutputSelections()
        let speakers = AudioDeviceSelection.device(uid: Self.builtInSpeakers.uid, name: Self.builtInSpeakers.name)
        let deck = decks.add(speakers)
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.followsSystemDefault = true }
        let service = makeService(backend: backend, devices: devices, deckOutputs: decks)
        defer { service.stopCapture() }
        let notices = NoticeRecorder(service)
        let failures = FailureRecorder(service)
        startAndWait(service)
        XCTAssertEqual(backend.chosenInputs, [MicInputChoice(uid: Self.headsetMic.uid)])

        decks.update(deck, to: .systemDefault)

        waitUntil("moved to the built-in microphone") { backend.handle(1) != nil }
        XCTAssertEqual(backend.chosenInputs.last, MicInputChoice(uid: Self.builtInMic.uid, skippedUID: Self.headsetMic.uid))
        waitUntil("skip reported") { notices.notices == [.headsetMicrophoneSkipped] }

        decks.remove(deck)

        waitUntil("back on the headset microphone") { backend.handle(2) != nil }
        XCTAssertEqual(backend.chosenInputs.last, MicInputChoice(uid: Self.headsetMic.uid))
        waitUntil("notice cleared") { notices.notices == [.headsetMicrophoneSkipped, nil] }
        XCTAssertEqual(backend.openCount, 3)
        XCTAssertEqual(failures.messages, [])
        XCTAssertEqual(devices.mainThreadCalls, 0)
    }

    /// A selected headset microphone stays open as chosen; its warning
    /// follows the decks onto and off the headset without a restart.
    func testSelectedHeadsetMicrophoneWarningFollowsTheDecks() {
        let devices = FakeAudioDeviceQuery(
            [Self.builtInMic, Self.builtInSpeakers, Self.headsetMic, Self.headsetOutput],
            defaultInputDeviceID: Self.builtInMic.id,
            defaultOutputDeviceID: Self.headsetOutput.id
        )
        let decks = DeckOutputSelections()
        let speakers = AudioDeviceSelection.device(uid: Self.builtInSpeakers.uid, name: Self.builtInSpeakers.name)
        let deck = decks.add(speakers)
        let backend = FakeMicBackend()
        let service = makeService(backend: backend, devices: devices, deckOutputs: decks)
        defer { service.stopCapture() }
        let notices = NoticeRecorder(service)
        service.selectDevice(.device(uid: Self.headsetMic.uid, name: Self.headsetMic.name))
        startAndWait(service)
        XCTAssertEqual(backend.chosenInputs.map(\.uid), [Self.headsetMic.uid])
        XCTAssertEqual(notices.notices, [])

        decks.update(deck, to: .systemDefault)
        waitUntil("warning reported") { notices.notices == [.headsetMicrophoneInUse] }

        let second = decks.add(speakers)
        decks.remove(deck)
        waitUntil("warning cleared") { notices.notices == [.headsetMicrophoneInUse, nil] }
        // The removal schedules a debounced check that reports restarting
        // until it finishes; a fixed wait was too short on a slow CI runner.
        decks.remove(second)
        waitUntil("last check finished") { !service.captureActivity().isRestarting }

        XCTAssertEqual(notices.notices, [.headsetMicrophoneInUse, nil])
        XCTAssertEqual(backend.openCount, 1, "the chosen microphone stays open")
        XCTAssertEqual(backend.handle(0)?.closeCount, 0)
        XCTAssertEqual(devices.mainThreadCalls, 0)
    }

    /// Through the real view model and orchestrator: a headset microphone
    /// chosen in Settings opens as chosen with a warning; System Default
    /// skips it; stopping clears the status.
    @MainActor
    func testAutoSyncStatusShowsHeadsetMicrophoneNotices() async throws {
        let (devices, decks) = headsetSetup()
        let backend = FakeMicBackend()
        let service = makeService(backend: backend, devices: devices, deckOutputs: decks)
        let inputDevice = CurrentValueSubject<AudioDeviceSelection, Never>(
            .device(uid: Self.headsetMic.uid, name: Self.headsetMic.name)
        )
        let harness = await makeAutoSyncHarness(service: service, inputDevice: inputDevice.eraseToAnyPublisher())
        defer { harness.tearDown() }

        harness.viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { _ in })
        try await waitOnMain("warning shown") { harness.viewModel.inputNotice != nil }
        XCTAssertEqual(backend.chosenInputs.map(\.uid), [Self.headsetMic.uid])
        XCTAssertEqual(harness.viewModel.inputNotice, .headsetMicrophoneInUse)
        XCTAssertTrue(harness.viewModel.isActive)

        inputDevice.send(.systemDefault)
        try await waitOnMain("skip shown") { harness.viewModel.inputNotice == .headsetMicrophoneSkipped }
        XCTAssertEqual(backend.chosenInputs.map(\.uid), [Self.headsetMic.uid, Self.builtInMic.uid])
        XCTAssertFalse(harness.viewModel.isFailed, "\(harness.viewModel.state)")

        harness.viewModel.stopSync()
        XCTAssertNil(harness.viewModel.inputNotice)
        // A deck change after the stop must not bring a notice back.
        decks.remove(1)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(harness.viewModel.inputNotice)
    }

    // MARK: - Restarts after configuration changes

    func testStopDuringStalledConfigurationRestartReportsNothing() {
        let backend = FakeMicBackend()
        backend.stallOpen(1)
        backend.configureHandle = { $0.needsRestart = $0.index == 0 }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 1)
        let failures = FailureRecorder(service)
        startAndWait(service)

        backend.handle(0)?.triggerConfigurationChanges()
        waitUntil("restart open entered") { backend.openCount == 2 }
        service.stopCapture()

        // Past the restart's start timeout.
        settle(1.3)
        XCTAssertEqual(failures.messages, [])
        backend.releaseOpen(1)
        waitUntil("late handle closed") { backend.handle(1)?.closeCount == 1 }
        settle(0.2)
        XCTAssertEqual(backend.openCount, 2)
        XCTAssertEqual(failures.messages, [])
        XCTAssertEqual(backend.handle(0)?.closeCount, 1)
    }

    func testStopDuringConfigurationRestartPermissionCheckNeverOpens() {
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.needsRestart = true }
        let permission = PermissionCounter(blocksFrom: 1)
        defer { permission.release() }
        let service = makeService(backend: backend, permission: permission)
        let failures = FailureRecorder(service)
        startAndWait(service)

        backend.handle(0)?.triggerConfigurationChanges()
        waitUntil("restart requested permission") { permission.count == 2 }
        waitUntil("old handle closed") { backend.handle(0)?.closeCount == 1 }
        service.stopCapture()
        permission.release()

        settle(0.4)
        XCTAssertEqual(backend.openCount, 1)
        XCTAssertEqual(failures.messages, [])
        XCTAssertFalse(service.captureActivity().isRestarting)
    }

    /// The orchestrator's stop-then-start while a configuration restart's
    /// open is stalled: the new start must really open, after the stale
    /// restart's handle closed, and no stale failure may reach it.
    func testStopThenStartWhileConfigurationRestartOpenIsStalled() {
        let backend = FakeMicBackend()
        backend.stallOpen(1)
        backend.configureHandle = { $0.needsRestart = $0.index == 0 }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        let failures = FailureRecorder(service)
        let recorder = BufferRecorder(service)
        startAndWait(service)
        backend.handle(0)?.triggerConfigurationChanges()
        waitUntil("restart open entered") { backend.openCount == 2 }

        service.stopCapture()
        let restarted = startInBackground(service)
        waitUntil("new open queued") { backend.contextLogCount == 3 }
        backend.releaseOpen(1)

        wait(for: [restarted.finished], timeout: waitTimeout)
        XCTAssertNil(restarted.error)
        waitUntil("stale restart handle closed") { backend.handle(1)?.closeCount == 1 }
        waitUntil("new handle") { backend.handle(2) != nil }
        assertCloseOfOpen(1, finishesBeforeOpen: 2, in: backend)
        backend.handle(2)?.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, 1)
        settle(0.3)
        XCTAssertEqual(backend.openCount, 3)
        XCTAssertEqual(failures.messages, [])
        XCTAssertEqual(backend.handle(2)?.closeCount, 0)
    }

    /// A stop landing right after a configuration restart stopped the old
    /// capture ends the restart, whichever side wins the race: nothing stays
    /// open and nothing is reported. The interleaving where the restart's
    /// start runs between the stop's unlock and its task cancellation cannot
    /// be forced without a hook in production code.
    func testStopAtConfigurationRestartBoundaryLeavesNothingRunning() {
        let backend = FakeMicBackend()
        let serviceBox = ServiceBox()
        backend.configureHandle = { handle in
            guard handle.index == 0 else { return }
            handle.needsRestart = true
            // Once the restart has stopped the old capture, a stop from
            // another thread races the restart's own start.
            handle.onClose = {
                DispatchQueue.global().async { serviceBox.service?.stopCapture() }
            }
        }
        let service = makeService(backend: backend)
        serviceBox.service = service
        let failures = FailureRecorder(service)
        startAndWait(service)

        backend.handle(0)?.triggerConfigurationChanges()

        waitUntil("old handle closed") { backend.handle(0)?.closeCount == 1 }
        settle(0.3)
        let opens = backend.openCount
        for index in 0..<opens {
            waitUntil("handle \(index) closed") {
                backend.handle(index).map { $0.closeCount == 1 } ?? true
            }
        }
        XCTAssertEqual(service.captureActivity(), .init(isRestarting: false, captureStartedHostTime: nil))
        XCTAssertEqual(failures.messages, [])
        settle(0.2)
        XCTAssertEqual(backend.openCount, opens)
    }

    // MARK: - Restart activity (Auto Sync watchdog)

    func testCaptureActivityTracksInternalRestarts() throws {
        let backend = FakeMicBackend()
        backend.stallOpen(1)
        backend.stallOpen(4)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        let failures = FailureRecorder(service)
        XCTAssertEqual(service.captureActivity(), .init(isRestarting: false, captureStartedHostTime: nil))
        startAndWait(service)
        let firstStart = try XCTUnwrap(service.captureActivity().captureStartedHostTime)
        XCTAssertFalse(service.captureActivity().isRestarting)

        // From the step that stops the old capture until the new one captures.
        service.selectDevice(42)
        XCTAssertEqual(service.captureActivity(), .init(isRestarting: true, captureStartedHostTime: nil))
        waitUntil("restart open entered") { backend.openCount == 2 }
        XCTAssertTrue(service.captureActivity().isRestarting)
        backend.releaseOpen(1)
        waitUntil("restart capturing") { service.captureActivity().captureStartedHostTime != nil }
        XCTAssertFalse(service.captureActivity().isRestarting)
        XCTAssertGreaterThan(try XCTUnwrap(service.captureActivity().captureStartedHostTime), firstStart)

        // A failed restart is still restarting while its failure is reported.
        backend.handle(1)?.needsRestart = true
        backend.failNextOpen = true
        backend.handle(1)?.triggerConfigurationChanges()
        waitUntil("failure reported") { !failures.messages.isEmpty }
        XCTAssertEqual(failures.restartingAtReport, [true])
        waitUntil("restart ended") { !service.captureActivity().isRestarting }
        XCTAssertNil(service.captureActivity().captureStartedHostTime)

        // A stop ends a stalled restart.
        startAndWait(service)
        service.selectDevice(7)
        waitUntil("restart open entered") { backend.openCount == 5 }
        XCTAssertTrue(service.captureActivity().isRestarting)
        service.stopCapture()
        XCTAssertEqual(service.captureActivity(), .init(isRestarting: false, captureStartedHostTime: nil))
    }

    @MainActor
    func testAutoSyncWatchdogWaitsForStalledRestartAndReportsItsTimeout() async throws {
        let backend = FakeMicBackend()
        backend.stallOpen(1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 1)
        let harness = await makeAutoSyncHarness(service: service)
        defer { harness.tearDown() }
        harness.viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { _ in })
        try await waitOnMain("capture started") { service.captureActivity().captureStartedHostTime != nil }

        harness.orchestrator.setInputDevice(harness.otherDevice)
        try await waitOnMain("restart open entered") { backend.openCount == 2 }
        // Far past every watchdog timeout, on the watchdog's clock only.
        harness.clock.offset = 100
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(harness.viewModel.isFailed, "\(harness.viewModel.state)")

        try await waitOnMain("restart timed out") { harness.viewModel.isFailed }
        XCTAssertEqual(
            harness.viewModel.errorMessage,
            "Auto Sync failed: Microphone did not start within 1 second. The audio device may not be responding."
        )
    }

    @MainActor
    func testAutoSyncWatchdogReportsStalledAudioAfterCompletedRestart() async throws {
        let backend = FakeMicBackend()
        backend.stallOpen(1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 3)
        let harness = await makeAutoSyncHarness(service: service)
        defer { harness.tearDown() }
        harness.viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { _ in })
        try await waitOnMain("capture started") { service.captureActivity().captureStartedHostTime != nil }

        harness.orchestrator.setInputDevice(harness.otherDevice)
        try await waitOnMain("restart open entered") { backend.openCount == 2 }
        harness.clock.offset = 100
        // The real stall makes the pre-restart baseline older than the
        // restarted capture's by at least this long.
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(harness.viewModel.isFailed, "\(harness.viewModel.state)")

        // With this offset the pre-restart baseline is past the 2.5 s audio
        // timeout (1.25 + 2 s), while the restarted capture's baseline has
        // over a second of headroom.
        harness.clock.offset = 1.25
        backend.releaseOpen(1)
        try await waitOnMain("restart capturing") {
            backend.handle(1) != nil && !service.captureActivity().isRestarting
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(harness.viewModel.isFailed, "\(harness.viewModel.state)")

        // The restarted capture never delivers audio.
        harness.clock.offset = 3
        try await waitOnMain("audio stall reported") { harness.viewModel.isFailed }
        XCTAssertEqual(harness.viewModel.errorMessage, "Auto Sync failed: Microphone input stopped delivering audio")
    }

    @MainActor
    func testStartTimeoutSurfacesAsAutoSyncFailure() async throws {
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 0.3)
        let harness = await makeAutoSyncHarness(service: service)
        defer { harness.tearDown() }

        harness.viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { _ in })

        try await waitOnMain("start timed out") { harness.viewModel.isFailed }
        XCTAssertEqual(
            harness.viewModel.errorMessage,
            "Microphone did not start within 0.3 seconds. The audio device may not be responding."
        )
    }

    // MARK: - Pending configuration checks (Auto Sync watchdog)

    /// A session error or disconnect is posted after audio stopped, so audio
    /// pauses from the change until the restart decision; a check stuck in
    /// Core Audio must not look like a dead microphone.
    func testStalledConfigurationCheckIsReportedAsRestarting() throws {
        let backend = FakeMicBackend()
        backend.configureHandle = { handle in
            guard handle.index == 0 else { return }
            handle.needsRestart = true
            handle.stallsCheck = true
        }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        startAndWait(service)
        let handle = try XCTUnwrap(backend.handle(0))
        let startedAt = try XCTUnwrap(service.captureActivity().captureStartedHostTime)
        XCTAssertFalse(service.captureActivity().isRestarting)

        handle.fireConfigurationChangeNow()
        XCTAssertEqual(service.captureActivity(), .init(isRestarting: true, captureStartedHostTime: startedAt))
        waitUntil("check entered") { handle.checkCount == 1 }
        settle(0.3)
        XCTAssertEqual(service.captureActivity(), .init(isRestarting: true, captureStartedHostTime: startedAt))

        // The restart decision hands over to the restart without a gap.
        backend.releaseStalls()
        waitUntil("restart capturing") {
            let activity = service.captureActivity()
            if !activity.isRestarting {
                XCTAssertGreaterThan(activity.captureStartedHostTime ?? 0, startedAt)
            }
            return backend.handle(1) != nil && !activity.isRestarting
        }
    }

    func testKeepDecisionEndsPendingConfigurationCheck() throws {
        let backend = FakeMicBackend()
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        startAndWait(service)
        let handle = try XCTUnwrap(backend.handle(0))
        let startedAt = service.captureActivity().captureStartedHostTime

        handle.fireConfigurationChangeNow()
        XCTAssertTrue(service.captureActivity().isRestarting)

        waitUntil("capture kept") { handle.checkCount == 1 && !service.captureActivity().isRestarting }
        XCTAssertEqual(service.captureActivity().captureStartedHostTime, startedAt)
        XCTAssertEqual(backend.openCount, 1)
        XCTAssertEqual(handle.closeCount, 0)
    }

    /// A change that arrives while a check decides to keep capture still
    /// waits for its own check, so the pending state must not end early.
    func testChangeDuringKeepDecisionStaysPendingUntilItsOwnCheck() throws {
        let backend = FakeMicBackend()
        backend.configureHandle = { handle in
            handle.onCheck = { [weak handle] in
                guard let handle, handle.checkCount == 1 else { return }
                handle.fireConfigurationChangeNow()
                handle.stallsCheck = true
            }
        }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        defer { service.stopCapture() }
        startAndWait(service)
        let handle = try XCTUnwrap(backend.handle(0))

        handle.fireConfigurationChangeNow()

        waitUntil("second check entered") { handle.checkCount == 2 }
        XCTAssertTrue(service.captureActivity().isRestarting)
        backend.releaseStalls()
        waitUntil("capture kept") { !service.captureActivity().isRestarting }
        XCTAssertEqual(backend.openCount, 1)
        XCTAssertEqual(handle.closeCount, 0)
    }

    /// A check stuck in Core Audio counts as restarting only up to the start
    /// timeout; after that the watchdog judges the capture by its audio.
    func testPendingConfigurationCheckIsBoundedByStartTimeout() throws {
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.stallsCheck = true }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 1)
        defer { service.stopCapture() }
        startAndWait(service)
        let handle = try XCTUnwrap(backend.handle(0))
        let startedAt = service.captureActivity().captureStartedHostTime

        let changedAt = CACurrentMediaTime()
        handle.fireConfigurationChangeNow()
        waitUntil("check entered") { handle.checkCount == 1 }
        XCTAssertTrue(service.captureActivity().isRestarting)

        waitUntil("bound reached") { !service.captureActivity().isRestarting }
        XCTAssertGreaterThanOrEqual(CACurrentMediaTime() - changedAt, 1)
        XCTAssertEqual(service.captureActivity().captureStartedHostTime, startedAt)
        XCTAssertEqual(handle.closeCount, 0)
    }

    /// Changes arriving faster than the debounce postpone the check; the
    /// capture counts as restarting from the first change, up to the bound.
    func testBurstOfConfigurationChangesIsRestartingUpToTheBound() throws {
        let backend = FakeMicBackend()
        // A check that slips in between changes never decides.
        backend.configureHandle = { $0.stallsCheck = true }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 1)
        defer { service.stopCapture() }
        startAndWait(service)
        let handle = try XCTUnwrap(backend.handle(0))

        var early: [Bool] = []
        var late: [Bool] = []
        let began = CACurrentMediaTime()
        while CACurrentMediaTime() - began < 1.6 {
            handle.fireConfigurationChangeNow()
            let elapsed = CACurrentMediaTime() - began
            let restarting = service.captureActivity().isRestarting
            if elapsed < 0.9 {
                early.append(restarting)
            } else if elapsed > 1.1 {
                late.append(restarting)
            }
            settle(0.05)
        }

        XCTAssertFalse(early.isEmpty)
        XCTAssertFalse(late.isEmpty)
        XCTAssertTrue(early.allSatisfy { $0 }, "not restarting during the burst: \(early)")
        XCTAssertTrue(late.allSatisfy { !$0 }, "still restarting past the bound: \(late)")
    }

    @MainActor
    func testAutoSyncWatchdogWaitsForStalledConfigurationCheck() async throws {
        let backend = FakeMicBackend()
        backend.configureHandle = { handle in
            guard handle.index == 0 else { return }
            handle.needsRestart = true
            handle.stallsCheck = true
        }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 3)
        let harness = await makeAutoSyncHarness(service: service)
        defer { harness.tearDown() }
        harness.viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { _ in })
        try await waitOnMain("capture started") { service.captureActivity().captureStartedHostTime != nil }
        let handle = try XCTUnwrap(backend.handle(0))

        handle.triggerConfigurationChanges()
        try await waitOnMain("check entered") { handle.checkCount == 1 }
        // Far past every watchdog timeout, on the watchdog's clock only; the
        // pending check's bound runs on real time.
        harness.clock.offset = 100
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(harness.viewModel.isFailed, "\(harness.viewModel.state)")

        harness.clock.offset = 0
        backend.releaseStalls()
        try await waitOnMain("restart capturing") {
            backend.handle(1) != nil && !service.captureActivity().isRestarting
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(harness.viewModel.isFailed, "\(harness.viewModel.state)")
    }

    @MainActor
    func testAutoSyncWatchdogReportsStalledAudioOnceStuckCheckPassesTheBound() async throws {
        let backend = FakeMicBackend()
        backend.configureHandle = { $0.stallsCheck = $0.index == 0 }
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 2)
        let harness = await makeAutoSyncHarness(service: service)
        defer { harness.tearDown() }
        harness.viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { _ in })
        try await waitOnMain("capture started") { service.captureActivity().captureStartedHostTime != nil }
        let handle = try XCTUnwrap(backend.handle(0))

        let changedAt = CACurrentMediaTime()
        handle.triggerConfigurationChanges()
        try await waitOnMain("check entered") { handle.checkCount == 1 }
        harness.clock.offset = 100
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(harness.viewModel.isFailed, "\(harness.viewModel.state)")

        try await waitOnMain("audio stall reported") { harness.viewModel.isFailed }
        XCTAssertGreaterThanOrEqual(CACurrentMediaTime() - changedAt, 2)
        XCTAssertEqual(harness.viewModel.errorMessage, "Auto Sync failed: Microphone input stopped delivering audio")
    }

    // MARK: - Pending starts, busy queue, diagnostics, release

    /// A start issued while another is pending returns at once without
    /// opening again; only the pending start reports its outcome.
    func testStartWhileAnotherIsPendingReturnsWithoutOpeningAgain() {
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 1)
        let first = startInBackground(service)
        waitUntil("open entered") { backend.openCount == 1 }

        let second = startInBackground(service)
        wait(for: [second.finished], timeout: 0.8)
        XCTAssertNil(second.error)
        XCTAssertNil(first.elapsed, "the pending start is still waiting for its open")

        wait(for: [first.finished], timeout: waitTimeout)
        guard case .startTimedOut? = first.error as? MicCaptureService.CaptureError else {
            return XCTFail("Expected startTimedOut, got \(String(describing: first.error))")
        }
        backend.releaseStalls()
        waitUntil("late handle closed") { backend.handle(0)?.closeCount == 1 }
        XCTAssertEqual(backend.openCount, 1)
    }

    /// A start whose open never left the lifecycle queue's backlog says
    /// the device is busy instead of blaming the device.
    func testStartQueuedBehindStalledOpenTimesOutAsBusy() {
        let backend = FakeMicBackend(stalledOpens: 1)
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend, startTimeout: 0.3)
        let first = startInBackground(service)
        wait(for: [first.finished], timeout: waitTimeout)
        guard case .startTimedOut? = first.error as? MicCaptureService.CaptureError else {
            return XCTFail("Expected startTimedOut, got \(String(describing: first.error))")
        }
        XCTAssertEqual(backend.activeOpens, 1, "the timed-out open still holds the lifecycle queue")

        let second = startInBackground(service)
        wait(for: [second.finished], timeout: waitTimeout)
        guard case .deviceBusy? = second.error as? MicCaptureService.CaptureError else {
            return XCTFail("Expected deviceBusy, got \(String(describing: second.error))")
        }
        XCTAssertEqual(
            second.error?.localizedDescription,
            "Microphone is still busy finishing an earlier start or stop. If this keeps happening, restart VJDeck."
        )

        // Device context is logged when each open is queued and again on each
        // timeout, while the lifecycle queue is still stalled.
        waitUntil("context logged") { backend.contextLogCount == 4 }
        let generations = backend.openedGenerations
        XCTAssertEqual(generations.count, 1)
        let firstGeneration = generations[0]
        XCTAssertEqual(backend.events.filter { event in
            if case .contextLogged = event { return true }
            return false
        }, [
            .contextLogged(generation: firstGeneration),
            .contextLogged(generation: firstGeneration),
            .contextLogged(generation: firstGeneration + 1),
            .contextLogged(generation: firstGeneration + 1)
        ])

        backend.releaseStalls()
        waitUntil("late handle closed") { backend.handle(0)?.closeCount == 1 }
        settle(0.1)
        XCTAssertEqual(backend.openCount, 1, "the busy start's open is skipped")
    }

    /// Device diagnostics that stall never delay or block capture.
    func testStalledDeviceDiagnosticsNeverDelayCapture() {
        let backend = FakeMicBackend()
        backend.stallsDeviceContext = true
        defer { backend.releaseStalls() }
        let service = makeService(backend: backend)
        let recorder = BufferRecorder(service)

        let start = startInBackground(service)
        wait(for: [start.finished], timeout: 1)
        XCTAssertNil(start.error)
        backend.handle(0)?.push(Self.makeBuffer())
        XCTAssertEqual(recorder.count, 1)
        XCTAssertEqual(backend.contextLogCount, 0)

        service.stopCapture()
        waitUntil("handle closed") { backend.handle(0)?.closeCount == 1 }
        startAndWait(service)
        XCTAssertEqual(backend.openCount, 2)
        service.stopCapture()
    }

    func testReleasingTheServiceWhileCapturingClosesTheDevice() {
        let backend = FakeMicBackend()
        var service: MicCaptureService? = makeService(backend: backend)
        weak var weakService: MicCaptureService?
        weakService = service
        startAndWait(service!)
        XCTAssertNotNil(backend.handle(0))

        service = nil
        waitUntil("service released") { weakService == nil }
        waitUntil("handle closed") { backend.handle(0)?.closeCount == 1 }
    }

    // MARK: - Helpers

    /// Releases every waiter once, either explicitly or after its timeout.
    fileprivate final class Gate: @unchecked Sendable {
        private let group = DispatchGroup()
        private let lock = NSLock()
        private var released = false

        init() {
            group.enter()
        }

        func wait(upTo timeout: TimeInterval) {
            _ = group.wait(timeout: .now() + timeout)
        }

        func release() {
            lock.lock()
            defer { lock.unlock() }
            guard !released else { return }
            released = true
            group.leave()
        }
    }

    /// A stall that nobody releases ends after this long.
    private static let stallAutoRelease: TimeInterval = 4

    final class FakeHandle: MicCaptureHandle, @unchecked Sendable {
        let index: Int
        /// What the open chose to capture.
        let choice: MicInputChoice
        private let request: MicCaptureOpenRequest
        private let gate: Gate
        private let eventLog: EventLog
        private let lock = NSLock()
        private var closeCallsStorage = 0
        private var closes = 0
        private var checks = 0
        private var activeChecks = 0
        private var maxConcurrentChecksStorage = 0
        private var needsRestartStorage = false
        private var stallsCloseStorage = false
        private var stallsCheckStorage = false
        private var onCheckStorage: (() -> Void)?
        private var onCloseStorage: (() -> Void)?
        private var inputNoticeStorage: MicInputNotice?
        private var followsSystemDefaultStorage = false

        /// `choice` is what the open chose; its notice is the handle's.
        fileprivate init(
            index: Int,
            request: MicCaptureOpenRequest,
            choice: MicInputChoice,
            gate: Gate,
            eventLog: EventLog
        ) {
            self.index = index
            self.request = request
            self.choice = choice
            self.gate = gate
            self.eventLog = eventLog
            inputNoticeStorage = choice.notice
        }

        var selection: AudioDeviceSelection { request.selection }
        var generation: UInt64 { request.generation }
        var closeCalls: Int { locked { closeCallsStorage } }
        var closeCount: Int { locked { closes } }
        var checkCount: Int { locked { checks } }
        var maxConcurrentChecks: Int { locked { maxConcurrentChecksStorage } }

        var needsRestart: Bool {
            get { locked { needsRestartStorage } }
            set { locked { needsRestartStorage = newValue } }
        }

        /// `close()` waits for the backend's stall gate.
        var stallsClose: Bool {
            get { locked { stallsCloseStorage } }
            set { locked { stallsCloseStorage = newValue } }
        }

        /// The restart check waits for the backend's stall gate.
        var stallsCheck: Bool {
            get { locked { stallsCheckStorage } }
            set { locked { stallsCheckStorage = newValue } }
        }

        /// Runs inside the restart check, on the lifecycle queue.
        var onCheck: (() -> Void)? {
            get { locked { onCheckStorage } }
            set { locked { onCheckStorage = newValue } }
        }

        /// Runs inside `close()`, on the lifecycle queue.
        var onClose: (() -> Void)? {
            get { locked { onCloseStorage } }
            set { locked { onCloseStorage = newValue } }
        }

        var inputNotice: MicInputNotice? {
            get { locked { inputNoticeStorage } }
            set { locked { inputNoticeStorage = newValue } }
        }

        /// Like the real system default capture: the restart check also
        /// restarts when the choice moved off the opened input.
        var followsSystemDefault: Bool {
            get { locked { followsSystemDefaultStorage } }
            set { locked { followsSystemDefaultStorage = newValue } }
        }

        func close() {
            eventLog.record(.closeBegan(generation: generation))
            let (stalls, hook) = locked { () -> (Bool, (() -> Void)?) in
                closeCallsStorage += 1
                return (stallsCloseStorage, onCloseStorage)
            }
            if stalls {
                gate.wait(upTo: MicCaptureServiceLifecycleTests.stallAutoRelease)
            }
            hook?()
            locked { closes += 1 }
            eventLog.record(.closeEnded(generation: generation))
        }

        func needsRestartAfterConfigurationChange() -> Bool {
            let (stalls, hook, preset, follows) = locked { () -> (Bool, (() -> Void)?, Bool, Bool) in
                checks += 1
                activeChecks += 1
                maxConcurrentChecksStorage = max(maxConcurrentChecksStorage, activeChecks)
                return (stallsCheckStorage, onCheckStorage, needsRestartStorage, followsSystemDefaultStorage)
            }
            if stalls {
                gate.wait(upTo: MicCaptureServiceLifecycleTests.stallAutoRelease)
            }
            hook?()
            // The real check, with `needsRestart` standing for a session
            // that stopped or lost its device.
            let outcome = AVCaptureSessionMicBackend.configurationCheck(
                isRunning: true,
                hadRuntimeError: false,
                isDeviceConnected: !preset,
                openedDeviceUID: choice.uid ?? "",
                followsSystemDefault: follows,
                choice: request.chooseInput()
            ).outcome
            if case .keep(let notice) = outcome {
                inputNotice = notice
            }
            locked { activeChecks -= 1 }
            return outcome == .restart
        }

        /// Simulates the capture delivering a buffer.
        func push(_ buffer: AVAudioPCMBuffer) {
            request.deliverBuffer(buffer, AVAudioTime(hostTime: mach_absolute_time()))
        }

        /// Simulates a configuration change posted `count` times in a row
        /// from one non-main thread.
        func triggerConfigurationChanges(count: Int = 1) {
            let request = self.request
            DispatchQueue.global().async {
                for _ in 0..<count {
                    request.configurationChanged()
                }
            }
        }

        /// Posts a configuration change synchronously on the calling thread.
        func fireConfigurationChangeNow() {
            request.configurationChanged()
        }

        private func locked<T>(_ body: () throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body()
        }
    }

    enum Event: Equatable {
        /// The service logs device context right after it queues an open,
        /// and again when a start times out.
        case contextLogged(generation: UInt64)
        case openBegan(generation: UInt64)
        case openEnded(generation: UInt64)
        case closeBegan(generation: UInt64)
        case closeEnded(generation: UInt64)
    }

    fileprivate final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Event] = []

        var events: [Event] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        func record(_ event: Event) {
            lock.lock()
            storage.append(event)
            lock.unlock()
        }
    }

    final class FakeMicBackend: MicCaptureBackend, @unchecked Sendable {
        private let lock = NSLock()
        private let gate = Gate()
        private let eventLog = EventLog()
        private var stallsRemaining: Int
        private var openGates: [Int: Gate] = [:]
        private var handles: [Int: FakeHandle] = [:]
        private var requests: [MicCaptureOpenRequest] = []
        private var choices: [MicInputChoice] = []
        private var generations: [UInt64] = []
        private var activeOpensStorage = 0
        private var maxConcurrentOpensStorage = 0
        private var failNextOpenStorage = false
        private var checksIsCurrentAfterStallStorage = false
        private var stallsDeviceContextStorage = false
        private var configureHandleStorage: ((FakeHandle) -> Void)?
        private var teardownBeforeNoAudioFailureStorage: TimeInterval?

        /// The first `stalledOpens` opens stall until `releaseStalls()`.
        init(stalledOpens: Int = 0) {
            stallsRemaining = stalledOpens
        }

        var failNextOpen: Bool {
            get { locked { failNextOpenStorage } }
            set { locked { failNextOpenStorage = newValue } }
        }

        /// `logDeviceContext` waits for the stall gate, like a wedged HAL query.
        var stallsDeviceContext: Bool {
            get { locked { stallsDeviceContextStorage } }
            set { locked { stallsDeviceContextStorage = newValue } }
        }

        /// Like the real backend: after a stall, give up if the start was abandoned.
        var checksIsCurrentAfterStall: Bool {
            get { locked { checksIsCurrentAfterStallStorage } }
            set { locked { checksIsCurrentAfterStallStorage = newValue } }
        }

        /// Like the real backend on a device that sends no audio: the next
        /// open waits until the backend's give-up time, closes its session
        /// for this long, then fails with `noAudioAfterStart`.
        var teardownBeforeNoAudioFailure: TimeInterval? {
            get { locked { teardownBeforeNoAudioFailureStorage } }
            set { locked { teardownBeforeNoAudioFailureStorage = newValue } }
        }

        /// Runs on the lifecycle queue before `open` returns the handle.
        var configureHandle: ((FakeHandle) -> Void)? {
            get { locked { configureHandleStorage } }
            set { locked { configureHandleStorage = newValue } }
        }

        var openCount: Int { locked { requests.count } }
        /// What each open chose to capture, in open order.
        var chosenInputs: [MicInputChoice] { locked { choices } }
        /// The selection of each open, in open order. Selections compare by
        /// UID; `name` is what the backend shows in its errors.
        var openedSelections: [AudioDeviceSelection] { locked { requests.map(\.selection) } }
        /// The selected UID of each open, in open order; nil for the system
        /// default. The backend opens devices by UID.
        var openedUIDs: [String?] { openedSelections.map(\.uid) }
        /// The start deadline each open was given.
        var openedStartDeadlines: [UInt64] { locked { requests.map(\.startDeadline) } }
        /// Capture generation of each open, in open order.
        var openedGenerations: [UInt64] { locked { generations } }
        var activeOpens: Int { locked { activeOpensStorage } }
        var maxConcurrentOpens: Int { locked { maxConcurrentOpensStorage } }
        var events: [Event] { eventLog.events }
        var contextLogCount: Int {
            events.filter { if case .contextLogged = $0 { return true } else { return false } }.count
        }

        /// Open number `index` (zero-based) stalls until `releaseOpen(_:)`
        /// or `releaseStalls()`.
        func stallOpen(_ index: Int) {
            locked { openGates[index] = Gate() }
        }

        func releaseOpen(_ index: Int) {
            locked { openGates[index] }?.release()
        }

        func handle(_ index: Int) -> FakeHandle? {
            locked { handles[index] }
        }

        /// What open number `index` was asked for, also while it stalls.
        func requestOfOpen(_ index: Int) -> MicCaptureOpenRequest? {
            locked { requests.indices.contains(index) ? requests[index] : nil }
        }

        func waitForHandle(_ index: Int, timeout: TimeInterval = 3) async throws -> FakeHandle {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let handle = handle(index) { return handle }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Timed out waiting for open #\(index) to return a handle")
            throw WaitTimeout()
        }

        func releaseStalls() {
            gate.release()
            locked { Array(openGates.values) }.forEach { $0.release() }
        }

        func open(_ request: MicCaptureOpenRequest) throws -> MicCaptureHandle {
            eventLog.record(.openBegan(generation: request.generation))
            defer { eventLog.record(.openEnded(generation: request.generation)) }
            let (index, stallGate, shouldFail, checksIsCurrent, configure, noAudioTeardown) = locked {
                () -> (Int, Gate?, Bool, Bool, ((FakeHandle) -> Void)?, TimeInterval?) in
                let index = requests.count
                requests.append(request)
                generations.append(request.generation)
                activeOpensStorage += 1
                maxConcurrentOpensStorage = max(maxConcurrentOpensStorage, activeOpensStorage)
                var stallGate = openGates[index]
                if stallGate == nil, stallsRemaining > 0 {
                    stallsRemaining -= 1
                    stallGate = gate
                }
                let shouldFail = failNextOpenStorage
                failNextOpenStorage = false
                let noAudioTeardown = teardownBeforeNoAudioFailureStorage
                teardownBeforeNoAudioFailureStorage = nil
                return (
                    index, stallGate, shouldFail, checksIsCurrentAfterStallStorage, configureHandleStorage,
                    noAudioTeardown
                )
            }
            defer { locked { activeOpensStorage -= 1 } }

            if let stallGate {
                stallGate.wait(upTo: MicCaptureServiceLifecycleTests.stallAutoRelease)
                if checksIsCurrent, !request.isCurrent() {
                    throw CancellationError()
                }
            }
            if shouldFail {
                throw MicCaptureService.CaptureError.captureStartFailed(nil)
            }
            if let noAudioTeardown {
                let giveUp = AVCaptureSessionMicBackend.giveUpTime(startDeadline: request.startDeadline)
                let now = MicCaptureLog.now()
                if giveUp > now {
                    Thread.sleep(forTimeInterval: Double(giveUp - now) / 1_000_000_000)
                }
                Thread.sleep(forTimeInterval: noAudioTeardown)
                throw MicCaptureService.CaptureError.noAudioAfterStart(seconds: 1)
            }

            // As the real backend does once it found the device.
            let choice = request.chooseInput()
            locked { choices.append(choice) }
            let handle = FakeHandle(index: index, request: request, choice: choice, gate: gate, eventLog: eventLog)
            configure?(handle)
            locked { handles[index] = handle }
            return handle
        }

        func logDeviceContext(generation: UInt64, selection: AudioDeviceSelection, selectedDeviceID: AudioDeviceID?) {
            if stallsDeviceContext {
                gate.wait(upTo: MicCaptureServiceLifecycleTests.stallAutoRelease)
            }
            eventLog.record(.contextLogged(generation: generation))
        }

        private func locked<T>(_ body: () throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body()
        }
    }

    private final class ServiceBox: @unchecked Sendable {
        weak var service: MicCaptureService?
    }

    private final class PermissionCounter: @unchecked Sendable {
        private let lock = NSLock()
        private let blocksFrom: Int?
        private var countStorage = 0
        private var released = false
        private var waiters: [CheckedContinuation<Bool, Never>] = []

        /// Grants every check; checks from the `blocksFrom`-th on (zero-based)
        /// first wait for `release()`, like an open permission prompt.
        init(blocksFrom: Int? = nil) {
            self.blocksFrom = blocksFrom
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return countStorage
        }

        func check() async -> Bool {
            await withCheckedContinuation { continuation in
                lock.lock()
                let index = countStorage
                countStorage += 1
                guard let blocksFrom, index >= blocksFrom, !released else {
                    lock.unlock()
                    continuation.resume(returning: true)
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
        }

        func release() {
            lock.lock()
            released = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            pending.forEach { $0.resume(returning: true) }
        }
    }

    private final class BufferRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var countStorage = 0
        private var lastFrameLengthStorage: AVAudioFrameCount = 0

        init(_ service: MicCaptureService) {
            service.setAudioBufferHandler { [weak self] buffer, _ in
                self?.record(buffer)
            }
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return countStorage
        }

        var lastFrameLength: AVAudioFrameCount {
            lock.lock()
            defer { lock.unlock() }
            return lastFrameLengthStorage
        }

        private func record(_ buffer: AVAudioPCMBuffer) {
            lock.lock()
            countStorage += 1
            lastFrameLengthStorage = buffer.frameLength
            lock.unlock()
        }
    }

    private final class FailureRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private weak var service: MicCaptureService?
        private var failuresStorage: [AudioSyncFailure] = []
        private var restartingStorage: [Bool] = []

        init(_ service: MicCaptureService) {
            self.service = service
            service.setCaptureFailureHandler { [weak self] failure in
                self?.record(failure)
            }
        }

        /// What the Auto Sync status shows.
        var messages: [String] {
            lock.lock()
            defer { lock.unlock() }
            return failuresStorage.map(\.message)
        }

        /// What is logged `.public`.
        var logMessages: [String] {
            lock.lock()
            defer { lock.unlock() }
            return failuresStorage.map(\.logMessage)
        }

        /// `captureActivity().isRestarting` as seen by each report.
        var restartingAtReport: [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return restartingStorage
        }

        private func record(_ failure: AudioSyncFailure) {
            let restarting = service?.captureActivity().isRestarting ?? false
            lock.lock()
            failuresStorage.append(failure)
            restartingStorage.append(restarting)
            lock.unlock()
        }
    }

    private final class NoticeRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var noticesStorage: [MicInputNotice?] = []

        init(_ service: MicCaptureService) {
            service.setInputNoticeHandler { [weak self] notice in
                self?.record(notice)
            }
        }

        var notices: [MicInputNotice?] {
            lock.lock()
            defer { lock.unlock() }
            return noticesStorage
        }

        private func record(_ notice: MicInputNotice?) {
            lock.lock()
            noticesStorage.append(notice)
            lock.unlock()
        }
    }

    private final class StartOutcome: @unchecked Sendable {
        let finished = XCTestExpectation(description: "start finished")
        private let lock = NSLock()
        private var errorStorage: Error?
        private var elapsedStorage: TimeInterval?

        var error: Error? {
            lock.lock()
            defer { lock.unlock() }
            return errorStorage
        }

        var elapsed: TimeInterval? {
            lock.lock()
            defer { lock.unlock() }
            return elapsedStorage
        }

        func record(error: Error?, elapsed: TimeInterval) {
            lock.lock()
            errorStorage = error
            elapsedStorage = elapsed
            lock.unlock()
            finished.fulfill()
        }
    }

    /// Resumes its continuation once, from whichever side finishes first.
    private final class DeadlineRace<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?

        func install(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        @discardableResult
        func resume(_ result: Result<T, Error>) -> Bool {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
            return continuation != nil
        }
    }

    private struct WaitTimeout: Error {}

    /// By default every UID from `selectDevice(_ deviceID:)` resolves to
    /// its number, so tests pick device numbers freely, and no deck plays.
    private func makeService(
        backend: FakeMicBackend,
        devices: FakeAudioDeviceQuery = FakeAudioDeviceQuery(resolvesNumberedUIDs: true),
        deckOutputs: DeckOutputSelections = DeckOutputSelections(),
        startTimeout: TimeInterval = 10,
        permission: PermissionCounter = PermissionCounter()
    ) -> MicCaptureService {
        MicCaptureService(
            backend: backend,
            deviceDirectory: AudioDeviceDirectory(query: devices),
            deckOutputs: deckOutputs,
            builtInMicrophoneIsOff: { false },
            permissionCheck: { await permission.check() },
            startTimeout: startTimeout
        )
    }

    private func startInBackground(_ service: MicCaptureService) -> StartOutcome {
        let outcome = StartOutcome()
        let began = CFAbsoluteTimeGetCurrent()
        Task.detached {
            do {
                try await service.startContinuousCapture()
                outcome.record(error: nil, elapsed: CFAbsoluteTimeGetCurrent() - began)
            } catch {
                outcome.record(error: error, elapsed: CFAbsoluteTimeGetCurrent() - began)
            }
        }
        return outcome
    }

    /// Starts capture from the main thread and waits (bounded) for success.
    private func startAndWait(
        _ service: MicCaptureService,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let start = startInBackground(service)
        wait(for: [start.finished], timeout: waitTimeout)
        XCTAssertNil(start.error, file: file, line: line)
    }

    /// Runs `operation` but stops waiting after `seconds`, so a start that
    /// never resumes fails the test instead of hanging the run.
    private func withDeadline<T: Sendable>(
        _ seconds: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let race = DeadlineRace<T>()
        do {
            return try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                let task = Task.detached {
                    do {
                        race.resume(.success(try await operation()))
                    } catch {
                        race.resume(.failure(error))
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                    if race.resume(.failure(WaitTimeout())) {
                        task.cancel()
                    }
                }
            }
        } catch is WaitTimeout {
            XCTFail("Operation did not finish within \(seconds)s", file: file, line: line)
            throw WaitTimeout()
        }
    }

    static func makeBuffer() -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256)!
        buffer.frameLength = 256
        for index in 0..<256 { buffer.floatChannelData![0][index] = 0.1 }
        return buffer
    }

    /// The Auto Sync watchdog's clock: CACurrentMediaTime shifted by
    /// `offset`, so a test can age activity without waiting.
    private final class WatchdogClock: @unchecked Sendable {
        private let lock = NSLock()
        private var offsetStorage: TimeInterval = 0

        var offset: TimeInterval {
            get {
                lock.lock()
                defer { lock.unlock() }
                return offsetStorage
            }
            set {
                lock.lock()
                offsetStorage = newValue
                lock.unlock()
            }
        }

        func now() -> TimeInterval {
            CACurrentMediaTime() + offset
        }
    }

    /// The real SyncViewModel and orchestrator on top of a service with a
    /// fake backend.
    @MainActor
    private struct AutoSyncHarness {
        let orchestrator: AudioSyncOrchestrator
        let viewModel: SyncViewModel
        let clock: WatchdogClock
        let url: URL
        /// Differs from the device in the user's settings, which the view
        /// model selects when it is created.
        let otherDevice: AudioDeviceSelection

        func tearDown() {
            viewModel.stopSync()
            AudioUtils.clearPCMCache(for: url)
        }
    }

    /// `inputDevice` stands in for the microphone chosen in Settings.
    @MainActor
    private func makeAutoSyncHarness(
        service: MicCaptureService,
        inputDevice: AnyPublisher<AudioDeviceSelection, Never>? = nil
    ) async -> AutoSyncHarness {
        let orchestrator = AudioSyncOrchestrator(micCapture: service)
        let url = URL(string: "vjdeck-audio://mic-capture-\(UUID().uuidString)")!
        AudioUtils.putCachedPCM(Self.referenceSamples(), for: url)
        await orchestrator.prepareVideoAudio(url: url)
        let clock = WatchdogClock()
        let viewModel = SyncViewModel(
            orchestrator: orchestrator,
            inputDevice: inputDevice,
            now: { clock.now() },
            watchdogInterval: .milliseconds(20)
        )
        let first = AudioDeviceSelection.numbered(4242)
        return AutoSyncHarness(
            orchestrator: orchestrator,
            viewModel: viewModel,
            clock: clock,
            url: url,
            otherDevice: AppSettings.shared.selectedInputDevice == first ? .numbered(4243) : first
        )
    }

    private static func referenceSamples() -> [Float] {
        let rate = ShazamSignatureBuilder.sampleRate
        return (0..<Int(3 * rate)).map { index -> Float in
            let time = Double(index) / rate
            let sweepPhase: Double = 2 * Double.pi * (173 + 8 * time) * time
            let chirpPhase: Double = 2 * Double.pi * (461 + 3 * time * time) * time
            let sample: Double = 0.3 * sin(sweepPhase) + 0.2 * sin(chirpPhase)
            return Float(sample)
        }
    }

    /// Asserts that the handle from open number `closed` finished closing
    /// before open number `next` began.
    private func assertCloseOfOpen(
        _ closed: Int,
        finishesBeforeOpen next: Int,
        in backend: FakeMicBackend,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let generations = backend.openedGenerations
        let events = backend.events
        guard generations.count > max(closed, next),
              let closeEnded = events.firstIndex(of: .closeEnded(generation: generations[closed])),
              let openBegan = events.firstIndex(of: .openBegan(generation: generations[next])) else {
            return XCTFail("Missing close of open \(closed) or open \(next) in \(events)", file: file, line: line)
        }
        XCTAssertLessThan(
            closeEnded,
            openBegan,
            "open \(next) began before open \(closed)'s handle finished closing: \(events)",
            file: file,
            line: line
        )
    }

    @MainActor
    private func waitOnMain(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(waitTimeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                throw WaitTimeout()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func measureMainThreadCall(_ call: () -> Void) -> TimeInterval {
        let start = CFAbsoluteTimeGetCurrent()
        call()
        return CFAbsoluteTimeGetCurrent() - start
    }

    /// Spins the main run loop until `condition` holds, failing after `waitTimeout`.
    private func waitUntil(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(waitTimeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func waitUntilAsync(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(waitTimeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                throw WaitTimeout()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static func format(_ seconds: TimeInterval) -> String {
        String(format: "%.2fs", seconds)
    }
}

private extension MicCaptureService {
    /// The PR1 tests select devices by number; see `AudioDeviceSelection.numbered`.
    func selectDevice(_ deviceID: AudioDeviceID?) {
        selectDevice(deviceID.map(AudioDeviceSelection.numbered) ?? .systemDefault)
    }
}
