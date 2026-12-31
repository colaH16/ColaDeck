import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Key 0 and 13 tap, 1 opens a folder, 2 has a long action on release, 3 one while held, 4 records with OBS.
/// Key 5 is blank. Key 14 taps, too, but has no place on a D200.
@MainActor
private final class Deck {
    var now: TimeInterval = 100
    var token = 1
    var isReady = true
    var board: Board
    let folder: UUID
    private(set) var screen = DeviceScreen()
    private(set) var runs: [String] = []
    private(set) var navigated: [UUID?] = []
    private(set) var questions: [(key: Int, answer: @MainActor (Bool) -> Void)] = []
    private(set) var forwarded: [D200KeyRouter.Report] = []
    private(set) var interrupts = 0
    private(set) var cancels = 0
    private(set) var settled = 0
    private(set) var launches = 0
    /// What the host answers to a launch.
    var launchConsumes = false
    /// The key of a list that is running.
    var listKey: Int?
    private(set) var router: D200KeyRouter!

    init() throws {
        var board = Board(first: [])
        let folder = try board.createFolder(name: "Folder"), page = board.normalStart
        func light(_ name: String) -> KeyAction { .ha(HABinding(serverID: UUID(), entityID: "light.\(name)")) }
        func key(_ action: KeyAction, long: KeyAction? = nil, cancels: Bool? = nil) -> Entry {
            var entry = Entry(tile: Tile(title: "Test", symbol: "star", colorIndex: 0))
            entry.action = action
            entry.longAction = long
            entry.cancelOverride = cancels
            return entry
        }
        for index in [0, 13, 14] { try board.set(key(light("tap")), at: index, on: page) }
        try board.set(key(.folder(folder)), at: 1, on: page)
        try board.set(key(light("tap"), long: light("long"), cancels: true), at: 2, on: page)
        try board.set(key(light("tap"), long: light("long"), cancels: false), at: 3, on: page)
        try board.set(key(.obs(.record)), at: 4, on: page)
        self.board = board
        self.folder = folder
        screen.transition(to: .unlocked, board: board)
        router = D200KeyRouter(host: makeHost())
    }

    private func makeHost() -> D200KeyRouter.Host {
        D200KeyRouter.Host(
            scene: { [weak self] in
                guard let self, isReady else { return nil }
                return D200KeyRouter.Scene(screen: screen, board: board, token: token)
            },
            confirm: { [weak self] key, _, answer in self?.questions.append((key, answer)) },
            stopList: { [weak self] key in
                guard let self, listKey == key else { return false }
                listKey = nil
                return true
            },
            shortcuts: { _, _ in HAKeys.Shortcuts() },
            lists: { _, _ in HAKeys.Multis() },
            isBusy: { false },
            launch: { [weak self] _, _ in
                guard let self else { return false }
                launches += 1
                return launchConsumes
            },
            services: { [weak self] report, _ in self?.forwarded.append(report) },
            outputs: { _, _ in OBSKeys.Targets() },
            homeGeneration: { 1 },
            navigate: { [weak self] next in self?.navigated.append(next.page) },
            run: { [weak self] press, longPress, _ in self?.runs.append("\(press.key) \(longPress ? "long" : "tap")") },
            interrupt: { [weak self] in self?.interrupts += 1 },
            cancel: { [weak self] in self?.cancels += 1 },
            settled: { [weak self] in self?.settled += 1 },
            now: { [weak self] in self?.now ?? .infinity },
            // The clock moves only when the test moves it.
            pause: { _ in try await Task.sleep(for: .milliseconds(1)) }
        )
    }

    func down(_ key: Int, others: Set<Int> = []) {
        router.receive(key, down: true, held: others.union([key]), at: now)
    }
    func up(_ key: Int, others: Set<Int> = []) { router.receive(key, down: false, held: others, at: now) }

    func long(_ key: Int) throws -> TimeInterval {
        let entry = try #require(screen.entries[key])
        return PressTiming.custom(entry, common: board.usesCommonTiming, settings: board.timing).long
    }

    /// Presses key 3 and waits until the router asks whether it is still held.
    func holdUntilAsked() async throws {
        let count = questions.count
        down(3)
        now += try long(3) + 0.01
        let deadline = ContinuousClock.now + .seconds(5)
        while questions.count == count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(questions.count == count + 1 && questions.last?.key == 3)
    }
}

// The keys of a D200 without a device, an MK.2 or a service.
@MainActor
struct D200KeyRouterTests {
    @Test func aTapRunsOnceOnKeyDown() throws {
        let deck = try Deck()
        deck.down(0)
        deck.up(0)
        deck.down(0)
        #expect(deck.runs == ["0 tap", "0 tap"])
    }

    @Test func onlyKeysOfTheDeckCount() throws {
        let deck = try Deck()
        deck.down(13)
        deck.up(13)
        deck.down(14)
        deck.down(-1)
        #expect(deck.runs == ["13 tap"] && deck.forwarded.allSatisfy { !$0.physical.contains(14) })
    }

    @Test func aFolderOpensOnKeyDownButNotInAChord() throws {
        let deck = try Deck()
        deck.down(5)
        deck.down(1, others: [5])
        #expect(deck.navigated.isEmpty)
        deck.up(1, others: [5])
        deck.up(5)
        deck.down(1)
        #expect(deck.navigated == [deck.folder] && deck.runs.isEmpty)
    }

