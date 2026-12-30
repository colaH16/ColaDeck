import DeckGuardShared
import Foundation
import IOKit
import Testing
@testable import ColaDeck

/// Answers over an anonymous listener inside the test process.
private final class FakeDaemon: NSObject, NSXPCListenerDelegate, DeckGuardXPC, @unchecked Sendable {
    let listener = NSXPCListener.anonymous()
    private let lock = NSLock()
    private var code: Int? = 0
    private var connections: [NSXPCConnection] = []
    private var unanswered: [@Sendable (Int) -> Void] = []

    override init() {
        super.init()
        listener.delegate = self
        listener.resume()
    }

    var waiting: Int { lock.withLock { unanswered.count } }

    /// Nil leaves calls without an answer.
    func answer(_ code: Int?) { lock.withLock { self.code = code } }

    func disconnect() {
        let old = lock.withLock {
            defer { connections = [] }
            return connections
        }
        for connection in old { connection.invalidate() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: DeckGuardXPC.self)
        connection.exportedObject = self
        lock.withLock { connections.append(connection) }
        connection.resume()
        return true
    }

    /// The version of every call so far.
    var versions: [Int] { lock.withLock { received } }
    private var received: [Int] = []

    func monitoringAccess(version: Int, reply: @escaping @Sendable (Int) -> Void) { handle(version, reply) }
    func acquire(version: Int, parentID: UInt64, reply: @escaping @Sendable (Int) -> Void) { handle(version, reply) }
    func renew(version: Int, reply: @escaping @Sendable (Int) -> Void) { handle(version, reply) }
    func endLease(version: Int, reply: @escaping @Sendable (Int) -> Void) { handle(version, reply) }

    private func handle(_ version: Int, _ reply: @escaping @Sendable (Int) -> Void) {
        let code = lock.withLock {
            received.append(version)
            if self.code == nil { unanswered.append(reply) }
            return self.code
        }
        if let code { reply(code) }
    }
}

// The test process is not signed as ColaDeck, so no test ever reaches launchd or the device.
@MainActor
struct D200GuardClientTests {
    @MainActor
    private final class Counter {
        var value = 0
    }

    private func makeClient(_ daemon: FakeDaemon) -> D200GuardClient {
        D200GuardClient(open: { NSXPCConnection(listenerEndpoint: daemon.listener.endpoint) })
    }

    private func wait(for condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        let met = condition()
        try #require(met)
    }

    @Test func queryDistinguishesAccessFromLeaseAndTransportCodes() async throws {
        let daemon = FakeDaemon()
        let client = makeClient(daemon)
        for access in [D200Access.unknown, .denied, .granted, .unavailable] {
            daemon.answer(access.reply)
            #expect(await client.monitoringAccess() == access)
        }
        daemon.answer(0)
        #expect(await client.monitoringAccess() == .unavailable)
        try await client.acquire(parentID: 1)
        daemon.answer(D200Access.granted.reply)
        #expect(await client.monitoringAccess() == .unavailable)
        daemon.answer(0)
        try await client.renew()
        try await client.releaseConfirmed()
    }

    @Test func cancelledCheckAndIncompatibleHelperNeverAuthorize() async throws {
        let daemon = FakeDaemon()
        let client = makeClient(daemon)
        daemon.answer(nil)
        let query = Task { await client.monitoringAccess() }
        try await wait { daemon.waiting == 1 }
        query.cancel()
        #expect(await query.value == .unavailable)
        daemon.answer(DeckGuardError.versionMismatch.rawValue)
        #expect(await client.monitoringAccess() == .unavailable)
    }

    @Test func everyCallNamesTheCurrentVersionAndAStaleHelperIsRefused() async throws {
        let daemon = FakeDaemon()
        let client = makeClient(daemon)
        _ = await client.monitoringAccess()
        try await client.acquire(parentID: 1)
        try await client.renew()
        try await client.releaseConfirmed()
        #expect(daemon.versions == [3, 3, 3, 3])

        daemon.answer(DeckGuardError.versionMismatch.rawValue)
        await #expect(throws: DeckGuardError.versionMismatch) { try await client.acquire(parentID: 1) }
        #expect(daemon.versions.count == 5) // no retry
    }

