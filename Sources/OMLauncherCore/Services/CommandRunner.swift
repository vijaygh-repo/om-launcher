import Foundation

public struct CommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var isSuccess: Bool { exitCode == 0 }
}

public enum CommandError: LocalizedError, Sendable {
    case executableNotFound(String)
    case executionFailed(command: String, exitCode: Int32, stderr: String)
    case timedOut(command: String, seconds: TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let name):
            return "Required executable '\(name)' was not found on this Mac."
        case .executionFailed(let command, let code, let stderr):
            let cleanErr = LogRedactor.redact(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            if cleanErr.isEmpty {
                return "\(command) exited with status \(code)."
            }
            return "\(command) failed (exit \(code)): \(cleanErr)"
        case .timedOut(let command, let seconds):
            return "\(command) timed out after \(Int(seconds))s."
        }
    }
}

public protocol CommandRunning: Sendable {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        stdinData: Data?,
        timeout: TimeInterval?,
        onOutputLine: (@Sendable (String) -> Void)?
    ) async throws -> CommandResult
}

extension CommandRunning {
    public func run(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval? = 60
    ) async throws -> CommandResult {
        try await run(
            executable: executable,
            arguments: arguments,
            environment: environment,
            stdinData: stdinData,
            timeout: timeout,
            onOutputLine: nil
        )
    }
}

public final class SystemCommandRunner: CommandRunning, @unchecked Sendable {
    public static let shared = SystemCommandRunner()

