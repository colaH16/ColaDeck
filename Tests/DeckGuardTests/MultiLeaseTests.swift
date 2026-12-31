import DeckGuardShared
import Foundation
import Testing

@MainActor
private final class FakeKeyboard: GuardedKeyboard {
    var presence = DevicePresence.present
    var outcome = CloseOutcome.closed
    var closes = 0

    func close() -> CloseOutcome {
        closes += 1
        return outcome
    }
}

/// Device 10 belongs to `first`, device 11 to `second`.
@MainActor
private final class Fixture {
    static let user = ConsoleIdentity(uid: 501, auditSession: 100_001)

    var time: UInt64 = 1_000
    var console: ConsoleIdentity? = Fixture.user
    var whileOpening: (() -> Void)?
    var openError: (any Error)?
    var opened: [UInt64] = []
    var revoked: [UUID] = []
    var closeFailures = 0
    let keyboards: [UInt64: FakeKeyboard] = [10: FakeKeyboard(), 11: FakeKeyboard(), 12: FakeKeyboard()]
    let first = GuardPeerID(connection: UUID(), console: Fixture.user)
    let second = GuardPeerID(connection: UUID(), console: Fixture.user)
    let third = GuardPeerID(connection: UUID(), console: Fixture.user)

    private(set) lazy var core = GuardCore(
        now: { [unowned self] in time },
        console: { [unowned self] in console },
        open: { [unowned self] id in
            if let openError { throw openError }
            guard let keyboard = keyboards[id] else { throw DeckGuardError.deviceChanged }
            opened.append(id)
            whileOpening?()
            return keyboard
        },
        revoke: { [unowned self] in revoked.append($0) },
        closeFailed: { [unowned self] in closeFailures += 1 })

    func acquire(_ peer: GuardPeerID, _ id: UInt64) -> Int {
        core.acquire(peer, version: DeckGuard.protocolVersion, parentID: id)
    }

    func renew(_ peer: GuardPeerID) -> Int { core.renew(peer, version: DeckGuard.protocolVersion) }
    func release(_ peer: GuardPeerID) -> Int { core.release(peer, version: DeckGuard.protocolVersion) }
    func closes(_ id: UInt64) -> Int { keyboards[id]?.closes ?? -1 }

    func acquireBoth() {
        #expect(acquire(first, 10) == 0)
        #expect(acquire(second, 11) == 0)
    }
}

@MainActor
struct MultiLeaseTests {
    private let second: UInt64 = 1_000_000_000
    private let busy = DeckGuardError.busy.rawValue
    private let notOwner = DeckGuardError.notOwner.rawValue

    @Test func twoDevicesNeedTwoConnections() {
        let f = Fixture()
        #expect(f.acquire(f.first, 10) == 0)
        #expect(f.acquire(f.first, 11) == busy) // same connection
        #expect(f.acquire(f.second, 10) == busy) // same device
        #expect(f.acquire(f.second, 11) == 0)
        #expect(f.acquire(f.second, 11) == busy)
        #expect(f.acquire(f.third, 12) == busy) // no third lease
        #expect(f.opened == [10, 11])
        #expect(f.closes(10) == 0 && f.closes(11) == 0 && f.revoked.isEmpty)
    }

    @Test func releaseClosesOnlyTheOwnKeyboard() {
        let f = Fixture()
        f.acquireBoth()
        #expect(f.release(f.third) == notOwner)
        #expect(f.release(f.second) == 0)
        #expect(f.closes(10) == 0 && f.closes(11) == 1)
        #expect(f.release(f.second) == notOwner && f.renew(f.second) == notOwner)
        #expect(f.renew(f.first) == 0)
        // The free slot and device can be used again.
        #expect(f.acquire(f.third, 11) == 0)
        #expect(f.release(f.first) == 0)
        #expect(f.closes(10) == 1 && f.closes(11) == 1 && f.revoked.isEmpty)
    }

