import DeckCore
import Testing
@testable import ColaDeck

/// Keys 0-2 talk, 3-5 silence. Every other key is foreign.
@Suite("Owners of a held Discord action")
struct DiscordHoldsTests {
    private func report(_ down: Set<Int>, _ held: Set<Int>, time: Double = 1,
                        from device: HoldDevice = .mk2(1)) -> DiscordHolds.Report {
        var actions: [Int: DiscordAction] = [:]
        for key in held where key < 6 { actions[key] = key < 3 ? .talk : .silence }
        return DiscordHolds.Report(device: device, down: down, held: held, actions: actions, time: time)
    }

    /// A group that has taken over.
    private func started(_ keys: Set<Int>, from device: HoldDevice = .mk2(1)) -> DiscordHolds {
        var holds = DiscordHolds()
        let change = holds.apply(report(keys, keys, from: device))
        #expect(change == .none && holds.isWaiting)
        holds.start()
        return holds
    }

    private func keys(_ holds: DiscordHolds) -> Set<Int> { Set((holds.group?.sources ?? []).map(\.key)) }

    @Test(arguments: [[0, 1, 2], [2, 1, 0], [1, 0, 2], [3, 4, 5], [5, 3, 4]])
    func onlyTheLastReleaseEnds(order: [Int]) {
        var holds = started([order[0]])
        var held: Set<Int> = [order[0]]
        for key in order.dropFirst() {
            held.insert(key)
            let change = holds.apply(report([key], held, time: 2))
            #expect(change == .none && !holds.isWaiting)
        }
        #expect(keys(holds) == Set(order) && holds.group?.started == 1)
        for key in order {
            held.remove(key)
            let change = holds.apply(report([], held, time: 3))
            #expect(change == (held.isEmpty ? .released : .none))
        }
        let again = holds.apply(report([], [], time: 4))
        #expect(again == .none && holds.group == nil)
    }

    @Test func sameReportCountsAllAndSwapsContinue() {
        var holds = started([0, 1])
        #expect(keys(holds) == [0, 1])
        let swap = holds.apply(report([2], [2]))
        #expect(swap == .none && keys(holds) == [2])
        let end = holds.apply(report([], []))
        #expect(end == .released)
    }

    @Test(arguments: [(0, 3), (3, 0)])
    func oppositeReplacesAllOldKeys(old: Int, new: Int) {
        var holds = started([old, old + 1])
        let replaced = holds.apply(report([new], [old, old + 1, new], time: 2))
        #expect(replaced == .replaced && holds.isWaiting && keys(holds) == [new])
        #expect(holds.group?.mixed == true)
        holds.start()
        let oldUp = holds.apply(report([], [old + 1, new]))
        #expect(oldUp == .none && keys(holds) == [new])
        let newUp = holds.apply(report([], [old + 1]))
        #expect(newUp == .released && holds.group == nil)
        // The last old key is still down and stays inert until it goes down again.
        let idle = holds.apply(report([], [old + 1]))
        #expect(idle == .none && holds.group == nil)
        _ = holds.apply(report([], []))
        _ = holds.apply(report([old + 1], [old + 1]))
        #expect(keys(holds) == [old + 1] && holds.group?.mixed == false)
    }

    @Test func pressingAnOldKeyAgainTakesOver() {
        var holds = started([0])
        _ = holds.apply(report([3], [0, 3]))
        holds.start()
        _ = holds.apply(report([], [3]))
        let again = holds.apply(report([0], [0, 3]))
        #expect(again == .replaced && holds.group?.action == .talk && keys(holds) == [0])
    }

    @Test func unorderedOppositesAlwaysMute() {
        let idle = started([0, 3])
        #expect(idle.group?.action == .silence && keys(idle) == [3] && idle.group?.mixed == true)

        var talking = started([0])
        let fromTalk = talking.apply(report([1, 3], [0, 1, 3]))
        #expect(fromTalk == .replaced && talking.group?.action == .silence && keys(talking) == [3])

        var silent = started([3])
        let fromSilence = silent.apply(report([0, 4], [0, 3, 4]))
        #expect(fromSilence == .none && silent.group?.action == .silence)
        #expect(keys(silent) == [3, 4] && silent.group?.mixed == true)
    }

    // Released before it could start: nothing to hold, but the overlap still ends muted.
    @Test(arguments: [(0, 3), (3, 0)])
    func quickOverlapStillMutes(old: Int, new: Int) {
        var holds = started([old])
        _ = holds.apply(report([new], [old, new]))
        let up = holds.apply(report([], [old]))
        #expect(up == .none && holds.isWaiting)
        #expect(holds.group?.action == .silence && holds.group?.mixed == true && keys(holds).isEmpty)
        holds.start()
        #expect(holds.group == nil && !holds.isWaiting)
    }

    // The keys did not overlap, so the second press is a normal one.
    @Test func pressAfterAReleaseWaitsUnmixed() {
        var holds = started([0])
        _ = holds.apply(report([], []))
        let next = holds.apply(report([3], [3]))
        #expect(next == .none && holds.isWaiting && holds.group?.mixed == false)
        let up = holds.apply(report([], []))
        #expect(up == .none && holds.group == nil && !holds.isWaiting)
    }

    @Test func onlyAWaitingMuteOrOverlapWaitsMuted() {
        var holds = started([3])
        #expect(!holds.waitsMuted)
        _ = holds.apply(report([], []))
        _ = holds.apply(report([3], [3]))
        #expect(holds.waitsMuted && holds.group?.mixed == false)
        _ = holds.apply(report([], []))
        #expect(!holds.waitsMuted)
        _ = holds.apply(report([0], [0]))
        #expect(holds.isWaiting && !holds.waitsMuted)
        _ = holds.apply(report([], []))
        _ = holds.apply(report([0, 3], [0, 3]))
        #expect(holds.waitsMuted && holds.group?.action == .silence)
        _ = holds.apply(report([], []))
        #expect(holds.waitsMuted)
    }