    private let searchPaths = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin"
    ]

    public init() {}

    public func resolveExecutable(_ nameOrPath: String) throws -> String {
        if nameOrPath.contains("/") {
            if FileManager.default.isExecutableFile(atPath: nameOrPath) {
                return nameOrPath
            }
            throw CommandError.executableNotFound(nameOrPath)
        }
        for dir in searchPaths {
            let candidate = (dir as NSString).appendingPathComponent(nameOrPath)
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        throw CommandError.executableNotFound(nameOrPath)
    }

    public func defaultEnvironment(merging extra: [String: String]?) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? ""
        let combinedPaths = (searchPaths + existingPath.split(separator: ":").map(String.init))
        var seen = Set<String>()
        env["PATH"] = combinedPaths.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        env["AWS_PAGER"] = ""
        env["AWS_EC2_METADATA_DISABLED"] = "true"
        if let extra {
            for (k, v) in extra {
                env[k] = v
            }
        }
        return env
    }

    private static func drainPipe(
        _ pipe: Pipe,
        onChunk: (Data) -> Void
    ) {
        withExtendedLifetime(pipe) {
            let fd = pipe.fileHandleForReading.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 32_768)
            while true {
                let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.read(fd, base, rawBuf.count)
                }
                if bytesRead > 0 {
                    onChunk(Data(bytes: buffer, count: bytesRead))
                } else if bytesRead == 0 {
                    break
                } else {
                    if errno == EINTR {
                        continue
                    }
                    break
                }
            }
        }
    }

    public func run(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval? = 60,
        onOutputLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> CommandResult {
        let resolvedPath = try resolveExecutable(executable)
        try Task.checkCancellation()
        let mergedEnv = defaultEnvironment(merging: environment)
        let commandName = (resolvedPath as NSString).lastPathComponent

        final class ExecutionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<CommandResult, Error>?
            private var process: Process?
            private var timeoutWorkItem: DispatchWorkItem?
            private var isCancelled = false
            private var isCompleted = false

            private var outData = Data()
            private var errData = Data()
            private var lineBuffer = ""

            var isCancelledOrCompleted: Bool {
                lock.lock()
                defer { lock.unlock() }
                return isCancelled || isCompleted
            }

            func attachContinuation(_ cont: CheckedContinuation<CommandResult, Error>) -> Bool {
                lock.lock()
                if isCancelled {
                    isCompleted = true
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return false
                }
                continuation = cont
                lock.unlock()
                return true
            }

            func registerRunningProcess(_ proc: Process, timeoutItem: DispatchWorkItem?) -> Bool {
                lock.lock()
                if isCancelled || isCompleted {
                    lock.unlock()
                    Self.terminateProcess(proc)
                    timeoutItem?.cancel()
                    return false
                }
                process = proc
                timeoutWorkItem = timeoutItem
                lock.unlock()
                return true
            }

            func appendOut(_ chunk: Data, callback: (@Sendable (String) -> Void)?) {
                var linesToEmit: [String] = []
                lock.lock()
                outData.append(chunk)
                if callback != nil, let text = String(data: chunk, encoding: .utf8) {
                    lineBuffer.append(text)
                    while let newlineRange = lineBuffer.range(of: "\n") {
                        let line = String(lineBuffer[..<newlineRange.lowerBound])
                        linesToEmit.append(LogRedactor.redact(line))
                        lineBuffer.removeSubrange(..<newlineRange.upperBound)
                    }
                }
                lock.unlock()
                if let callback {
                    for line in linesToEmit {
                        callback(line)
                    }
                }
            }

            func appendErr(_ chunk: Data, callback: (@Sendable (String) -> Void)?) {
                var linesToEmit: [String] = []
                lock.lock()
                errData.append(chunk)
                if callback != nil, let text = String(data: chunk, encoding: .utf8) {
                    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                        linesToEmit.append(LogRedactor.redact(String(rawLine)))
                    }
                }
                lock.unlock()
                if let callback {
                    for line in linesToEmit {
                        callback(line)
                    }
                }
            }

            func cancel() {
                lock.lock()
                isCancelled = true
                let proc = process
                let item = timeoutWorkItem
                timeoutWorkItem = nil
                var cont: CheckedContinuation<CommandResult, Error>?
                if !isCompleted {
                    isCompleted = true
                    cont = continuation
                    continuation = nil
                }
                lock.unlock()

                item?.cancel()
                if let proc {
                    Self.terminateProcess(proc)
                }
                cont?.resume(throwing: CancellationError())
            }

            func failWithTimeout(command: String, seconds: TimeInterval) {
                lock.lock()
                guard !isCompleted else {
                    lock.unlock()
                    return
                }
                isCompleted = true
                let cont = continuation
                let proc = process
                continuation = nil
                timeoutWorkItem = nil
                lock.unlock()

                if let proc {
                    Self.terminateProcess(proc)
                }
                cont?.resume(throwing: CommandError.timedOut(command: command, seconds: seconds))
            }

            func failWithLaunchError(_ error: Error) {
                lock.lock()
                guard !isCompleted else {
                    lock.unlock()
                    return
                }
                isCompleted = true
                let cont = continuation
                let item = timeoutWorkItem
                continuation = nil
                timeoutWorkItem = nil
                lock.unlock()

                item?.cancel()
                cont?.resume(throwing: error)
            }

            func complete(exitCode: Int32, onOutputLine: (@Sendable (String) -> Void)?) {
                lock.lock()
                guard !isCompleted else {
                    lock.unlock()
                    return
                }
                isCompleted = true
                let cont = continuation
                let item = timeoutWorkItem
                let finalOut = outData
                let finalErr = errData
                let trailing = lineBuffer
                lineBuffer = ""
                continuation = nil
                timeoutWorkItem = nil
                lock.unlock()

                item?.cancel()
                if let onOutputLine, !trailing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    onOutputLine(LogRedactor.redact(trailing))
                }
                let stdoutStr = String(data: finalOut, encoding: .utf8) ?? ""
                let stderrStr = LogRedactor.redact(String(data: finalErr, encoding: .utf8) ?? "")
                cont?.resume(
                    returning: CommandResult(
                        exitCode: exitCode,
                        stdout: stdoutStr,
                        stderr: stderrStr
                    )
                )
            }

            private static func terminateProcess(_ proc: Process) {
                guard proc.isRunning else { return }
                let pid = proc.processIdentifier
                proc.terminate()
                if pid > 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                        if proc.isRunning {
                            kill(pid, SIGKILL)
                        }
                    }
                }
            }
        }

        let box = ExecutionBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard box.attachContinuation(continuation) else {
                    return
                }

                let process = Process()
                process.executableURL = URL(fileURLWithPath: resolvedPath)
                process.arguments = arguments
                process.environment = mergedEnv

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                var stdinPipe: Pipe?
                if stdinData != nil {
                    let pipe = Pipe()
                    process.standardInput = pipe
                    stdinPipe = pipe
                } else {
                    process.standardInput = FileHandle.nullDevice
                }

                let timeoutWorkItem: DispatchWorkItem?
                if let timeout, timeout > 0 {
                    timeoutWorkItem = DispatchWorkItem {
                        box.failWithTimeout(command: commandName, seconds: timeout)
                    }
                } else {
                    timeoutWorkItem = nil
                }

                guard !box.isCancelledOrCompleted else {
                    timeoutWorkItem?.cancel()
                    return
                }

                let ioGroup = DispatchGroup()
                ioGroup.enter() // 1: process termination
                ioGroup.enter() // 2: stdout EOF
                ioGroup.enter() // 3: stderr EOF

                process.terminationHandler = { _ in
                    ioGroup.leave()
                }

                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    ioGroup.leave()
                    ioGroup.leave()
                    ioGroup.leave()
                    timeoutWorkItem?.cancel()
                    box.failWithLaunchError(error)
                    return
                }

                if box.registerRunningProcess(process, timeoutItem: timeoutWorkItem),
                   let timeout, timeout > 0,
                   let timeoutWorkItem {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutWorkItem)
                }

                if let stdinPipe, let stdinData {
                    DispatchQueue.global(qos: .userInitiated).async {
                        try? stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                }

                // Always drain stdout and stderr concurrently so child processes writing >64 KB
                // never block on a full macOS kernel pipe buffer when onOutputLine is nil.
                DispatchQueue.global(qos: .userInitiated).async {
                    Self.drainPipe(stdoutPipe) { chunk in
                        box.appendOut(chunk, callback: onOutputLine)
                    }
                    ioGroup.leave()
                }

                DispatchQueue.global(qos: .userInitiated).async {
                    Self.drainPipe(stderrPipe) { chunk in
                        box.appendErr(chunk, callback: onOutputLine)
                    }
                    ioGroup.leave()
                }

                ioGroup.notify(queue: .global(qos: .userInitiated)) {
                    box.complete(exitCode: process.terminationStatus, onOutputLine: onOutputLine)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}
