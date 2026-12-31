import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Everything runs on the test's own thread.
private final class FakeDeck: DeckDevice, @unchecked Sendable {
    let interrupted: @Sendable () -> Void
    let notify: @Sendable (DeckEvent) -> Void
    var identity: DeckIdentity? { nil }
    var removed = false
    var didConnect = true
    var acceptingInput = true
    var frames: [DeckFrame] = []
    var holds: [HoldQuery] = []
    var suspended: [Bool] = []
    var starts = 0, stops = 0, shutdowns = 0

    init(_ interrupted: @escaping @Sendable () -> Void, _ notify: @escaping @Sendable (DeckEvent) -> Void) {
        self.interrupted = interrupted
        self.notify = notify
    }

    func present(_ frame: DeckFrame) { frames.append(frame) }
    func suspend(_ value: Bool) { suspended.append(value) }
    func setBrightness(_ settings: BrightnessSettings) {}
    func confirm(_ hold: HoldQuery) { holds.append(hold) }
    func start() { starts += 1 }
    func stop() { stops += 1 }
    func shutdown() { shutdowns += 1 }

    func session(_ state: ConsoleSession, _ generation: UInt64) { notify(.session(state, generation)) }
    func report(_ keys: Set<Int>, down: Set<Int> = [], at time: TimeInterval, generation: UInt64 = 1) {
        notify(.input(generation, 7, down, keys, physical: keys, wasClear: true, time))
    }
    func press(_ key: Int, at time: TimeInterval, generation: UInt64 = 1) {
        report([key], down: [key], at: time, generation: generation)
    }
    func fail() {
        acceptingInput = false
        interrupted()
    }
}

private final class PairRig: @unchecked Sendable {
    var log: [String] = []
    var made: [FakeDeck] = []
    /// Stands for the controller: tracks who holds what. Keys 0-2 talk, 3-5 silence.
    var holds = DiscordHolds()
    var changes: [DiscordHolds.Change] = []
    private(set) var pair: DeckWorkerPair!
    var a: FakeDeck { made[0] }
    var b: FakeDeck { made[1] }

    init() {
        pair = DeckWorkerPair(interrupted: { [unowned self] in self.log.append("interrupted") },
                              detached: { [unowned self] in self.log.append("detached") },
                              shared: { [unowned self] in self.share($0) },
                              notify: { [unowned self] in self.take($0) }) { _, interrupted, notify in
            let deck = FakeDeck(interrupted, notify)
            self.made.append(deck)
            return deck
        }
    }

    private func take(_ event: DeckEvent) {
        log.append(Self.text(event))
        if case .input(_, _, let down, let held, _, _, let time) = event { apply(down, held, time, .mk2(1)) }
    }

    private func share(_ hold: SharedHold) {
        switch hold {
        case .input(let generation, _, let down, let held, let time):
            log.append("shared \(generation) \(down.sorted()) \(held.sorted())")
            apply(down, held, time, .mk2Shared(1))
        case .cancel:
            log.append("cancel")
            holds.cancel()
        }
    }

    private func apply(_ down: Set<Int>, _ held: Set<Int>, _ time: TimeInterval, _ device: HoldDevice) {
        var actions: [Int: DiscordAction] = [:]
        for key in held where key < 6 { actions[key] = key < 3 ? .talk : .silence }
        let change = holds.apply(.init(device: device, down: down, held: held, actions: actions, time: time))
        if change != .none { changes.append(change) }
        // Every press takes over at once.
        if holds.isWaiting { holds.start() }
    }

    /// Both unlocked and showing a page with hold keys, in the revision that `FakeDeck` reports.
    func showHolds() {
        unlock()
        var page = frame(1, 7)
        page.holds = Set(0..<6)
        pair.present(page)
    }

    private static func text(_ event: DeckEvent) -> String {
        switch event {
        case .session(let state, let generation): "session \(state) \(generation)"
        case .input(let generation, _, let down, _, let physical, _, _):
            "input \(generation) \(down.sorted()) \(physical.sorted())"
        case .physical(let keys, _): "physical \(keys.sorted())"
        case .holding(let hold): "holding \(hold.generation) \(hold.key)"
        case .brightnessFailed(let failed): "brightness \(failed)"
        case .ended(let error): "ended \(error.map { "\($0)" } ?? "nil")"
        }
    }

