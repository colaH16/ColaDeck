import DeckGuardShared
import Foundation
import IOKit
import IOKit.hidsystem
import Testing

@MainActor
private final class FakeKeyboard: GuardedKeyboard {
    var presence = DevicePresence.present
    var closes = 0
    var outcome = CloseOutcome.closed

    func close() -> CloseOutcome {
        closes += 1
        return outcome
    }
}

@MainActor
private final class Fixture {
    static let user = ConsoleIdentity(uid: 501, auditSession: 100_001)
    static let other = ConsoleIdentity(uid: 502, auditSession: 100_002)

    var time: UInt64 = 1_000
    var console: ConsoleIdentity? = Fixture.user
    var openError: (any Error)?
    var whileOpening: (() -> Void)?
    var opened: [UInt64] = []
    var revoked: [UUID] = []
    var closeFailures = 0
    let keyboard = FakeKeyboard()
    let peer = GuardPeerID(connection: UUID(), console: Fixture.user)

    private(set) lazy var core = GuardCore(
        now: { [unowned self] in time },
        console: { [unowned self] in console },
        open: { [unowned self] id in
            if let openError { throw openError }
            opened.append(id)
            whileOpening?()
            return keyboard
        },
        revoke: { [unowned self] in revoked.append($0) },
        closeFailed: { [unowned self] in closeFailures += 1 })

    func acquire(_ peer: GuardPeerID? = nil, version: Int = DeckGuard.protocolVersion) -> Int {
        core.acquire(peer ?? self.peer, version: version, parentID: 10)
    }

    func renew(_ peer: GuardPeerID? = nil) -> Int {
        core.renew(peer ?? self.peer, version: DeckGuard.protocolVersion)
    }

    func release(_ peer: GuardPeerID? = nil) -> Int {
        core.release(peer ?? self.peer, version: DeckGuard.protocolVersion)
    }
}

@MainActor
struct GuardCoreTests {
    private let second: UInt64 = 1_000_000_000

    @Test func checkDoesNotOpenOrRenewAndRequiresTheCurrentConsole() {
        let f = Fixture()
        func read() -> Int {
            f.core.monitoringAccess(f.peer, version: DeckGuard.protocolVersion) { .granted }
        }
        #expect(D200Access.decode(read()) == .granted)
        #expect(f.opened.isEmpty && f.core.remaining == nil)
        #expect(f.acquire() == 0)
        f.time += second
        let left = f.core.remaining
        let busy = f.core.monitoringAccess(f.peer, version: DeckGuard.protocolVersion) {
            Issue.record("A privacy check must not block a live lease")
            return .granted
        }
        #expect(D200Access.decode(busy) == .unavailable)
        #expect(f.core.remaining == left && f.keyboard.closes == 0)
        #expect(f.release() == 0)
        let old = f.core.monitoringAccess(f.peer, version: 1) { Issue.record("old version"); return .granted }
        #expect(D200Access.decode(old) == .unavailable)
        let switched = f.core.monitoringAccess(f.peer, version: DeckGuard.protocolVersion) {
            f.console = Fixture.other
            return .granted
        }
        #expect(switched == DeckGuardError.wrongSession.rawValue)
        #expect(D200Access.decode(read()) == .unavailable)
    }

    @Test func accessCodesAreIndependentFromLeaseAndTransportReplies() {
        #expect(D200Access.classify(kIOHIDAccessTypeGranted) == .granted)
        #expect(D200Access.classify(kIOHIDAccessTypeDenied) == .denied)
        #expect(D200Access.classify(kIOHIDAccessTypeUnknown) == .unknown)
        for access in [D200Access.granted, .denied, .unknown, .unavailable] {
            #expect(D200Access.decode(access.reply) == access)
        }
        for bad in [0, 10, 104, -1, Int.max, Int.min, 204] {
            #expect(D200Access.decode(bad) == .unavailable)
            #expect(D200OpenFailure(reply: bad) == nil)
        }
        #expect(D200OpenFailure(reply: 1 << 32) == nil)
    }

    @Test func keyboardOpenErrorsRoundTripWithoutLeases() throws {
        for (status, reason) in [(kIOReturnNotPermitted, DeckGuardError.notPermitted),
                                 (kIOReturnNotPrivileged, .notPrivileged),
                                 (kIOReturnExclusiveAccess, .exclusiveAccess),
                                 (kIOReturnNoDevice, .deviceChanged),
                                 (kIOReturnNotAttached, .deviceChanged),
                                 (Int32.max, .openFailed), (Int32.min, .openFailed)] {
            let f = Fixture()
            f.openError = D200OpenFailure(status: status)
            let failure = try #require(D200OpenFailure(reply: f.acquire()))
            #expect(failure.status == status && failure.reason == reason)
            #expect(f.core.remaining == nil && f.keyboard.closes == 0)
        }
    }

