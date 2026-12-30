import DeckGuardShared
import Foundation
import ServiceManagement

/// Asks the daemon to keep the D200 keyboard away from the system. Each lease has its own connection.
@MainActor
final class D200GuardClient {
    /// Registered only by an explicit choice in the UI, never from here.
    static let service = SMAppService.daemon(plistName: DeckGuard.helperID + ".plist")

    /// Called once if a held lease ends while no call is in progress. Otherwise that call throws.
    var onLoss: (() -> Void)?

    private let open: @MainActor () throws -> NSXPCConnection
    private var link: Link?
    private var generation: UInt64 = 0 // changes with every connection, so late callbacks are ignored

    convenience init() {
        self.init(open: { try D200GuardClient.daemonConnection() })
    }

    /// Lets tests connect to something other than the daemon. `open` returns a connection not yet resumed.
    init(open: @escaping @MainActor () throws -> NSXPCConnection) {
        self.open = open
    }

    /// Only a fresh client may make this one-shot, non-leasing request.
    func monitoringAccess() async -> D200Access {
        guard !Task.isCancelled, link == nil, let connection = try? open() else { return .unavailable }
        let link = connect(connection)
        defer { drop(link) }
        let code = await withTaskCancellationHandler {
            await exchange(link, timeout: 4) {
                $0.monitoringAccess(version: DeckGuard.protocolVersion, reply: $1)
            }
        } onCancel: {
            link.end()
        }
        guard !Task.isCancelled, self.link === link else { return .unavailable }
        return D200Access.decode(code)
    }

    func acquire(parentID: UInt64) async throws {
        try Task.checkCancellation()
        guard link == nil else { throw DeckGuardError.busy }
        let link = connect(try open())
        do {
            try await withTaskCancellationHandler {
                try await call(link, timeout: 12, acquiring: true) { // launchd may delay a restart by 10 s
                    $0.acquire(version: DeckGuard.protocolVersion, parentID: parentID, reply: $1)
                }
            } onCancel: {
                link.end() // on the cancelling thread, without waiting for the main actor
            }
            try Task.checkCancellation()
        } catch {
            drop(link)
            throw Task.isCancelled ? CancellationError() : error
        }
    }

    func renew() async throws {
        guard let link else { throw DeckGuardError.notOwner }
        try await call(link, timeout: 3) {
            $0.renew(version: DeckGuard.protocolVersion, reply: $1)
        }
    }

    /// Used by the coordinator when it needs evidence of a successful release.
    func releaseConfirmed() async throws {
        guard link != nil else { throw DeckGuardError.connectionLost }
        try await release()
    }

    func release() async throws {
        guard let link else { return }
        // Even without an answer, the daemon releases the keyboard once the connection is gone.
        defer { drop(link) }
        try await call(link, timeout: 3) {
            $0.endLease(version: DeckGuard.protocolVersion, reply: $1)
        }
    }

    private static func daemonConnection() throws -> NSXPCConnection {
        let requirement = try PeerRequirement.forPeer(DeckGuard.helperID, ownID: DeckGuard.appID)
        guard service.status == .enabled else { throw DeckGuardError.notEnabled }
        let new = NSXPCConnection(machServiceName: DeckGuard.helperID, options: .privileged)
        new.setCodeSigningRequirement(requirement)
        return new
    }

    private func connect(_ new: NSXPCConnection) -> Link {
        new.remoteObjectInterface = NSXPCInterface(with: DeckGuardXPC.self)
        generation += 1
        let current = generation
        // XPC calls this on its own queue.
        let ended: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.connectionEnded(current) }
        }
        new.interruptionHandler = ended
        new.invalidationHandler = ended
        let link = Link(new, generation: current)
        self.link = link
        new.resume()
        return link
    }

    private func connectionEnded(_ ended: UInt64) {
        guard let link, link.generation == ended else { return }
        let busy = link.isBusy
        drop(link)
        if !busy { onLoss?() }
    }

    /// Also fails the calls still waiting on this connection.
    private func drop(_ old: Link) {
        guard link === old else { return }
        link = nil
        old.end()
    }

    private func exchange(_ link: Link, timeout: TimeInterval,
                      _ send: (any DeckGuardXPC, @escaping @Sendable (Int) -> Void) -> Void) async -> Int {
        let id = UUID()
        defer { link.finish(id) }
        let code: Int = await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            guard link.begin(id, answer) else {
                return answer.give(DeckGuardError.connectionLost.rawValue)
            }
            let proxy = link.connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                answer.give(Self.code(for: error).rawValue)
            }
            guard let daemon = proxy as? any DeckGuardXPC else {
                return answer.give(DeckGuardError.badReply.rawValue)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                answer.give(DeckGuardError.timedOut.rawValue)
            }
            send(daemon) { answer.give($0) }
        }
        return code
    }

    private func call(_ link: Link, timeout: TimeInterval, acquiring: Bool = false,
                      _ send: (any DeckGuardXPC, @escaping @Sendable (Int) -> Void) -> Void) async throws {
        let code = await exchange(link, timeout: timeout, send)
        if acquiring, let failure = D200OpenFailure(reply: code) {
            drop(link)
            throw failure
        }
        guard code == DeckGuard.success else {
            drop(link)
            throw DeckGuardError(rawValue: code) ?? .badReply
        }
        // The connection may have ended right after the answer.
        guard self.link === link else { throw DeckGuardError.connectionLost }
    }

    nonisolated static func code(for error: any Error) -> DeckGuardError {
        let error = error as NSError
        // NSXPCConnectionCodeSigningRequirementFailure
        return error.domain == NSCocoaErrorDomain && error.code == 4102 ? .untrustedPeer : .connectionLost
    }
}

/// One connection and the calls in flight on it. NSXPCConnection is thread-safe; the lock guards the rest.
private final class Link: @unchecked Sendable {
    let connection: NSXPCConnection
    let generation: UInt64
    private let lock = NSLock()
    private var calls: [UUID: FirstAnswer] = [:]
    private var ended = false

    init(_ connection: NSXPCConnection, generation: UInt64) {
        self.connection = connection
        self.generation = generation
    }

    /// True until every caller has seen its answer.
    var isBusy: Bool { lock.withLock { !calls.isEmpty } }

    /// False if the connection has already ended.
    func begin(_ id: UUID, _ answer: FirstAnswer) -> Bool {
        lock.withLock {
            calls[id] = answer
            return !ended
        }
    }

    func finish(_ id: UUID) {
        lock.withLock { calls[id] = nil }
    }

    func end() {
        let waiting = lock.withLock {
            ended = true
            return Array(calls.values)
        }
        connection.invalidate()
        for answer in waiting { answer.give(DeckGuardError.connectionLost.rawValue) }
    }
}

/// Resumes once, with whatever comes first: reply, connection error or timeout.
private final class FirstAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int, Never>?

    init(_ continuation: CheckedContinuation<Int, Never>) {
        self.continuation = continuation
    }

    func give(_ code: Int) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: code)
    }
}