    func frame(_ generation: UInt64, _ revision: UInt64) -> DeckFrame {
        DeckFrame(generation: generation, revision: revision, keys: Array(repeating: nil, count: 15))
    }

    /// Both unlocked, with different numbers of their own.
    func unlock(a: UInt64 = 1, b: UInt64 = 1) {
        self.a.session(.unlocked, a)
        self.b.session(.unlocked, b)
        log = []
    }
}

struct DeckWorkerPairTests {
    @Test func onlyTwoDifferentDevicesAreAccepted() {
        #expect(SameModel.exactlyTwo([4, 9]) == [4, 9])
        for ids: [UInt64] in [[], [4], [4, 4], [0, 4], [4, 9, 12]] {
            #expect(SameModel.exactlyTwo(ids) == nil)
            #expect(DeckWorkerPair(deviceIDs: ids, interrupted: {}, detached: {}, notify: { _ in }) == nil)
        }
    }

    @Test func bothShareOneSessionAndGetFramesWithTheirOwnNumbers() {
        let rig = PairRig()
        rig.a.session(.unlocked, 1)
        rig.pair.present(rig.frame(1, 5))
        #expect(rig.a.frames.count == 1 && rig.b.frames.isEmpty)
        // The second one joins without another session, and gets the frame that is already there.
        rig.b.session(.unlocked, 3)
        #expect(rig.log == ["session unlocked 1"])
        #expect(rig.b.frames.map(\.generation) == [3] && rig.b.frames.map(\.revision) == [5])
        rig.pair.present(rig.frame(9, 6))
        #expect(rig.a.frames.count == 1 && rig.b.frames.count == 1)
    }

    @Test func simultaneousPressesRunOnce() {
        let rig = PairRig()
        rig.unlock()
        rig.a.press(3, at: 10)
        rig.b.press(3, at: 10)
        rig.b.report([], at: 11)
        rig.a.report([], at: 12)
        #expect(rig.log == ["input 1 [3] [3]", "input 1 [] []"])
    }

    @Test func overlappingPressCountsOnlyAfterItsRelease() {
        let rig = PairRig()
        rig.unlock()
        rig.a.press(1, at: 10)
        rig.b.press(2, at: 11)
        rig.a.report([], at: 12)
        rig.log = []
        // Still the press that began while the other device was in use.
        rig.b.report([2, 4], down: [4], at: 13)
        rig.b.report([], at: 14)
        #expect(rig.log.isEmpty)
        rig.b.press(2, at: 15)
        rig.b.report([], at: 16)
        #expect(rig.log == ["input 1 [2] [2]", "input 1 [] []"])
    }

    @Test func lateReportFromBeforeTheReleaseIsDropped() {
        let rig = PairRig()
        rig.unlock()
        rig.a.press(1, at: 10)
        rig.a.report([], at: 12)
        rig.log = []
        rig.b.press(2, at: 11)
        rig.b.report([], at: 13)
        #expect(rig.log.isEmpty)
    }

    @Test func onlyTheDeviceInUseConfirmsAHold() {
        let rig = PairRig()
        rig.unlock(a: 1, b: 4)
        rig.b.press(2, at: 10, generation: 4)
        rig.log = []
        rig.pair.confirm(HoldQuery(generation: 1, revision: 7, key: 2, started: 10))
        #expect(rig.a.holds.isEmpty && rig.b.holds.map(\.generation) == [4])
        rig.a.notify(.holding(HoldQuery(generation: 1, revision: 7, key: 2, started: 10)))
        #expect(rig.log.isEmpty)
        rig.b.notify(.holding(rig.b.holds[0]))
        #expect(rig.log == ["holding 1 2"])
        rig.b.report([], at: 11, generation: 4)
        rig.pair.confirm(HoldQuery(generation: 1, revision: 7, key: 2, started: 10))
        #expect(rig.b.holds.count == 1)
    }

    @Test func lockStopsTheDeviceThatHasNotNoticedIt() {
        let rig = PairRig()
        rig.unlock()
        rig.a.session(.locked, 2)
        rig.pair.present(rig.frame(2, 8))
        #expect(rig.b.frames.isEmpty)
        rig.b.press(5, at: 10)
        #expect(rig.log == ["session locked 2", "physical [5]"])
        rig.b.session(.locked, 2)
        #expect(rig.log.count == 2 && rig.b.frames.map(\.revision) == [8])
    }

