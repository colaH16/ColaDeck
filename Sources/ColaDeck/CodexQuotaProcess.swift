import Darwin
import Foundation

protocol CodexQuotaChild {
    func closeInput()
    func waitForExit(_ seconds: TimeInterval) -> Bool
    func terminate()
    func forceKill()
}

extension CodexQuotaChild {
    /// End of input is the normal way out; signals follow only if the child lingers.
    func stop() {
        closeInput()
        if waitForExit(0.5) { return }
        terminate()
        if waitForExit(0.5) { return }
        forceKill()
        _ = waitForExit(1)
    }
}

/// A short-lived app-server with fixed arguments and only HOME in its environment.
final class CodexQuotaProcess: CodexQuotaChild {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let exited = DispatchSemaphore(value: 0)

    init(executable: URL, home: URL) throws {
        process.executableURL = executable
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.environment = ["HOME": home.path]
        process.currentDirectoryURL = URL(filePath: "/var/empty", directoryHint: .isDirectory)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exited] _ in exited.signal() }
        do { try process.run() } catch { throw MacQuotaError.unavailable }
    }

    func link(timeout: TimeInterval, isCancelled: @escaping () -> Bool) throws -> CodexQuotaPipe {
        try CodexQuotaPipe(input: input.fileHandleForWriting, output: output.fileHandleForReading,
                           timeout: timeout, isCancelled: isCancelled)
    }

    func closeInput() { try? input.fileHandleForWriting.close() }

    func waitForExit(_ seconds: TimeInterval) -> Bool {
        exited.wait(timeout: .now() + seconds) == .success
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    func forceKill() {
        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
    }
}

/// Nonblocking line I/O with one deadline and one byte budget for the whole exchange.
final class CodexQuotaPipe: CodexQuotaLink {
    private let handles: [FileHandle] // Keeps both descriptors open.
    private let input: Int32
    private let output: Int32
    private let deadline: ContinuousClock.Instant
    private let isCancelled: () -> Bool
    private var budget: Int
    private var buffer = Data()

    init(input: FileHandle, output: FileHandle, timeout: TimeInterval, limit: Int = 1 << 20,
         isCancelled: @escaping () -> Bool) throws {
        handles = [input, output]
        self.input = input.fileDescriptor
        self.output = output.fileDescriptor
        deadline = ContinuousClock.now + .seconds(timeout)
        budget = limit
        self.isCancelled = isCancelled
        for fd in [self.input, self.output] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw MacQuotaError.unavailable }
        }
        // A child that has already exited must not take the app down with SIGPIPE.
        guard fcntl(self.input, F_SETNOSIGPIPE, 1) == 0 else { throw MacQuotaError.unavailable }
    }

    func send(_ line: Data) throws {
        var rest = line
        rest.append(10)
        while !rest.isEmpty {
            try wait(input, for: POLLOUT)
            let count = rest.withUnsafeBytes { Darwin.write(input, $0.baseAddress, $0.count) }
            if count > 0 {
                rest = Data(rest.dropFirst(count))
            } else {
                try checkRetry()
            }
        }
    }

    func receive() throws -> Data {
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end])
                buffer = Data(buffer[(end + 1)...])
                if line.isEmpty { continue }
                return line
            }
            try wait(output, for: POLLIN)
            var chunk = [UInt8](repeating: 0, count: 16_384)
            let count = chunk.withUnsafeMutableBytes { Darwin.read(output, $0.baseAddress, $0.count) }
            if count > 0 {
                budget -= count
                guard budget >= 0 else { throw MacQuotaError.invalidData }
                buffer.append(contentsOf: chunk[..<count])
            } else if count == 0 {
                throw MacQuotaError.unavailable
            } else {
                try checkRetry()
            }
        }
    }

    private func wait(_ fd: Int32, for events: Int32) throws {
        while true {
            guard !isCancelled() else { throw MacQuotaError.cancelled }
            guard ContinuousClock.now < deadline else { throw MacQuotaError.timedOut }
            var entry = pollfd(fd: fd, events: Int16(events), revents: 0)
            let status = Darwin.poll(&entry, 1, 50)
            if status > 0 { return }
            if status < 0 { try checkRetry() }
        }
    }

    private func checkRetry() throws {
        guard errno == EINTR || errno == EAGAIN else { throw MacQuotaError.unavailable }
    }
}
