import Foundation
import Darwin

struct WebVideoProcessOutput: Sendable {
    let terminationStatus: Int32
    let stderr: String
}

struct WebVideoProcessRunner: Sendable {
    func run(
        command: WebVideoCommand,
        onLaunch: @escaping @Sendable (Int32) -> Void = { _ in },
        onStdoutLine: @escaping @Sendable (String) -> Void
    ) async throws -> WebVideoProcessOutput {
        let operation = WebVideoProcessOperation(
            command: command,
            onStdoutLine: onStdoutLine,
            onLaunch: onLaunch
        )
        return try await operation.run()
    }
}

private final class WebVideoProcessOperation: @unchecked Sendable {
    private static let maximumStderrBytes = 128 * 1_024

    private let command: WebVideoCommand
    private let onStdoutLine: @Sendable (String) -> Void
    private let onLaunch: @Sendable (Int32) -> Void
    private let process = Process()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let stateLock = NSLock()
    private let stderrLock = NSLock()
    private var continuation: CheckedContinuation<WebVideoProcessOutput, Error>?
    private var cancellationRequested = false
    private var terminationRequested = false
    private var didComplete = false
    private var stderrData = Data()

    init(
        command: WebVideoCommand,
        onStdoutLine: @escaping @Sendable (String) -> Void,
        onLaunch: @escaping @Sendable (Int32) -> Void
    ) {
        self.command = command
        self.onStdoutLine = onStdoutLine
        self.onLaunch = onLaunch
    }

    func run() async throws -> WebVideoProcessOutput {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                stateLock.lock()
                if cancellationRequested {
                    stateLock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                stateLock.unlock()
                launch()
            }
        } onCancel: {
            cancel()
        }
    }

    private func launch() {
        process.executableURL = command.executableURL
        process.arguments = command.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let drainGroup = DispatchGroup()
        drainGroup.enter()
        drainGroup.enter()
        process.terminationHandler = { [weak self] process in
            drainGroup.notify(queue: .global(qos: .utility)) {
                self?.finish(terminationStatus: process.terminationStatus)
            }
        }

        do {
            try process.run()
            onLaunch(process.processIdentifier)
        } catch {
            finish(error: error)
            return
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { drainGroup.leave() }
            self?.drainStdout()
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { drainGroup.leave() }
            self?.drainStderr()
        }

        stateLock.lock()
        let shouldCancel = cancellationRequested && !terminationRequested
        if shouldCancel {
            terminationRequested = true
        }
        stateLock.unlock()
        if shouldCancel {
            terminateProcess()
        }
    }

    private func drainStdout() {
        var decoder = BoundedLineDecoder(maximumLineBytes: WebVideoOutputParser.maximumLineBytes)
        while true {
            let data = stdoutPipe.fileHandleForReading.availableData
            guard !data.isEmpty else { break }
            for line in decoder.append(data) {
                onStdoutLine(line)
            }
        }
        if let finalLine = decoder.finish() {
            onStdoutLine(finalLine)
        }
    }

    private func drainStderr() {
        var decoder = BoundedLineDecoder(maximumLineBytes: WebVideoOutputParser.maximumLineBytes)
        while true {
            let data = stderrPipe.fileHandleForReading.availableData
            guard !data.isEmpty else { break }
            stderrLock.lock()
            stderrData.append(data)
            if stderrData.count > Self.maximumStderrBytes {
                stderrData.removeFirst(stderrData.count - Self.maximumStderrBytes)
            }
            stderrLock.unlock()
            for line in decoder.append(data)
                where line.hasPrefix(WebVideoCommandBuilder.processingPrefix) {
                onStdoutLine(line)
            }
        }
        if let finalLine = decoder.finish(),
           finalLine.hasPrefix(WebVideoCommandBuilder.processingPrefix) {
            onStdoutLine(finalLine)
        }
    }

    private func cancel() {
        stateLock.lock()
        cancellationRequested = true
        let shouldTerminate = process.isRunning && !terminationRequested
        if shouldTerminate {
            terminationRequested = true
        }
        stateLock.unlock()
        if shouldTerminate {
            terminateProcess()
        }
    }

    private func terminateProcess() {
        process.terminate()
        let processID = process.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.process.isRunning else { return }
            kill(processID, SIGKILL)
        }
    }

    private func finish(terminationStatus: Int32) {
        stateLock.lock()
        let wasCancelled = cancellationRequested
        stateLock.unlock()
        if wasCancelled {
            finish(error: CancellationError())
            return
        }

        stderrLock.lock()
        let stderr = String(decoding: stderrData, as: UTF8.self)
        stderrLock.unlock()
        finish(result: WebVideoProcessOutput(
            terminationStatus: terminationStatus,
            stderr: stderr
        ))
    }

    private func finish(result: WebVideoProcessOutput) {
        let continuation = takeContinuationForCompletion()
        continuation?.resume(returning: result)
    }

    private func finish(error: Error) {
        let continuation = takeContinuationForCompletion()
        continuation?.resume(throwing: error)
    }

    private func takeContinuationForCompletion() -> CheckedContinuation<WebVideoProcessOutput, Error>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !didComplete else { return nil }
        didComplete = true
        let continuation = continuation
        self.continuation = nil
        return continuation
    }
}

private struct BoundedLineDecoder {
    private let maximumLineBytes: Int
    private var bytes: [UInt8] = []
    private var discardingOversizedLine = false

    init(maximumLineBytes: Int) {
        self.maximumLineBytes = maximumLineBytes
        bytes.reserveCapacity(min(maximumLineBytes, 4_096))
    }

    mutating func append(_ data: Data) -> [String] {
        var lines: [String] = []
        for byte in data {
            if byte == 0x0A {
                if !discardingOversizedLine {
                    lines.append(String(decoding: bytes, as: UTF8.self))
                }
                bytes.removeAll(keepingCapacity: true)
                discardingOversizedLine = false
            } else if !discardingOversizedLine {
                if bytes.count < maximumLineBytes {
                    bytes.append(byte)
                } else {
                    bytes.removeAll(keepingCapacity: true)
                    discardingOversizedLine = true
                }
            }
        }
        return lines
    }

    mutating func finish() -> String? {
        guard !discardingOversizedLine, !bytes.isEmpty else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}