    @Test func deviceThatMissedAShortLockGoesOn() {
        let rig = PairRig()
        rig.unlock()
        rig.a.session(.locked, 2)
        rig.a.session(.unlocked, 3)
        rig.pair.present(rig.frame(3, 9))
        #expect(rig.b.frames.map(\.generation) == [1])
        rig.b.press(5, at: 10)
        #expect(rig.log.last == "input 3 [5] [5]")
    }

    @Test func losingOneCancelsItsPressAndKeepsTheOther() {
        let rig = PairRig()
        rig.unlock()
        rig.a.press(1, at: 10)
        rig.log = []
        rig.a.fail()
        #expect(rig.log == ["interrupted", "physical []"])
        // Queued events of the lost device must still be dropped by the owner.
        #expect(!rig.pair.acceptingInput)
        rig.pair.settle()
        #expect(rig.pair.acceptingInput && rig.b.stops == 0)

        rig.a.notify(.ended(.disconnected))
        #expect(rig.log.last == "detached")
        rig.log = []
        rig.a.press(1, at: 11)
        #expect(rig.log.isEmpty)
        rig.b.press(2, at: HIDReport.now)
        #expect(rig.log == ["input 1 [2] [2]"])
        // The loss was already reported, so a normal return is no failure.
        rig.pair.stop()
        rig.b.notify(.ended(nil))
        #expect(rig.log.last == "ended nil")
    }

    @Test func remainingDeviceGoesOnAfterAChangeOnlyTheLostOneSaw() {
        let rig = PairRig()
        rig.unlock()
        // A short lock. The first device is lost before it could report the end of it.
        rig.a.session(.locked, 2)
        rig.a.fail()
        rig.pair.settle()
        #expect(rig.log == ["session locked 2", "interrupted", "session unlocked 3"])
        rig.pair.present(rig.frame(3, 9))
        #expect(rig.a.frames.isEmpty && rig.b.frames.map(\.generation) == [1])
        rig.b.press(5, at: 10)
        #expect(rig.log.last == "input 3 [5] [5]")
    }

    @Test func lossWhileStoppingStartsNoSession() {
        let rig = PairRig()
        rig.unlock()
        rig.a.session(.locked, 2)
        rig.pair.stop()
        rig.a.fail()
        #expect(rig.log == ["session locked 2", "interrupted"])
    }

    @Test func brightnessWarningOfALostDeviceIsCleared() {
        let rig = PairRig()
        rig.unlock()
        rig.a.notify(.brightnessFailed(true))
        rig.a.fail()
        #expect(rig.log == ["brightness true", "interrupted", "brightness false"])
        // Without another device the warning outlives the connection.
        rig.log = []
        rig.b.notify(.brightnessFailed(true))
        rig.b.fail()
        #expect(rig.log == ["brightness true", "interrupted"])
    }

    @Test func brightnessWarningOfTheRemainingDeviceStays() {
        let rig = PairRig()
        rig.unlock()
        rig.a.notify(.brightnessFailed(true))
        rig.b.notify(.brightnessFailed(true))
        rig.log = []
        rig.a.fail()
        #expect(rig.log == ["interrupted"])
    }

    @Test func bothHaveToOpen() {
        let rig = PairRig()
        rig.b.didConnect = false
        rig.a.session(.unlocked, 1)
        rig.b.notify(.ended(.occupied))
        #expect(rig.a.stops == 1 && !rig.pair.acceptingInput)
        #expect(!rig.log.contains("detached") && !rig.log.contains { $0.hasPrefix("ended") })
        rig.a.notify(.ended(nil))
        #expect(rig.log.last == "ended occupied")
    }

    @Test func unconfirmedCloseIsNeverForgotten() {
        let rig = PairRig()
        rig.unlock()
        rig.a.fail()
        rig.a.notify(.ended(.close))
        rig.pair.settle()
        rig.pair.stop()
        rig.b.notify(.ended(nil))
        #expect(rig.log.filter { $0.hasPrefix("ended") } == ["ended close"])
    }

    @Test func commandsReachBoth() {
        let rig = PairRig()
        rig.pair.start()
        rig.pair.suspend(true)
        rig.pair.shutdown()
        for deck in rig.made {
            #expect(deck.starts == 1 && deck.suspended == [true] && deck.stops == 1 && deck.shutdowns == 1)
        }
        #expect(!rig.pair.acceptingInput)
    }
}