    @Test func aLongPressIsDecidedOnRelease() throws {
        let deck = try Deck(), long = try deck.long(2)
        defer { deck.router.cancel() }
        deck.down(2)
        #expect(deck.router.isTiming && deck.runs.isEmpty)
        deck.now += long / 2
        deck.up(2)
        deck.down(2)
        deck.now += long + 0.01
        deck.up(2)
        #expect(deck.runs == ["2 tap", "2 long"] && !deck.router.isTiming && deck.settled == 2)
    }

    @Test func anotherKeyGivesALongPressUp() throws {
        let deck = try Deck(), long = try deck.long(2)
        deck.down(2)
        deck.down(0, others: [2])
        deck.now += long + 0.01
        deck.up(0, others: [2])
        deck.up(2)
        #expect(deck.runs.isEmpty && !deck.router.isTiming)
    }

    @Test func aHeldActionNeedsAConfirmation() async throws {
        let deck = try Deck()
        defer { deck.router.cancel() }
        try await deck.holdUntilAsked()
        #expect(deck.runs.isEmpty)
        deck.questions[0].answer(true)
        // Answered twice, and released afterwards.
        deck.questions[0].answer(true)
        deck.up(3)
        #expect(deck.runs == ["3 long"])
    }

    @Test func withoutAConfirmationTheReleaseDecides() async throws {
        let deck = try Deck()
        defer { deck.router.cancel() }
        try await deck.holdUntilAsked()
        deck.questions[0].answer(false)
        #expect(deck.runs.isEmpty)
        deck.up(3)
        deck.questions[0].answer(true)
        #expect(deck.runs == ["3 long"])
    }

    @Test(arguments: ["interrupt", "cancel", "token", "locked", "late"])
    func aConfirmationNeverOutlivesItsPress(reason: String) async throws {
        let deck = try Deck()
        defer { deck.router.cancel() }
        try await deck.holdUntilAsked()
        switch reason {
        case "interrupt": deck.router.interrupt()
        case "cancel": deck.router.cancel()
        case "token": deck.token += 1
        case "locked": deck.isReady = false
        default: deck.now += PressTiming.maxTimerDelay
        }
        deck.questions[0].answer(true)
        #expect(deck.runs.isEmpty)
    }

    @Test func aReleaseAfterANewPageDoesNothing() throws {
        let deck = try Deck(), long = try deck.long(2)
        deck.down(2)
        deck.token += 1
        deck.now += long + 0.01
        deck.up(2)
        #expect(deck.runs.isEmpty && !deck.router.isTiming && deck.router.held.isEmpty)
        #expect(deck.interrupts == 1 && deck.cancels == 0)
        deck.down(0)
        #expect(deck.runs == ["0 tap"])
    }

    @Test func nothingRunsWhileTheDeviceMayNotAct() throws {
        let deck = try Deck()
        deck.isReady = false
        for key in [0, 1, 2] { deck.down(key) }
        #expect(deck.runs.isEmpty && deck.navigated.isEmpty && deck.forwarded.isEmpty && deck.router.held.isEmpty)
        // The key-down from before does not count afterwards.
        deck.isReady = true
        deck.up(2)
        #expect(deck.runs.isEmpty)
    }

    @Test func anOldReportEndsEverything() throws {
        let deck = try Deck()
        deck.router.receive(0, down: true, held: [0], at: deck.now - 0.6)
        #expect(deck.runs.isEmpty && deck.cancels == 1 && deck.router.held.isEmpty)
    }

    @Test func theKeyOfARunningListOnlyStopsIt() throws {
        let deck = try Deck()
        deck.listKey = 0
        deck.down(0)
        #expect(deck.listKey == nil && deck.runs.isEmpty)
        deck.up(0)
        deck.down(0)
        #expect(deck.runs == ["0 tap"])
    }

    @Test(arguments: [false, true])
    func aSinglePressTriesToLaunchOnce(consumes: Bool) throws {
        let deck = try Deck()
        deck.launchConsumes = consumes
        deck.down(4)
        #expect(deck.launches == 1)
        // Repeated without a release.
        deck.down(4)
        deck.up(4)
        #expect(deck.launches == 1)
        deck.down(4)
        deck.up(4)
        #expect(deck.launches == 2)
    }

    @Test func overlappingKeysNeverLaunch() throws {
        let deck = try Deck()
        deck.down(5)
        deck.down(4, others: [5])
        deck.up(5, others: [4])
        deck.up(4)
        #expect(deck.launches == 0 && deck.router.held.isEmpty)
        // The next press on its own counts again.
        deck.down(4)
        deck.up(4)
        #expect(deck.launches == 1)
    }

    @Test func theKeyOfARunningListDoesNotLaunch() throws {
        let deck = try Deck()
        deck.listKey = 4
        deck.down(4)
        deck.up(4)
        #expect(deck.listKey == nil && deck.launches == 0)
    }

    /// Seconds between the report and now. A negative age lies in the future.
    @Test(arguments: [(-0.1, 0), (0, 1), (0.4, 1), (0.6, 0), (.nan, 0)] as [(TimeInterval, Int)])
    func onlyARecentPressLaunches(age: TimeInterval, launches: Int) throws {
        let deck = try Deck()
        deck.router.receive(4, down: true, held: [4], at: deck.now - age)
        #expect(deck.launches == launches)
    }

    @Test func twoDevicesDoNotDisturbEachOther() throws {
        let first = try Deck(), second = try Deck(), long = try second.long(2)
        first.down(2)
        second.down(2)
        first.router.cancel()
        second.now += long + 0.01
        second.up(2)
        #expect(first.runs.isEmpty && second.runs == ["2 long"] && second.cancels == 0)
    }
}
