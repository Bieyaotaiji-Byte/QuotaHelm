import Darwin
import Foundation

private final class ExitWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32?
    private var continuation: CheckedContinuation<Int32, Error>?

    func wait() async throws -> Int32 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let status {
                    lock.unlock()
                    continuation.resume(returning: status)
                } else if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(throwing: CancellationError())
        }
    }

    func complete(status: Int32) {
        lock.lock()
        guard self.status == nil else {
            lock.unlock()
            return
        }
        self.status = status
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: status)
    }
}

private final class ErrorTail: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var finished = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = limit
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        data.append(chunk)
        if data.count > limit {
            data.removeFirst(data.count - limit)
        }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
    }

    func waitForEOF() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if finished {
                    lock.unlock()
                    continuation.resume()
                } else if Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    func snapshot() -> Data {
        lock.lock()
        let copy = data
        lock.unlock()
        return copy
    }
}

private final class LineEmitter: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var buffer = Data()
    private var total = 0
    private var finished = false

    init(limit: Int, continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.limit = limit
        self.continuation = continuation
    }

    func append(_ chunk: Data, from handle: FileHandle) {
        guard !chunk.isEmpty else { return }
        var lines: [Data] = []
        var failure: QuotaFailure?
        var shouldStop = false

        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        total += chunk.count
        if total > limit {
            finished = true
            failure = .invalidResponse
            shouldStop = true
        } else {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                var line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                if line.last == 0x0D {
                    line.removeLast()
                }
                if !line.isEmpty {
                    lines.append(line)
                }
            }
        }
        lock.unlock()

        if shouldStop {
            handle.readabilityHandler = nil
        }
        for line in lines {
            continuation.yield(line)
        }
        if let failure {
            continuation.finish(throwing: failure)
        }
    }

    func finish(from handle: FileHandle) {
        handle.readabilityHandler = nil
        var finalLine: Data?
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        if !buffer.isEmpty {
            if buffer.last == 0x0D {
                buffer.removeLast()
            }
            if !buffer.isEmpty {
                finalLine = buffer
            }
        }
        lock.unlock()

        if let finalLine {
            continuation.yield(finalLine)
        }
        continuation.finish()
    }
}

final class ManagedProcess: @unchecked Sendable {
    let stdout: AsyncThrowingStream<Data, Error>

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let stdoutContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let exitWaiter = ExitWaiter()
    private let errorTail: ErrorTail
    private let stdoutLimit: Int
    private let terminationLock = NSLock()
    private var requestedTermination = false

    init(
        executable: URL,
        arguments: [String],
        currentDirectory: URL,
        environment: [String: String],
        stdoutLimit: Int = QuotaSupport.maxJSONBytes,
        stderrLimit: Int = QuotaSupport.maxErrorBytes
    ) {
        var continuation: AsyncThrowingStream<Data, Error>.Continuation!
        self.stdout = AsyncThrowingStream { continuation = $0 }
        self.stdoutContinuation = continuation
        self.stdoutLimit = stdoutLimit
        self.errorTail = ErrorTail(limit: stderrLimit)

        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        process.environment = environment
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.terminationHandler = { [exitWaiter] process in
            exitWaiter.complete(status: process.terminationStatus)
        }
    }

    func start() throws {
        do {
            try process.run()
        } catch {
            throw QuotaFailure.unavailable
        }
        startReaders()
    }

    func writeLine(_ data: Data) throws {
        var framed = data
        framed.append(0x0A)
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: framed)
        } catch {
            throw QuotaFailure.unavailable
        }
    }

    func closeInput() {
        try? stdinPipe.fileHandleForWriting.close()
    }

    func waitForExit(timeout: TimeInterval) async throws -> Int32 {
        try await QuotaSupport.withTimeout(
            seconds: timeout,
            onTimeout: { [weak self] in self?.terminate() },
            operation: { [exitWaiter] in try await exitWaiter.wait() }
        )
    }

    func stderrSnapshot() -> Data {
        errorTail.snapshot()
    }

    func waitForStandardErrorDrain(timeout: TimeInterval) async {
        _ = try? await QuotaSupport.withTimeout(
            seconds: timeout,
            onTimeout: {},
            operation: { [errorTail] in
                await errorTail.waitForEOF()
                return ()
            }
        )
    }

    func terminate() {
        terminationLock.lock()
        guard !requestedTermination else {
            terminationLock.unlock()
            return
        }
        requestedTermination = true
        terminationLock.unlock()

        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
        }
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.75) { [weak self] in
            self?.forceKillIfRunning(pid: pid)
        }
    }

    func terminateAndWait(timeout: TimeInterval) async {
        terminate()
        let waiter = Task.detached { [self] in
            _ = try? await QuotaSupport.withTimeout(
                seconds: timeout,
                onTimeout: {
                    let pid = self.process.processIdentifier
                    if pid > 0 {
                        self.forceKillIfRunning(pid: pid)
                    }
                },
                operation: {
                    try await self.exitWaiter.wait()
                }
            )
        }
        _ = await waiter.value
    }

    deinit {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()
    }

    private func forceKillIfRunning(pid: pid_t) {
        guard process.isRunning else { return }
        _ = Darwin.kill(pid, SIGKILL)
    }

    private func startReaders() {
        let outputHandle = stdoutPipe.fileHandleForReading
        let emitter = LineEmitter(limit: stdoutLimit, continuation: stdoutContinuation)
        outputHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                emitter.finish(from: handle)
            } else {
                emitter.append(chunk, from: handle)
            }
        }

        let errorHandle = stderrPipe.fileHandleForReading
        let tail = errorTail
        errorHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                tail.finish()
            } else {
                tail.append(chunk)
            }
        }
    }
}

struct CommandResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
}

enum CommandRunner {
    static func run(
        executable: URL,
        arguments: [String],
        currentDirectory: URL,
        environment: [String: String],
        timeout: TimeInterval
    ) async throws -> CommandResult {
        let child = ManagedProcess(
            executable: executable,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: environment
        )
        try child.start()

        let outputTask = Task<Data, Error> {
            var result = Data()
            for try await line in child.stdout {
                result.append(line)
                result.append(0x0A)
                if result.count > QuotaSupport.maxJSONBytes {
                    throw QuotaFailure.invalidResponse
                }
            }
            return result
        }

        return try await withTaskCancellationHandler {
            do {
                let status = try await child.waitForExit(timeout: timeout)
                child.closeInput()
                let stdout = try await QuotaSupport.withTimeout(
                    seconds: min(2, max(0.1, timeout)),
                    onTimeout: { outputTask.cancel() },
                    operation: { try await outputTask.value }
                )
                await child.waitForStandardErrorDrain(timeout: 1)
                return CommandResult(
                    status: status,
                    stdout: stdout,
                    stderr: child.stderrSnapshot()
                )
            } catch {
                await cleanup(child: child, outputTask: outputTask)
                throw error
            }
        } onCancel: {
            child.terminate()
            outputTask.cancel()
        }
    }

    private static func cleanup(
        child: ManagedProcess,
        outputTask: Task<Data, Error>
    ) async {
        outputTask.cancel()
        await child.terminateAndWait(timeout: 1)
        await child.waitForStandardErrorDrain(timeout: 0.2)
        _ = try? await outputTask.value
    }
}