/// Keys 0-2 talk, 3-5 silence. Every other key is no hold.
struct DeckWorkerPairHoldTests {
    private func holdRig() -> PairRig {
        let rig = PairRig()
        rig.showHolds()
        return rig
    }

    @Test(arguments: [false, true], [0, 1])
    func onlyTheLastReleaseOfBothEnds(ownerFirst: Bool, second: Int) {
        let rig = holdRig()
        rig.a.press(0, at: 10)
        rig.b.press(second, at: 11)
        #expect(rig.log == ["input 1 [0] [0]", "shared 1 [\(second)] [\(second)]"])
        (ownerFirst ? rig.a : rig.b).report([], at: 12)
        #expect(rig.changes.isEmpty && rig.holds.group?.sources.count == 1)
        (ownerFirst ? rig.b : rig.a).report([], at: 13)
        #expect(rig.changes == [.released] && rig.holds.group == nil)
        // Both are free again.
        rig.log = []
        rig.b.press(9, at: 14)
        #expect(rig.log == ["input 1 [9] [9]"])
    }

    @Test func theOwnerCanJoinAgain() {
        let rig = holdRig()
        rig.a.press(0, at: 10)
        rig.b.press(0, at: 11)
        rig.a.report([], at: 12)
        rig.a.press(1, at: 13)
        rig.b.report([], at: 14)
        #expect(rig.changes.isEmpty && rig.holds.group?.sources == [HoldSource(device: .mk2(1), key: 1)])
        rig.a.report([], at: 15)
        #expect(rig.changes == [.released])
    }

    @Test(arguments: [(0, 3), (3, 0)])
    func laterOppositeReplacesWithoutReactivation(old: Int, new: Int) {
        let rig = holdRig()
        rig.a.press(old, at: 10)
        rig.b.press(new, at: 11)
        #expect(rig.changes == [.replaced] && rig.holds.group?.mixed == true)
        rig.b.report([], at: 12)
        #expect(rig.changes == [.replaced, .released] && rig.holds.group == nil)
        // The old key is still down, but does nothing until it is pressed again.
        rig.a.report([], at: 13)
        #expect(rig.changes.count == 2)
        rig.a.press(old, at: 14)
        #expect(rig.holds.group?.key == old && rig.holds.group?.mixed == false)
    }

    @Test func otherKeysNeverOverlapAHold() {
        let rig = holdRig()
        rig.a.press(0, at: 10)
        rig.log = []
        rig.b.press(9, at: 11)
        rig.b.report([9, 1], down: [1], at: 12)
        #expect(rig.log.isEmpty && rig.holds.group != nil)
        rig.b.report([], at: 13)
        rig.b.press(1, at: 14)
        rig.a.report([], at: 15)
        rig.log = []
        // The owner has no key down, but the other device is still in use.
        rig.a.press(9, at: 16)
        rig.a.report([], at: 17)
        #expect(rig.log.isEmpty && rig.holds.group != nil)

        let busy = holdRig()
        busy.a.press(9, at: 10)
        busy.log = []
        busy.b.press(0, at: 11)
        busy.a.report([], at: 12)
        busy.b.report([], at: 13)
        #expect(busy.log == ["input 1 [] []"])
    }

    // Also if it replaces the hold key within one report and is then the only key down.
    @Test(arguments: [false, true], [[0, 9], [9]] as [Set<Int>])
    func anotherKeyDuringAnOverlapOnlyCancels(byOwner: Bool, keys: Set<Int>) {
        let rig = holdRig()
        rig.a.press(0, at: 10)
        rig.b.press(0, at: 11)
        rig.log = []
        (byOwner ? rig.a : rig.b).report(keys, down: [9], at: 12)
        #expect(rig.log.first == "cancel" && !rig.log.contains { $0.contains("[9]") && $0.hasPrefix("input") })
        #expect(rig.holds.group == nil)
        // A new hold on the other device has to wait for the release, too.
        (byOwner ? rig.b : rig.a).report([0, 1], down: [1], at: 13)
        #expect(rig.holds.group == nil)
        rig.a.report([], at: 14)
        rig.b.report([], at: 15)
        rig.log = []
        rig.b.press(9, at: 16)
        #expect(rig.log == ["input 1 [9] [9]"])
    }

