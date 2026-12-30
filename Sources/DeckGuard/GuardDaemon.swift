import DeckGuardShared
import Foundation
import SystemConfiguration

/// NSXPCConnection is thread-safe, but not every SDK marks it Sendable.
struct ConnectionBox: @unchecked Sendable {
    let value: NSXPCConnection
}

/// Owns all state on the main actor. `main.swift` keeps the main run loop running.
@MainActor
final class GuardDaemon {
    static let shared = GuardDaemon()

    private static let pollNanoseconds: UInt64 = 250_000_000
    private static let idleSeconds = 15

    private var connections: [UUID: ConnectionBox] = [:]
    private var consoleStore: SCDynamicStore?
    private let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
    private lazy var core = GuardCore(
        now: { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }, // includes sleep
        console: { ConsoleIdentity.active() },
        open: { try SeizedKeyboard.open(parentID: $0) },
        revoke: { [weak self] in self?.revoke($0) },
        closeFailed: { [weak self] in
            // The kernel closes the device with the process. A request gets its reply first.
            guard let self, self.serving != nil else { exit(EXIT_FAILURE) }
            self.mustExit = true
        }
    )
    private var serving: UUID? // connection whose request is running
    private var mustExit = false

    private init() {}

    func start() {
        timer.setEventHandler { MainActor.assumeIsolated { GuardDaemon.shared.tick() } }
        timer.schedule(deadline: .now() + .seconds(Self.idleSeconds))
        timer.resume()
        watchConsole()
    }

    func connected(_ id: UUID, _ connection: ConnectionBox) {
        connections[id] = connection
    }

    func disconnected(_ id: UUID) {
        connections[id] = nil
        core.disconnected(id)
        requestEnded()
    }

    func perform(_ peer: GuardPeerID, reply: @Sendable (Int) -> Void, _ request: @MainActor (GuardCore) -> Int) {
        // The connection may have been dropped while the request was waiting.
        guard let connection = connections[peer.connection] else {
            return reply(DeckGuardError.notOwner.rawValue)
        }
        serving = peer.connection
        let code = request(core)
        serving = nil
        reply(code)

        if mustExit {
            connection.value.scheduleSendBarrierBlock { exit(EXIT_FAILURE) }
            // Never hold the keyboard longer because of a stuck peer.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { exit(EXIT_FAILURE) }
        } else if connections[peer.connection] == nil {
            // Revoked by its own request: the reply still has to carry the reason.
            connection.value.scheduleSendBarrierBlock { connection.value.invalidate() }
        }
        requestEnded()
    }

    private func revoke(_ id: UUID) {
        guard let connection = connections.removeValue(forKey: id), id != serving else { return }
        connection.value.invalidate()
    }

    fileprivate func consoleChanged() {
        core.check() // the timer keeps running: lease poll or idle countdown
    }

    private func tick() {
        let left = core.check()
        if left == nil, idle { exit(EXIT_SUCCESS) } // launchd starts the daemon again on demand
        rearm(left)
    }

    private var idle = true

    /// A running lease poll is never postponed, so frequent requests cannot hold it off.
    private func requestEnded() {
        if idle { rearm(core.remaining) }
    }

    /// Checks a lease often and exactly at its deadline. Otherwise counts down to the idle exit.
    private func rearm(_ left: UInt64?) {
        if let left {
            idle = false
            timer.schedule(deadline: .now() + .nanoseconds(Int(min(left, Self.pollNanoseconds))))
        } else {
            idle = true
            timer.schedule(deadline: .now() + .seconds(Self.idleSeconds))
        }
    }

    /// Makes user switches take effect at once. The lease poll covers a missed notification.
    private func watchConsole() {
        let callback: SCDynamicStoreCallBack = { _, _, _ in
            MainActor.assumeIsolated { GuardDaemon.shared.consoleChanged() }
        }
        guard let store = SCDynamicStoreCreate(nil, DeckGuard.helperID as CFString, callback, nil) else { return }
        let key = SCDynamicStoreKeyCreateConsoleUser(nil)
        guard SCDynamicStoreSetNotificationKeys(store, [key] as CFArray, nil),
              SCDynamicStoreSetDispatchQueue(store, .main) else { return }
        consoleStore = store
    }
}

/// Exported to one connection. XPC calls it on a private queue.
final class GuardPeer: NSObject, DeckGuardXPC, Sendable {
    private let id: GuardPeerID

    init(id: GuardPeerID) {
        self.id = id
        super.init()
    }

    func monitoringAccess(version: Int, reply: @escaping @Sendable (Int) -> Void) {
        perform(reply) { $0.monitoringAccess($1, version: version, check: D200Access.current) }
    }

    func acquire(version: Int, parentID: UInt64, reply: @escaping @Sendable (Int) -> Void) {
        perform(reply) { $0.acquire($1, version: version, parentID: parentID) }
    }

    func renew(version: Int, reply: @escaping @Sendable (Int) -> Void) {
        perform(reply) { $0.renew($1, version: version) }
    }

    func endLease(version: Int, reply: @escaping @Sendable (Int) -> Void) {
        perform(reply) { $0.release($1, version: version) }
    }

    private func perform(_ reply: @escaping @Sendable (Int) -> Void,
                         _ request: @escaping @MainActor @Sendable (GuardCore, GuardPeerID) -> Int) {
        let id = id
        DispatchQueue.main.async { // a queue keeps requests and disconnects in order
            MainActor.assumeIsolated {
                GuardDaemon.shared.perform(id, reply: reply) { request($0, id) }
            }
        }
    }
}

final class GuardListenerDelegate: NSObject, NSXPCListenerDelegate, Sendable {
    /// The listener has already enforced the signing requirement.
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let console = ConsoleIdentity(uid: connection.effectiveUserIdentifier,
                                      auditSession: connection.auditSessionIdentifier)
        guard ConsoleIdentity.active() == console else { return false }

        let id = UUID()
        connection.exportedInterface = NSXPCInterface(with: DeckGuardXPC.self)
        connection.exportedObject = GuardPeer(id: GuardPeerID(connection: id, console: console))
        let ended: @Sendable () -> Void = {
            DispatchQueue.main.async { MainActor.assumeIsolated { GuardDaemon.shared.disconnected(id) } }
        }
        connection.invalidationHandler = ended
        connection.interruptionHandler = ended
        let box = ConnectionBox(value: connection)
        DispatchQueue.main.async { MainActor.assumeIsolated { GuardDaemon.shared.connected(id, box) } }
        connection.resume()
        return true
    }
}