    @Test func leasesExpireIndependently() {
        let f = Fixture()
        #expect(f.acquire(f.first, 10) == 0)
        f.time += 2 * second
        #expect(f.acquire(f.second, 11) == 0)
        #expect(f.core.remaining == 3 * second) // the earliest deadline
        f.time += 3 * second
        #expect(f.core.check() == 2 * second)
        #expect(f.closes(10) == 1 && f.closes(11) == 0 && f.revoked == [f.first.connection])
        #expect(f.renew(f.second) == 0)
        #expect(f.renew(f.first) == notOwner)
        f.time += 5 * second
        #expect(f.core.check() == nil)
        #expect(f.closes(11) == 1 && f.revoked == [f.first.connection, f.second.connection])
    }

    @Test func renewDoesNotExtendTheOtherLease() {
        let f = Fixture()
        f.acquireBoth()
        f.time += 4 * second
        #expect(f.renew(f.second) == 0)
        #expect(f.core.remaining == second)
        f.time += second
        #expect(f.renew(f.second) == 0)
        #expect(f.closes(10) == 1 && f.closes(11) == 0 && f.revoked == [f.first.connection])
    }

    @Test func disconnectReleasesOnlyItsOwnLease() {
        let f = Fixture()
        f.acquireBoth()
        f.core.disconnected(f.third.connection)
        f.core.disconnected(f.first.connection)
        #expect(f.closes(10) == 1 && f.closes(11) == 0 && f.revoked.isEmpty)
        #expect(f.renew(f.second) == 0)
    }

    @Test func lossOfOneDeviceKeepsTheOther() {
        for (presence, reason) in [(DevicePresence.gone, DeckGuardError.deviceGone), (.error, .registryFailed)] {
            let f = Fixture()
            f.acquireBoth()
            f.keyboards[10]?.presence = presence
            f.keyboards[10]?.outcome = .deviceGone
            #expect(f.renew(f.first) == reason.rawValue)
            #expect(f.renew(f.second) == 0)
            #expect(f.closes(10) == 1 && f.closes(11) == 0)
            #expect(f.revoked == [f.first.connection] && f.closeFailures == 0)
        }
    }

    @Test func consoleLossEndsBoth() {
        for next in [nil, ConsoleIdentity(uid: 502, auditSession: 100_002)] {
            let f = Fixture()
            f.acquireBoth()
            f.console = next
            #expect(f.core.check() == nil)
            #expect(f.closes(10) == 1 && f.closes(11) == 1)
            #expect(f.revoked == [f.first.connection, f.second.connection])
        }
    }

    @Test func consoleLossWhileOpeningEndsBoth() {
        let f = Fixture()
        #expect(f.acquire(f.first, 10) == 0)
        f.whileOpening = { [unowned f] in f.console = nil }
        #expect(D200OpenFailure(reply: f.acquire(f.second, 11))?.reason == .wrongSession)
        #expect(f.closes(10) == 1 && f.closes(11) == 1 && f.core.remaining == nil)
        #expect(f.revoked == [f.first.connection]) // the second one gets its reply instead
    }

    @Test func failedSecondOpenKeepsTheFirstLease() {
        let f = Fixture()
        #expect(f.acquire(f.first, 10) == 0)
        f.openError = DeckGuardError.deviceChanged
        #expect(f.acquire(f.second, 11) == DeckGuardError.deviceChanged.rawValue)
        #expect(f.renew(f.first) == 0 && f.closes(10) == 0)
        f.openError = nil
        #expect(f.acquire(f.second, 11) == 0)
    }

    @Test func failedCloseStopsEverything() {
        let f = Fixture()
        f.acquireBoth()
        f.keyboards[10]?.outcome = .failed
        #expect(f.release(f.first) == DeckGuardError.closeFailed.rawValue)
        #expect(f.closeFailures == 1)
        #expect(f.renew(f.second) == DeckGuardError.closeFailed.rawValue)
        #expect(f.acquire(f.third, 12) == DeckGuardError.closeFailed.rawValue)
        #expect(f.opened == [10, 11])
    }

    @Test func privacyCheckWaitsForBothLeases() {
        let f = Fixture()
        f.acquireBoth()
        #expect(f.release(f.first) == 0)
        let held = f.core.monitoringAccess(f.first, version: DeckGuard.protocolVersion) {
            Issue.record("A privacy check must not block a live lease")
            return .granted
        }
        #expect(held == busy)
        #expect(f.release(f.second) == 0)
        let free = f.core.monitoringAccess(f.first, version: DeckGuard.protocolVersion) { .granted }
        #expect(D200Access.decode(free) == .granted)
    }
}