    @Test func pressFromBeforeTheReleaseStillJoins() {
        let rig = holdRig()
        rig.a.press(0, at: 10)
        rig.a.report([], at: 12)
        rig.log = []
        rig.b.press(0, at: 11)
        rig.b.report([], at: 13)
        #expect(rig.log == ["shared 1 [0] [0]", "shared 1 [] []"])
        rig.b.press(9, at: 14)
        #expect(rig.log.last == "input 1 [9] [9]")
    }

    @Test func oldRevisionCannotJoin() {
        let rig = holdRig()
        rig.a.press(0, at: 10)
        var next = rig.frame(1, 8)
        next.holds = [0]
        rig.pair.present(next)
        rig.log = []
        rig.b.press(0, at: 11)
        #expect(rig.log.isEmpty)
    }

    @Test func aLockEndsTheOverlap() {
        let rig = holdRig()
        rig.a.press(0, at: 10)
        rig.b.press(0, at: 11)
        rig.a.session(.locked, 2)
        rig.log = []
        // B has not noticed the lock yet.
        rig.b.report([0, 1], down: [1], at: 12)
        rig.b.report([], at: 13)
        var locked = rig.frame(2, 7)
        locked.holds = Set(0..<6)
        rig.pair.present(locked)
        rig.b.session(.locked, 2)
        rig.b.press(1, at: 14, generation: 2)
        #expect(!rig.log.contains { $0.hasPrefix("shared") || $0.hasPrefix("input") })
        rig.b.report([], at: 15, generation: 2)
        rig.a.report([], at: 16, generation: 2)
        rig.log = []
        rig.b.press(1, at: 17, generation: 2)
        #expect(rig.log == ["input 2 [1] [1]"])
    }

    @Test(arguments: [false, true])
    func losingOneDuringAnOverlapLeavesTheOtherUsable(ownerLost: Bool) {
        let rig = holdRig()
        rig.a.press(0, at: 10)
        rig.b.press(0, at: 11)
        rig.log = []
        let lost = ownerLost ? rig.a : rig.b, rest = ownerLost ? rig.b : rig.a
        lost.fail()
        #expect(rig.log == (ownerLost ? ["interrupted", "physical []"] : ["interrupted"]))
        rig.pair.settle()
        lost.press(1, at: 12)
        rest.report([], at: 13)
        rig.log = []
        rest.press(9, at: 14)
        #expect(rig.log == ["input 1 [9] [9]"])
    }
}

@MainActor
private final class MenuState {
    var log: [String] = []
    var pairs = MenuBarController.Pairs()
    var device = MenuBarController.Device()
    var accepts = false
}

@MainActor
struct PairMenuTests {
    @Test func pairsAreConnectedOnlyByTheirOwnCommands() {
        let state = MenuState(), bar = MenuBarController(activate: { true })
        bar.follow({ state.device }, toggle: { state.log.append("toggle") }, stopRecovery: {})
        bar.followD200({ D200Link(isHelperReady: true) }, connect: { state.log.append("one D200") }, disconnect: {},
                       confirm: { state.accepts })
        bar.followPairs({ state.pairs }, connectMK2: { state.log.append("both MK2") },
                        connectD200: { state.log.append("both D200") },
                        disconnectD200: { state.log.append("return D200") })
        #expect(bar.bothMK2Line.isEnabled && !bar.bothD200Line.isEnabled && bar.secondD200Line.isHidden)
        bar.connectBothMK2()
        bar.toggleBothD200()
        #expect(state.log == ["both MK2"])

        state.device.isConnected = true
        bar.connectBothMK2()
        #expect(state.log == ["both MK2"])

        state.pairs.canConnectD200 = true
        bar.toggleBothD200()
        #expect(state.log == ["both MK2"])
        state.accepts = true
        bar.toggleBothD200()
        #expect(state.log == ["both MK2", "both D200"])

        // The label still offers to connect.
        state.pairs = .init(isD200Active: true, d200Status: "D200 연결됨")
        bar.toggleBothD200()
        #expect(state.log.count == 2)
        bar.refresh()
        #expect(!bar.secondD200Line.isHidden && !bar.bothMK2Line.isEnabled)
        bar.toggleBothD200()
        #expect(state.log.last == "return D200")
    }
}