    @Test(arguments: [0, 3])
    func foreignKeyCancelsEverything(key: Int) {
        var holds = started([key, key + 1])
        let foreign = holds.apply(report([9], [key, key + 1, 9]))
        #expect(foreign == .cancelled && holds.group == nil)
        // A held foreign key also blocks a new hold.
        let blocked = holds.apply(report([key + 2], [key, key + 1, key + 2, 9]))
        #expect(blocked == .cancelled && holds.group == nil)
        let later = holds.apply(report([], [key, key + 1, key + 2]))
        #expect(later == .none && holds.group == nil)
    }

    @Test func devicesShareOneAction() {
        let other = HoldDevice(id: "other", connection: 1)
        var holds = started([0])
        _ = holds.apply(report([0], [0], from: other))
        #expect(holds.group?.sources.count == 2)
        // A snapshot tells nothing about the keys of the other device.
        let first = holds.apply(report([], []))
        #expect(first == .none && holds.group?.sources == [HoldSource(device: other, key: 0)])
        let opposite = holds.apply(report([3], [3]))
        #expect(opposite == .replaced && holds.group?.action == .silence)
        holds.start()
        let inert = holds.apply(report([], [], from: other))
        #expect(inert == .none)
        let last = holds.apply(report([], []))
        #expect(last == .released)
    }

    // The other device pressed first, but its report arrives last.
    @Test(arguments: [(0, 3), (3, 0)])
    func theLaterKeyDownWinsNotTheLaterReport(newer: Int, older: Int) {
        var holds = DiscordHolds()
        _ = holds.apply(report([newer], [newer], time: 5))
        holds.start()
        let late = holds.apply(report([older], [older], time: 4, from: .mk2Shared(1)))
        #expect(late == .none && !holds.isWaiting && keys(holds) == [newer] && holds.group?.mixed == true)
        let end = holds.apply(report([], [], time: 6))
        #expect(end == .released && holds.group == nil)
        let inert = holds.apply(report([], [], time: 7, from: .mk2Shared(1)))
        #expect(inert == .none && holds.group == nil)
    }

    @Test func aLostDeviceIsNoRelease() {
        let other = HoldDevice(id: "other", connection: 1)
        var holds = started([3])
        _ = holds.apply(report([3], [3], from: other))
        let one = holds.lose(other)
        #expect(one == .none && holds.group?.sources.count == 1)
        let both = holds.lose(.mk2(1))
        #expect(both == .cancelled && holds.group == nil)
        _ = holds.apply(report([3], [3], from: .mk2(1)))
        #expect(holds.group == nil)
        _ = holds.apply(report([3], [3], from: .mk2(2)))
        #expect(holds.group != nil)
    }

    @Test func allDecksShareOneAction() {
        let decks: [HoldDevice] = [.mk2(1), .mk2Shared(1), .d200(0, 1), .d200(1, 1)]
        var holds = started([0], from: decks[0])
        for deck in decks.dropFirst() {
            let joined = holds.apply(report([0], [0], from: deck))
            #expect(joined == .none)
        }
        #expect(holds.devices == Set(decks.map(\.id)))
        for deck in decks {
            let up = holds.apply(report([], [], from: deck))
            #expect(up == (deck == decks.last ? .released : .none))
        }
    }

    @Test func foreignKeyEndsOnlyItsOwnDeck() {
        var holds = started([0])
        _ = holds.apply(report([0], [0], from: .d200(0, 1)))
        let foreign = holds.apply(report([9], [0, 9], from: .d200(0, 1)))
        #expect(foreign == .none && holds.devices == ["mk2"])
        // Not even a deck that holds nothing can end it.
        let other = holds.apply(report([9], [9], from: .d200(1, 1)))
        #expect(other == .none && holds.devices == ["mk2"])
    }

    // The same key index can mean the opposite on a deck with another profile.
    @Test(arguments: [(0, DiscordAction.silence), (3, .talk)])
    func oppositeOnAnotherProfileEndsMuted(key: Int, other: DiscordAction) {
        var holds = DiscordHolds()
        var pressed = report([key], [key], from: .d200(0, 1))
        pressed.overlapping = [other]
        _ = holds.apply(pressed)
        #expect(holds.group?.mixed == true && keys(holds) == [key])

        var same = DiscordHolds()
        pressed.overlapping = [key < 3 ? .talk : .silence]
        _ = same.apply(pressed)
        #expect(same.group?.mixed == false)
    }

    @Test func aCancelledDeckMayPressAgain() {
        var holds = started([0], from: .d200(0, 1))
        _ = holds.apply(report([0], [0], from: .d200(1, 1)))
        holds.cancel(["d200.0"])
        #expect(holds.devices == ["d200.1"])
        _ = holds.apply(report([1], [1], from: .d200(0, 1)))
        #expect(holds.devices == ["d200.0", "d200.1"])
    }

    @Test func connectionsAreNotMixedUp() {
        var holds = started([0], from: .mk2(2))
        let late = holds.apply(report([3], [3], from: .mk2(1)))
        #expect(late == .none && keys(holds) == [0] && holds.group?.action == .talk)
        let reconnected = holds.apply(report([], [], from: .mk2(3)))
        #expect(reconnected == .cancelled && holds.group == nil)
    }
}
