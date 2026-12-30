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
        let keyboard: any GuardedKeyboard
        var deadline: UInt64
    }

    private var lease: Lease?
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
        guard lease == nil else { return DeckGuardError.busy.rawValue }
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
        guard lease == nil else { return DeckGuardError.busy.rawValue }
        do {
            let keyboard = try open(parentID)
            lease = Lease(peer: peer, keyboard: keyboard, deadline: now() + DeckGuard.leaseNanoseconds)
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
            return D200OpenFailure(afterOpen: end() == .failed ? .closeFailed : .wrongSession).reply
        }
        return DeckGuard.success
    }

    package func renew(_ peer: GuardPeerID, version: Int) -> Int {
        guard version == DeckGuard.protocolVersion else { return DeckGuardError.versionMismatch.rawValue }
        if let ended = endIfInvalid(for: peer) { return ended.rawValue }
        guard lease?.peer == peer else { return DeckGuardError.notOwner.rawValue }
        lease?.deadline = now() + DeckGuard.leaseNanoseconds
        return DeckGuard.success
    }

    package func release(_ peer: GuardPeerID, version: Int) -> Int {
        guard version == DeckGuard.protocolVersion else { return DeckGuardError.versionMismatch.rawValue }
        guard lease?.peer == peer else { return DeckGuardError.notOwner.rawValue }
        switch end() {
        case .closed: return DeckGuard.success
        case .deviceGone: return DeckGuardError.deviceGone.rawValue
        case .failed: return DeckGuardError.closeFailed.rawValue
        }
    }

    package func disconnected(_ connection: UUID) {
        if lease?.peer.connection == connection { end() }
    }

    /// Ends a lease that is no longer valid. Returns the nanoseconds left, or nil without a lease.
    @discardableResult
    package func check() -> UInt64? {
        endIfInvalid()
        return remaining
    }

    /// Nanoseconds left, without checking the lease. Nil without a lease.
    package var remaining: UInt64? {
        guard let lease else { return nil }
        let time = now()
        return time < lease.deadline ? lease.deadline - time : 0
    }

    /// Ends and revokes a lease that is no longer valid, or no longer known to be.
    /// Returns the reason if the lease belonged to `peer`.
    @discardableResult
    private func endIfInvalid(for peer: GuardPeerID? = nil) -> DeckGuardError? {
        guard let lease else { return nil }
        let reason: DeckGuardError
        if now() >= lease.deadline || console() != lease.peer.console {
            reason = .notOwner
        } else {
            switch lease.keyboard.presence {
            case .present: return nil
            case .gone: reason = .deviceGone
            case .error: reason = .registryFailed
            }
        }
        let outcome = end()
        revoke(lease.peer.connection)
        guard lease.peer == peer else { return nil }
        return outcome == .failed ? .closeFailed : reason
    }

    @discardableResult
    private func end() -> CloseOutcome {
        guard let old = lease else { return .closed }
        lease = nil
        let outcome = old.keyboard.close()
        if outcome == .failed { fail() }
        return outcome
    }

    private func fail() {
        broken = true
        closeFailed()
    }
}
