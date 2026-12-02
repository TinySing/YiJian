import Foundation
import Darwin

/// 在串行后台队列上启动进程、持续排空输出，并以单次定时器限制运行时间。
final class ShellCommand: @unchecked Sendable {
    struct Result: Sendable {
        let success: Bool
        let output: String
        let exitCode: Int?
    }

    private static let queue = DispatchQueue(label: "com.user.mactool.shell-command", qos: .utility)
    private static let captureLimit = 8 * 1024
    private let process = Process()
    private let pipe = Pipe()
    private var reader: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var continuation: CheckedContinuation<Result, Never>?
    private var output = Data()
    private var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    private var processGroup: pid_t?

    private init() {}

    static func run(_ command: String, timeout: TimeInterval) async -> Result {
        await withCheckedContinuation { continuation in
            queue.async {
                ShellCommand().start(command, timeout: timeout, continuation: continuation)
            }
        }
    }

    private func start(_ command: String, timeout: TimeInterval, continuation: CheckedContinuation<Result, Never>) {
        self.continuation = continuation
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardOutput = pipe
        process.standardError = pipe

        let handle = pipe.fileHandleForReading
        let descriptor = handle.fileDescriptor
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else {
            finish(Result(success: false, output: "无法读取命令输出", exitCode: nil))
            return
        }

        process.terminationHandler = { [weak self] _ in
            Self.queue.async { [weak self] in self?.processExited() }
        }
        do {
            try process.run()
        } catch {
            finish(Result(success: false, output: "启动失败：\(error.localizedDescription)", exitCode: nil))
            return
        }

        let pid = process.processIdentifier
        if getpgid(pid) == pid {
            processGroup = pid
        }

        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: Self.queue)
        reader.setEventHandler { [weak self] in self?.drainOutput() }
        reader.setCancelHandler { try? handle.close() }
        self.reader = reader
        reader.activate()

        let timer = DispatchSource.makeTimerSource(queue: Self.queue)
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [self] in
            if process.isRunning {
                // 仅向刚启动的独立进程组发信号。没有独立进程组时只终止命令本身。
                kill(processGroup.map { -$0 } ?? pid, SIGKILL)
                finish(Result(success: false, output: "超时（\(timeout.formatted())秒）", exitCode: nil))
            } else {
                processExited()
            }
        }
        self.timer = timer
        timer.activate()
    }

    private func drainOutput() {
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        let chunkSize = buffer.count
        // 每次最多读取 64 KiB，给其他进程的输出和超时回调留出执行机会。
        for _ in 0..<4 {
            let count = read(descriptor, &buffer, chunkSize)
            if count == 0 {
                reader?.cancel()
                reader = nil
                return
            }
            guard count > 0 else { return }
            let retained = min(count, Self.captureLimit - output.count)
            if retained > 0 {
                output.append(contentsOf: buffer.prefix(retained))
            }
        }
    }

    private func processExited() {
        guard continuation != nil else { return }
        if reader != nil { drainOutput() }
        let text = String(decoding: output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(500)
        let code = Int(process.terminationStatus)
        finish(Result(success: code == 0, output: String(text), exitCode: code))
    }

    private func finish(_ result: Result) {
        reader?.cancel()
        reader = nil
        timer?.cancel()
        timer = nil
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(returning: result)
    }
}