    @Test func releaseClosesOnceWithoutRevoking() {
        let f = Fixture()
        #expect(f.acquire() == 0 && f.opened == [10])
        #expect(f.release() == 0)
        #expect(f.release() == DeckGuardError.notOwner.rawValue)
        f.core.disconnected(f.peer.connection)
        #expect(f.keyboard.closes == 1 && f.revoked.isEmpty && f.core.check() == nil)
    }

    @Test func leaseEndsExactlyAtDeadline() {
        let f = Fixture()
        #expect(f.acquire() == 0)
        #expect(f.core.check() == 5 * second)
        f.time += 5 * second - 1
        #expect(f.core.check() == 1 && f.keyboard.closes == 0)
        f.time += 1
        #expect(f.core.check() == nil)
        #expect(f.keyboard.closes == 1 && f.revoked == [f.peer.connection])
    }

    @Test func renewExtendsOnlyValidLease() {
        let f = Fixture()
        #expect(f.renew() == DeckGuardError.notOwner.rawValue)
        #expect(f.acquire() == 0)
        for _ in 0..<10 {
            f.time += 4 * second
            #expect(f.renew() == 0)
        }
        #expect(f.core.check() == 5 * second) // never accumulates
        f.time += 5 * second
        #expect(f.renew() == DeckGuardError.notOwner.rawValue)
        #expect(f.keyboard.closes == 1)
    }

    @Test func hasSingleOwner() {
        let f = Fixture()
        let rival = GuardPeerID(connection: UUID(), console: Fixture.user)
        #expect(f.acquire() == 0)
        #expect(f.acquire() == DeckGuardError.busy.rawValue)
        #expect(f.acquire(rival) == DeckGuardError.busy.rawValue)
        #expect(f.renew(rival) == DeckGuardError.notOwner.rawValue)
        #expect(f.release(rival) == DeckGuardError.notOwner.rawValue)
        f.core.disconnected(rival.connection)
        #expect(f.keyboard.closes == 0 && f.opened.count == 1)
        // An expired lease does not block the next owner.
        f.time += 5 * second
        #expect(f.acquire(rival) == 0)
        #expect(f.keyboard.closes == 1 && f.revoked == [f.peer.connection])
        #expect(f.renew() == DeckGuardError.notOwner.rawValue)
    }

    @Test func disconnectReleases() {
        let f = Fixture()
        #expect(f.acquire() == 0)
        f.core.disconnected(f.peer.connection)
        #expect(f.keyboard.closes == 1 && f.revoked.isEmpty)
    }

    @Test func userSwitchReleases() {
        for next in [nil, Fixture.other, ConsoleIdentity(uid: 501, auditSession: 100_009)] {
            let f = Fixture()
            #expect(f.acquire() == 0)
            f.console = next
            #expect(f.core.check() == nil)
            #expect(f.keyboard.closes == 1 && f.revoked == [f.peer.connection])
        }
    }

    @Test func onlyConsoleSessionMayAcquire() {
        let f = Fixture()
        f.console = Fixture.other
        #expect(f.acquire() == DeckGuardError.wrongSession.rawValue)
        f.console = nil
        #expect(f.acquire() == DeckGuardError.wrongSession.rawValue)
        #expect(f.opened.isEmpty)
    }

    @Test func userSwitchWhileOpeningReleases() {
        let f = Fixture()
        f.whileOpening = { [unowned f] in f.console = Fixture.other }
        let failure = D200OpenFailure(reply: f.acquire())
        #expect(failure?.reason == .wrongSession && failure?.status == kIOReturnSuccess)
        #expect(f.keyboard.closes == 1 && f.core.check() == nil)
    }

    @Test func postOpenCloseFailureIsStillFatal() {
        let f = Fixture()
        f.openError = D200OpenFailure(afterOpen: .closeFailed)
        let failure = D200OpenFailure(reply: f.acquire())
        #expect(failure?.status == 0 && failure?.reason == .closeFailed)
        #expect(f.closeFailures == 1)
        f.openError = nil
        #expect(f.acquire() == DeckGuardError.closeFailed.rawValue && f.opened.isEmpty)
        #expect(D200OpenFailure(reply: (2 << 32) | DeckGuardError.notPermitted.rawValue) == nil)
    }