    @Test func onlyAcquireDecodesRawOpenErrors() async throws {
        let daemon = FakeDaemon()
        let client = makeClient(daemon)
        let failure = try #require(D200OpenFailure(status: kIOReturnNotPrivileged))
        daemon.answer(failure.reply)
        #expect(await client.monitoringAccess() == .unavailable)
        await #expect(throws: failure) { try await client.acquire(parentID: 1) }
        daemon.answer(0)
        try await client.acquire(parentID: 1)
        daemon.answer(failure.reply)
        await #expect(throws: DeckGuardError.badReply) { try await client.renew() }
    }

    @Test func cancelledTaskNeverConnects() async {
        let opens = Counter()
        let client = D200GuardClient(open: {
            opens.value += 1
            throw DeckGuardError.notEnabled
        })
        let task = Task { try await client.acquire(parentID: 1) }
        task.cancel() // before the task gets the main actor
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(opens.value == 0)
    }

    @Test func cancellationEndsAcquireAtOnce() async throws {
        let daemon = FakeDaemon()
        daemon.answer(nil)
        let client = makeClient(daemon)
        var losses = 0
        client.onLoss = { losses += 1 }
        let task = Task { try await client.acquire(parentID: 1) }
        try await wait { daemon.waiting == 1 }

        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(2)) // not the 12 s timeout

        daemon.answer(0)
        try await client.acquire(parentID: 1) // nothing left behind
        try await client.release()
        #expect(losses == 0)
    }

    @Test func disconnectFailsCallThenLaterLossIsReported() async throws {
        let daemon = FakeDaemon()
        let client = makeClient(daemon)
        var losses = 0
        client.onLoss = { losses += 1 }
        try await client.acquire(parentID: 1)

        daemon.answer(nil)
        let renewal = Task { try await client.renew() }
        try await wait { daemon.waiting == 1 }
        daemon.disconnect()
        await #expect(throws: DeckGuardError.connectionLost) { try await renewal.value }
        #expect(losses == 0) // the call reported it

        daemon.answer(0)
        try await client.acquire(parentID: 1)
        daemon.disconnect()
        try await wait { losses > 0 }
        #expect(losses == 1)
        await #expect(throws: DeckGuardError.notOwner) { try await client.renew() }
    }

    @Test func releaseFailsOtherCallsOnItsConnection() async throws {
        let daemon = FakeDaemon()
        let client = makeClient(daemon)
        try await client.acquire(parentID: 1)
        daemon.answer(nil)
        let renewal = Task { try await client.renew() }
        try await wait { daemon.waiting == 1 }
        daemon.answer(0)
        try await client.release()
        await #expect(throws: DeckGuardError.connectionLost) { try await renewal.value }
    }

    @Test func closeOutcomesReachTheCaller() async throws {
        let daemon = FakeDaemon()
        let client = makeClient(daemon)
        for outcome in [DeckGuardError.deviceGone, .closeFailed] {
            daemon.answer(0)
            try await client.acquire(parentID: 1)
            daemon.answer(outcome.rawValue)
            await #expect(throws: outcome) { try await client.release() }
        }
    }

    @Test func unsignedProcessFailsClosed() async {
        let client = D200GuardClient()
        var losses = 0
        client.onLoss = { losses += 1 }
        for _ in 0..<2 { // a failure leaves nothing behind that would report busy
            await #expect(throws: DeckGuardError.untrustedSignature) { try await client.acquire(parentID: 1) }
        }
        #expect(losses == 0)
    }

    @Test func withoutLeaseRenewFailsAndReleaseDoesNothing() async throws {
        let client = D200GuardClient()
        await #expect(throws: DeckGuardError.notOwner) { try await client.renew() }
        try await client.release()
    }

    @Test func signingFailureIsDistinguished() {
        #expect(D200GuardClient.code(for: NSError(domain: NSCocoaErrorDomain, code: 4102)) == .untrustedPeer)
        #expect(D200GuardClient.code(for: NSError(domain: NSCocoaErrorDomain, code: 4097)) == .connectionLost)
        #expect(D200GuardClient.code(for: NSError(domain: "other", code: 4102)) == .connectionLost)
    }
}
