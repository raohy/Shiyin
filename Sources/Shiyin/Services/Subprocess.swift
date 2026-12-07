import Foundation

struct SubprocessResult {
    var status: Int32
    var reason: Process.TerminationReason
    var stdout: Data
    var stderr: String

    var succeeded: Bool { reason == .exit && status == 0 }

    /// 错误消息只取 stderr 的结尾，不带逐字稿内容（design §4.1、§6.2）
    func stderrTail(_ limit: Int) -> String {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? "…" + String(trimmed.suffix(limit)) : trimmed
    }
}

enum SubprocessError: LocalizedError {
    case timeout(Int)

    var errorDescription: String? {
        switch self {
        case .timeout(let minutes): return String(localized: "执行超过 \(minutes) 分钟，已停止")
        }
    }
}

/// 执行外部程序。一律用参数数组，不经过 shell（N1）。
/// stdout 可以逐行回呼（转录进度），stderr 全部收集。
final class Subprocess: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private var lineBuffer = Data()
    private var stdoutData = Data()
    private var stderrData = Data()
    private var onLine: (@Sendable (String) -> Void)?
    private var timedOut = false
    private var cancelled = false
    private var resumed = false

    /// 子程序结束后等管线读完的时间（design §20.14）：孙程序还开着 stdout、stderr 时管线不会关，
    /// 等到这么久就用已经读到的回去，不然整理会卡到孙程序结束
    static let drainGrace: TimeInterval = 2

    init(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil, directory: URL? = nil) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment ?? Paths.subprocessEnvironment()
        if let directory { process.currentDirectoryURL = directory }
    }

    /// 这个 Task 被取消时会结束子程序（回来的是被信号结束的结果，调用端照原本的方式看 `Task.isCancelled`）
    func run(input: Data? = nil, timeout: TimeInterval? = nil,
             onLine: (@Sendable (String) -> Void)? = nil) async throws -> SubprocessResult {
        try await withTaskCancellationHandler {
            try await start(input: input, timeout: timeout, onLine: onLine)
        } onCancel: {
            lock.withLock { cancelled = true }
            terminate()
        }
    }

    private func start(input: Data?, timeout: TimeInterval?,
                       onLine: (@Sendable (String) -> Void)?) async throws -> SubprocessResult {
        self.onLine = onLine
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe = input == nil ? nil : Pipe()
        process.standardInput = inPipe ?? FileHandle.nullDevice

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let handle = outPipe.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                self.appendStdout(chunk)
            }
            self.flushLine()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            // 一段一段收：管线一直没关时（孙程序开着），已经读到的也拿得到
            let handle = errPipe.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                self.lock.withLock { self.stderrData.append(chunk) }
            }
            group.leave()
        }

        return try await withCheckedThrowingContinuation { continuation in
            // 只回去一次：管线读完、等管线逾时，谁先到算谁的
            let finish: @Sendable () -> Void = {
                let outcome: Result<SubprocessResult, Error>? = self.lock.withLock {
                    guard !self.resumed else { return nil }
                    self.resumed = true
                    if self.timedOut, let timeout { return .failure(SubprocessError.timeout(Int(timeout / 60))) }
                    return .success(SubprocessResult(status: self.process.terminationStatus,
                                                     reason: self.process.terminationReason,
                                                     stdout: self.stdoutData,
                                                     stderr: String(decoding: self.stderrData, as: UTF8.self)))
                }
                if let outcome { continuation.resume(with: outcome) }
            }
            process.terminationHandler = { _ in
                group.notify(queue: .global(), execute: finish)
                DispatchQueue.global().asyncAfter(deadline: .now() + Self.drainGrace, execute: finish)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                lock.withLock { resumed = true }
                continuation.resume(throwing: error)
                return
            }
            // 还没开始就被取消：onCancel 那次 terminate 时子程序还不在
            if lock.withLock({ cancelled }) { terminate() }
            if let input, let inPipe {
                // 子程序先结束时写入只回传错误，不送 SIGPIPE（design §20.1）
                _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                DispatchQueue.global().async {
                    try? inPipe.fileHandleForWriting.write(contentsOf: input)
                    try? inPipe.fileHandleForWriting.close()
                }
            }
            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self, self.process.isRunning else { return }
                    self.lock.withLock { self.timedOut = true }
                    self.terminate()
                }
            }
        }
    }

    /// 先送 SIGTERM，3 秒内没结束就 SIGKILL（design §4）
    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.process.isRunning == true { kill(pid, SIGKILL) }
        }
    }

    private func appendStdout(_ chunk: Data) {
        var lines: [String] = []
        lock.withLock {
            stdoutData.append(chunk)
            guard onLine != nil else { return }
            lineBuffer.append(chunk)
            while let newline = lineBuffer.firstIndex(of: 0x0A) {
                lines.append(String(decoding: lineBuffer[lineBuffer.startIndex..<newline], as: UTF8.self))
                lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            }
        }
        lines.forEach { onLine?($0) }
    }

    private func flushLine() {
        let rest: String? = lock.withLock {
            guard onLine != nil, !lineBuffer.isEmpty else { return nil }
            defer { lineBuffer.removeAll() }
            return String(decoding: lineBuffer, as: UTF8.self)
        }
        if let rest { onLine?(rest) }
    }
}