    @Test func unplugReleases() {
        let f = Fixture()
        #expect(f.acquire() == 0)
        f.keyboard.presence = .gone
        f.keyboard.outcome = .deviceGone
        #expect(f.renew() == DeckGuardError.deviceGone.rawValue)
        #expect(f.keyboard.closes == 1 && f.revoked == [f.peer.connection] && f.closeFailures == 0)
    }

    @Test func registryErrorEndsLeaseAtOnce() {
        let f = Fixture()
        #expect(f.acquire() == 0)
        f.keyboard.presence = .error
        #expect(f.renew() == DeckGuardError.registryFailed.rawValue)
        #expect(f.keyboard.closes == 1 && f.revoked == [f.peer.connection])
        f.keyboard.presence = .present // a later good answer does not revive the lease
        #expect(f.renew() == DeckGuardError.notOwner.rawValue)

        let polled = Fixture()
        #expect(polled.acquire() == 0)
        polled.keyboard.presence = .error
        #expect(polled.core.check() == nil)
        #expect(polled.keyboard.closes == 1 && polled.revoked == [polled.peer.connection])
    }

    @Test func rivalDoesNotSeeWhyALeaseEnded() {
        let f = Fixture()
        #expect(f.acquire() == 0)
        f.keyboard.presence = .error
        let rival = GuardPeerID(connection: UUID(), console: Fixture.user)
        #expect(f.renew(rival) == DeckGuardError.notOwner.rawValue)
        #expect(f.keyboard.closes == 1 && f.revoked == [f.peer.connection])
    }

    @Test func releaseReportsCloseOutcome() {
        let expected: [(CloseOutcome, Int)] = [
            (.closed, 0),
            (.deviceGone, DeckGuardError.deviceGone.rawValue),
            (.failed, DeckGuardError.closeFailed.rawValue)
        ]
        for (outcome, code) in expected {
            let f = Fixture()
            f.keyboard.outcome = outcome
            #expect(f.acquire() == 0)
            #expect(f.release() == code)
            #expect(f.closeFailures == (outcome == .failed ? 1 : 0))
        }
    }

    @Test func remainingDoesNotCheckTheLease() {
        let f = Fixture()
        #expect(f.core.remaining == nil)
        #expect(f.acquire() == 0)
        f.keyboard.presence = .error
        f.time += 2 * second
        #expect(f.core.remaining == 3 * second)
        f.time += 4 * second
        #expect(f.core.remaining == 0 && f.keyboard.closes == 0)
    }

    @Test func versionMustMatch() {
        let f = Fixture()
        let mismatch = DeckGuardError.versionMismatch.rawValue
        #expect(DeckGuard.protocolVersion == 3)
        for version in [0, 1, 2, 4] {
            #expect(f.acquire(version: version) == mismatch)
            let access = f.core.monitoringAccess(f.peer, version: version) {
                Issue.record("version \(version) must not reach the privacy check")
                return .granted
            }
            #expect(access == mismatch)
        }
        #expect(f.opened.isEmpty)

        #expect(f.acquire() == 0)
        f.time += second
        for version in [0, 1, 2, 4] {
            #expect(f.core.renew(f.peer, version: version) == mismatch)
            #expect(f.core.release(f.peer, version: version) == mismatch)
        }
        #expect(f.core.remaining == 4 * second && f.keyboard.closes == 0)
    }

    @Test func openErrorLeavesNoLease() {
        let f = Fixture()
        f.openError = DeckGuardError.notPermitted
        #expect(f.acquire() == DeckGuardError.notPermitted.rawValue)
        f.openError = CocoaError(.fileNoSuchFile)
        #expect(f.acquire() == DeckGuardError.openFailed.rawValue)
        #expect(f.core.check() == nil)
        f.openError = nil
        #expect(f.acquire() == 0)
    }

    @Test func failedCloseIsReported() {
        let f = Fixture()
        f.keyboard.outcome = .failed
        #expect(f.acquire() == 0)
        f.keyboard.presence = .error
        #expect(f.renew() == DeckGuardError.closeFailed.rawValue)
        #expect(f.closeFailures == 1 && f.core.check() == nil)
        // Nothing is granted while the process is ending.
        #expect(f.acquire() == DeckGuardError.closeFailed.rawValue && f.opened.count == 1)
    }

    @Test func failedCloseWhileOpeningIsReported() {
        let f = Fixture()
        f.openError = DeckGuardError.closeFailed
        #expect(f.acquire() == DeckGuardError.closeFailed.rawValue)
        #expect(f.closeFailures == 1 && f.core.check() == nil)
    }
}
