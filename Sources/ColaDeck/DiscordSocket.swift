import Darwin
import Foundation
import Security

/// Deliberately generic failures: no paths, PIDs, errno values or payloads.
enum DiscordSocketError: Error, Equatable, Sendable {
    case unavailable, untrustedPeer, timedOut, closed, invalidFrame, ioFailure
}

/// Framed transport for the Discord PTB IPC socket.
/// Unchecked Sendable: one dedicated serial worker must own every call; there is no internal locking.
/// Any failed send or receive closes the socket, since the stream can no longer be trusted.
final class DiscordSocket: @unchecked Sendable {
    private static let headerSize = 8
    private static let maxBody = 4 * 1024 * 1024
    private static let connectTimeout = 0.5
    private static let requirement = """
        anchor apple generic and identifier "com.hnc.DiscordPTB" \
        and certificate leaf[subject.OU] = "53Q6R32WPB"
        """

    private var fd: Int32 = -1
    private var inbound: [UInt8] = []
    private var scratch = [UInt8](repeating: 0, count: 64 * 1024)

    init() throws {
        fd = try Self.discover()
    }

    /// Takes ownership of `testingFD`, including on failure. Skips peer verification.
    internal init(testingFD: Int32) throws {
        fd = testingFD
        do {
            try Self.configure(testingFD)
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    func close() {
        guard fd >= 0 else { return }
        let descriptor = fd
        fd = -1
        inbound = []
        _ = Darwin.close(descriptor) // Never retried: the fd is released even on EINTR.
    }

    func send(_ opcode: UInt32, _ data: Data, timeout: Double = 2) throws {
        guard fd >= 0 else { throw DiscordSocketError.closed }
        guard data.count <= Self.maxBody else { throw DiscordSocketError.invalidFrame }
        let deadline = Self.deadline(after: timeout)
        var frame = Data(capacity: Self.headerSize + data.count)
        for value in [opcode, UInt32(data.count)] {
            withUnsafeBytes(of: value.littleEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(data)

        let descriptor = fd
        do {
            try frame.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let count = Darwin.send(descriptor, base + offset, raw.count - offset, 0)
                    if count > 0 {
                        offset += count
                        if offset < raw.count, Self.now() >= deadline { throw DiscordSocketError.timedOut }
                        continue
                    }
                    let code = count == 0 ? EAGAIN : errno
                    if code != EINTR && code != EAGAIN { throw Self.failure(code) }
                    if code == EINTR && Self.now() < deadline { continue }
                    guard try Self.wait(descriptor, POLLOUT, until: deadline) else {
                        throw DiscordSocketError.timedOut
                    }
                }
            }
        } catch {
            close()
            throw error
        }
    }

    /// Returns nil if no complete frame arrived in time; partial bytes are kept for the next call.
    func receive(timeout: Double) throws -> (UInt32, Data)? {
        guard fd >= 0 else { throw DiscordSocketError.closed }
        let deadline = Self.deadline(after: timeout)
        let descriptor = fd
        do {
            while true {
                var target = Self.headerSize
                if inbound.count >= Self.headerSize {
                    let length = word(at: 4)
                    guard length <= UInt32(Self.maxBody) else { throw DiscordSocketError.invalidFrame }
                    target += Int(length)
                    if inbound.count == target {
                        let frame = (word(at: 0), Data(inbound[Self.headerSize...]))
                        inbound = []
                        return frame
                    }
                }
                // Never read past the current frame, so work per call is bounded.
                let wanted = min(target - inbound.count, scratch.count)
                let count = scratch.withUnsafeMutableBytes {
                    Darwin.recv(descriptor, $0.baseAddress, wanted, 0)
                }
                if count > 0 {
                    inbound.append(contentsOf: scratch[..<count])
                    continue
                }
                if count == 0 { throw DiscordSocketError.closed }
                let code = errno
                if code != EINTR && code != EAGAIN { throw Self.failure(code) }
                if code == EINTR && Self.now() < deadline { continue }
                guard try Self.wait(descriptor, POLLIN, until: deadline) else { return nil }
            }
        } catch {
            close()
            throw error
        }
    }

    private func word(at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(inbound[offset + $1]) << UInt32($1 * 8) }
    }

    // MARK: - Discovery and verification

    private static func discover() throws -> Int32 {
        var result = DiscordSocketError.unavailable
        let directory = FileManager.default.temporaryDirectory
        for index in 0...9 {
            let path = directory.appendingPathComponent("discord-ipc-\(index)", isDirectory: false).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK,
                  info.st_uid == geteuid() else { continue }
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw DiscordSocketError.ioFailure }
            do {
                try configure(descriptor)
                try connect(descriptor, to: path)
                try verifyPeer(descriptor)
                return descriptor
            } catch {
                _ = Darwin.close(descriptor)
                if error as? DiscordSocketError == .untrustedPeer { result = .untrustedPeer }
            }
        }
        throw result
    }

    private static func configure(_ descriptor: Int32) throws {
        var enabled: Int32 = 1
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                         socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw DiscordSocketError.ioFailure }
    }

    private static func connect(_ descriptor: Int32, to path: String) throws {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw DiscordSocketError.unavailable
        }
        let size = MemoryLayout<sockaddr_un>.size
        address.sun_len = UInt8(size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(size))
            }
        }
        if status == 0 { return }
        // An interrupted connect continues asynchronously, so wait rather than call it again.
        guard errno == EINPROGRESS || errno == EINTR else { throw DiscordSocketError.unavailable }
        guard try wait(descriptor, POLLOUT, until: deadline(after: connectTimeout)) else {
            throw DiscordSocketError.timedOut
        }
        var code: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &code, &length) == 0, code == 0 else {
            throw DiscordSocketError.unavailable
        }
    }

    private static func verifyPeer(_ descriptor: Int32) throws {
        var uid = uid_t.max, gid = gid_t.max
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(descriptor, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0
        else { throw DiscordSocketError.untrustedPeer }

        var code: SecCode?
        var rule: SecRequirement?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule,
              SecCodeCheckValidity(code, [], rule) == errSecSuccess
        else { throw DiscordSocketError.untrustedPeer }
    }

    // MARK: - Deadlines and polling

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    private static func deadline(after timeout: Double) -> UInt64 {
        let seconds = timeout.isNaN ? 0 : min(max(timeout, 0), 86_400)
        return now() + UInt64(seconds * 1_000_000_000)
    }

    /// Returns false at the deadline. Always polls at least once, so a zero timeout is a readiness check.
    private static func wait(_ descriptor: Int32, _ events: Int32, until deadline: UInt64) throws -> Bool {
        while true {
            let current = now()
            let remaining = deadline > current ? deadline - current : 0
            var entry = pollfd(fd: descriptor, events: Int16(events), revents: 0)
            let status = Darwin.poll(&entry, 1, Int32((remaining + 999_999) / 1_000_000))
            if status > 0 {
                let ready = Int32(entry.revents)
                if ready & POLLNVAL != 0 { throw DiscordSocketError.ioFailure }
                // Readers still drain buffered data after a hangup; writers cannot proceed.
                if events == POLLOUT && ready & (POLLHUP | POLLERR) != 0 { throw DiscordSocketError.closed }
                return true
            }
            if status < 0 && errno != EINTR { throw DiscordSocketError.ioFailure }
            if now() >= deadline { return false }
        }
    }

    private static func failure(_ code: Int32) -> DiscordSocketError {
        [EPIPE, ECONNRESET, ENOTCONN].contains(code) ? .closed : .ioFailure
    }
}
