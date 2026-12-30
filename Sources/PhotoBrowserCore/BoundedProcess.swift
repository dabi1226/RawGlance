import Foundation
import Darwin

/// Short-lived helpers only. Neither pipe may wait for EOF on the other one.
/// All waiting, including shutdown, takes place on the calling worker queue.
enum BoundedProcess {
    enum Failure: LocalizedError {
        case timedOut, tooMuchOutput
        var errorDescription: String? {
            switch self {
            case .timedOut: return L("读取超时，请稍后重试")
            case .tooMuchOutput: return L("读取结果过大，已停止处理")
            }
        }
    }

    /// A cancellation must unblock the client, but the child may still be
    /// uninterruptible in the kernel. The admission slot is held by BOTH the
    /// caller and Process's termination handler until both have finished.
    final class Admission: @unchecked Sendable {
        private let permit: DispatchSemaphore
        init(acquired permit: DispatchSemaphore) { self.permit = permit }
        deinit { permit.signal() }
    }

    struct Result {
        let output: Data
        let errors: Data
        let status: Int32
    }

    static func run(executable: URL, arguments: [String], environment: [String: String]? = nil,
                    input: FileHandle = .nullDevice,
                    priority: QualityOfService = .utility,
                    timeout: TimeInterval, outputLimit: Int = 8 * 1024 * 1024,
                    admission: Admission? = nil, cancelled: () -> Bool = { false }) throws -> Result {
        guard !cancelled() else { throw CancellationError() }
        let task = Process()
        let out = Pipe(), err = Pipe()
        task.executableURL = executable
        task.arguments = arguments
        task.environment = environment
        task.qualityOfService = priority
        task.standardInput = input
        task.standardOutput = out
        task.standardError = err
        let exited = DispatchSemaphore(value: 0)
        task.terminationHandler = { [admission] _ in
            withExtendedLifetime(admission) { _ = exited.signal() }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        do { try task.run() }
        catch {
            task.terminationHandler = nil
            throw error
        }
        func checkpoint() throws {
            guard !cancelled() else { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timedOut }
        }
        do {
            let pair = try drain(output: out.fileHandleForReading, error: err.fileHandleForReading,
                                 limit: outputLimit, checkpoint: checkpoint)
            while exited.wait(timeout: .now() + 0.025) == .timedOut { try checkpoint() }
            try checkpoint()
            return Result(output: pair.0, errors: pair.1, status: task.terminationStatus)
        } catch {
            if task.isRunning {
                task.terminate()
                if exited.wait(timeout: .now() + 0.1) == .timedOut, task.isRunning, task.processIdentifier > 0 {
                    // An unresponsive subprocess may be inside a filesystem call.
                    // Request termination but never wait on that mount to resume.
                    kill(task.processIdentifier, SIGKILL)
                }
            }
            throw error
        }
    }

    static func drain(output: FileHandle, error: FileHandle, limit: Int,
                      checkpoint: () throws -> Void) throws -> (Data, Data) {
        let handles = [output, error]
        defer { withExtendedLifetime(handles) {} }
        var pollers = handles.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var data = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while pollers.contains(where: { $0.fd >= 0 }) {
            try checkpoint()
            let ready = pollers.withUnsafeMutableBufferPointer { poll($0.baseAddress, nfds_t($0.count), 35) }
            if ready < 0 {
                if errno == EINTR { continue }
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            for i in pollers.indices where pollers[i].revents != 0 {
                let n = buffer.withUnsafeMutableBytes { Darwin.read(pollers[i].fd, $0.baseAddress, $0.count) }
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
                if n == 0 { pollers[i].fd = -1; continue }
                let maximum = i == 0 ? limit : 1024 * 1024
                guard n <= maximum - data[i].count else { throw Failure.tooMuchOutput }
                data[i].append(buffer, count: n)
            }
        }
        return (data[0], data[1])
    }
}
