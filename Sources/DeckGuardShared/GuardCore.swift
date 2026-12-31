import Foundation

package enum DevicePresence: Sendable {
    case present
    case gone
    /// The registry could not tell.
    case error
}

package enum CloseOutcome: Sendable {
    case closed
    /// Closing failed because the device is gone. Nothing is seized.
    case deviceGone
    /// The keyboard may still be seized.
    case failed
}

@MainActor
package protocol GuardedKeyboard: AnyObject {
    var presence: DevicePresence { get }
    func close() -> CloseOutcome
}

package struct GuardPeerID: Equatable, Sendable {
    package let connection: UUID
    package let console: ConsoleIdentity

    package init(connection: UUID, console: ConsoleIdentity) {
        self.connection = connection
        self.console = console
    }
}

/// Lease rules of the daemon, without XPC or IOKit.
@MainActor
package final class GuardCore {
    private struct Lease {
        let peer: GuardPeerID
        let parentID: UInt64
        let keyboard: any GuardedKeyboard
        var deadline: UInt64
    }

    /// No two share a connection or a device.
    private var leases: [Lease] = []
    private var broken = false // a close failed; nothing is granted until the process ends
    private let now: @MainActor () -> UInt64
    private let console: @MainActor () -> ConsoleIdentity?
    private let open: @MainActor (UInt64) throws -> any GuardedKeyboard
    private let revoke: @MainActor (UUID) -> Void
    private let closeFailed: @MainActor () -> Void

    /// - Parameters:
    ///   - now: monotonic nanoseconds that keep counting during sleep
    ///   - revoke: tells a connection that it lost its lease
    ///   - closeFailed: must end the process, so that the kernel lets go of the keyboard
    package init(now: @escaping @MainActor () -> UInt64,
                 console: @escaping @MainActor () -> ConsoleIdentity?,
                 open: @escaping @MainActor (UInt64) throws -> any GuardedKeyboard,
                 revoke: @escaping @MainActor (UUID) -> Void,
                 closeFailed: @escaping @MainActor () -> Void) {
        self.now = now
        self.console = console
        self.open = open
        self.revoke = revoke
        self.closeFailed = closeFailed
    }

    /// No lease creation, renewal or hardware access. Recheck the console across the query.
    package func monitoringAccess(_ peer: GuardPeerID, version: Int, check: () -> D200Access) -> Int {
        guard version == DeckGuard.protocolVersion else { return DeckGuardError.versionMismatch.rawValue }
        // The synchronous OS privacy check must never delay an active lease's expiry or release.
        guard leases.isEmpty else { return DeckGuardError.busy.rawValue }
        guard !broken, console() == peer.console else { return DeckGuardError.wrongSession.rawValue }
        let access = check()
        guard console() == peer.console else { return DeckGuardError.wrongSession.rawValue }
        return access.reply
    }

    package func acquire(_ peer: GuardPeerID, version: Int, parentID: UInt64) -> Int {
        guard version == DeckGuard.protocolVersion else { return DeckGuardError.versionMismatch.rawValue }
        guard console() == peer.console else { return DeckGuardError.wrongSession.rawValue }
        if let ended = endIfInvalid(for: peer) { return ended.rawValue }
        guard !broken else { return DeckGuardError.closeFailed.rawValue }
        guard leases.count < DeckGuard.maximumLeases, !leases.contains(where: {
            $0.peer.connection == peer.connection || $0.parentID == parentID
        }) else { return DeckGuardError.busy.rawValue }
        do {
            let keyboard = try open(parentID)
            leases.append(Lease(peer: peer, parentID: parentID, keyboard: keyboard,
                                deadline: now() + DeckGuard.leaseNanoseconds))
        } catch let failure as D200OpenFailure {
            if failure.reason == .closeFailed { fail() }
            return failure.reply
        } catch {
            let error = error as? DeckGuardError ?? .openFailed
            if error == .closeFailed { fail() }
            return error.rawValue
        }
        // The user may have switched while the device was opening.
        guard console() == peer.console else {
            let outcome = end(peer.connection)
            endIfInvalid() // the other lease has lost its console too
            return D200OpenFailure(afterOpen: outcome == .failed ? .closeFailed : .wrongSession).reply
        }
        return DeckGuard.success
    }

    package func renew(_ peer: GuardPeerID, version: Int) -> Int {
        guard version == DeckGuard.protocolVersion else { return DeckGuardError.versionMismatch.rawValue }
        if let ended = endIfInvalid(for: peer) { return ended.rawValue }
        guard let index = leases.firstIndex(where: { $0.peer == peer })
        else { return DeckGuardError.notOwner.rawValue }
        // Closing the other keyboard failed, so the process is about to end.
        guard !broken else { return DeckGuardError.closeFailed.rawValue }
        leases[index].deadline = now() + DeckGuard.leaseNanoseconds
        return DeckGuard.success
    }

    package func release(_ peer: GuardPeerID, version: Int) -> Int {
        guard version == DeckGuard.protocolVersion else { return DeckGuardError.versionMismatch.rawValue }
        guard leases.contains(where: { $0.peer == peer }) else { return DeckGuardError.notOwner.rawValue }
        switch end(peer.connection) {
        case .closed: return DeckGuard.success
        case .deviceGone: return DeckGuardError.deviceGone.rawValue
        case .failed: return DeckGuardError.closeFailed.rawValue
        }
    }

    package func disconnected(_ connection: UUID) {
        end(connection)
    }

    /// Ends every lease that is no longer valid. Returns the same as `remaining`.
    @discardableResult
    package func check() -> UInt64? {
        endIfInvalid()
        return remaining
    }

    /// Nanoseconds until the first deadline, without checking any lease. Nil without a lease.
    package var remaining: UInt64? {
        guard let deadline = leases.map(\.deadline).min() else { return nil }
        let time = now()
        return time < deadline ? deadline - time : 0
    }

    /// Ends and revokes each lease that is no longer valid, or no longer known to be.
    /// Returns the reason if one of them belonged to `peer`.
    @discardableResult
    private func endIfInvalid(for peer: GuardPeerID? = nil) -> DeckGuardError? {
        var ended: DeckGuardError?
        for lease in leases {
            guard let reason = problem(of: lease) else { continue }
            let outcome = end(lease.peer.connection)
            revoke(lease.peer.connection)
            if lease.peer == peer { ended = outcome == .failed ? .closeFailed : reason }
        }
        return ended
    }

    private func problem(of lease: Lease) -> DeckGuardError? {
        if now() >= lease.deadline || console() != lease.peer.console { return .notOwner }
        return switch lease.keyboard.presence {
        case .present: nil
        case .gone: .deviceGone
        case .error: .registryFailed
        }
    }

    @discardableResult
    private func end(_ connection: UUID) -> CloseOutcome {
        guard let index = leases.firstIndex(where: { $0.peer.connection == connection }) else { return .closed }
        let old = leases.remove(at: index)
        let outcome = old.keyboard.close()
        if outcome == .failed { fail() }
        return outcome
    }

    private func fail() {
        broken = true
        closeFailed()
    }
}
