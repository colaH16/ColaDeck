import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Synthetic accounts and clients only. No profile, CLI, network, keychain, USB device or login session.

private struct NoVault: OBSCredentialStore {
    func read() async throws -> OBSLogin { throw OBSVaultError.notFound }
    func save(_ login: OBSLogin) async throws {}
    func remove() async throws {}
}

@MainActor private final class DeadSocket: HASocket {
    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) {}
    func send(_ text: String) {}
    func cancel() {}
}

private func reading(_ target: QuotaTarget, _ primary: String) -> QuotaPresentation {
    QuotaPresentation(account: target.rawValue, primary: primary, countdown: "3시간", secondary: nil, note: nil,
                      detail: "합성 값")
}

/// Draws faces from disconnected clients and records which accounts were read.
@MainActor private final class Rig {
    var primary = "5h 80%"
    private(set) var reads: [QuotaTarget] = []
    private let home = HomeAssistant(makeSocket: { _ in DeadSocket() }, console: { .unlocked }, now: { 1_000 },
                                     automaticTimer: false)
    private let discord = DiscordClient(session: { .unlocked }, open: { throw DiscordSocketError.closed },
                                        load: { throw DiscordAuthError.storage })
    private let obs = OBSClient(vault: NoVault(), session: { .unlocked })

    func faces(_ screen: DeviceScreen, _ board: Board) -> [DeviceFace?] {
        let services = ServiceReader(discord: discord, obs: obs, quota: { target, _ in
            self.reads.append(target)
            return reading(target, self.primary)
        })
        return screen.entries.enumerated().map { index, entry in
            entry.map {
                DeviceFace($0, at: index, screen: screen, board: board, home: home,
                           now: Date(timeIntervalSince1970: 1_700_000_000), services: services)
            }
        }
    }
}

/// Holds the follower's timer until the test lets it go on.
@MainActor private final class Gate {
    var session = ConsoleSession.unlocked
    private(set) var pauses = 0
    private(set) var scopes: [QuotaFollower.Scope?] = []
    private var waiting: CheckedContinuation<Void, Never>?

    func makeFollower() -> QuotaFollower {
        let follower = QuotaFollower(console: { self.session }, pause: { _ in
            await withCheckedContinuation { continuation in
                self.pauses += 1
                self.waiting = continuation
            }
        })
        follower.onChange = { self.scopes.append($0) }
        return follower
    }

    func open() {
        waiting?.resume()
        waiting = nil
    }

    func waitForPause(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while pauses < count {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private let tile = Tile(title: "사용량", symbol: "gauge", colorIndex: 5)

private func key(_ action: KeyAction? = nil, long: KeyAction? = nil, shows service: ServiceDisplay? = nil,
                 visible: Bool = true, locked: Bool? = nil) -> Entry {
    var entry = Entry(tile: tile, visible: visible)
    entry.action = action
    entry.longAction = long
    entry.serviceDisplay = service
    entry.serviceLocked = locked
    return entry
}

private func refresh(_ target: QuotaTarget, locked: Bool = false) -> KeyAction {
    .quota(QuotaBinding(target, allowLocked: locked))
}

private func makeBoard(_ entries: Entry...) throws -> Board {
    var board = Board(first: [])
    for (index, entry) in entries.enumerated() { try board.set(entry, at: index, on: board.normalStart) }
    if board.lockableKeyCount(board.normalStart) > 0 { try board.setPageLocked(board.normalStart, enabled: true) }
    return board
}

private func makeScreen(_ session: ConsoleSession, _ board: Board) -> DeviceScreen {
    var screen = DeviceScreen()
    screen.transition(to: session, board: board)
    return screen
}

private func press(_ index: Int, _ entry: Entry) -> HAKeys.Press {
    HAKeys.Press(key: index, entry: entry, started: 10, timing: .common, generation: 0, outputs: OBSKeys.Targets())
}

private func binding(_ index: Int, _ session: ConsoleSession, _ board: Board, long: Bool = false,
                     console: ConsoleSession? = nil) throws -> QuotaBinding? {
    let screen = makeScreen(session, board)
    let entry = try #require(board.slots(board.normalStart)[index])
    return screen.quotaBinding(for: press(index, entry), longPress: long, console: console ?? session, board: board)
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct QuotaRuntimeTests {
    // MARK: Gestures

    private func input(_ keys: inout HAKeys, _ down: Set<Int>, held: Set<Int>, _ entries: [Entry?],
                       at time: TimeInterval) -> HAKeys.Outcome {
        keys.input(down: down, held: held, physical: held, entries: entries, commonTiming: true,
                   settings: LongPressSettings(recognition: 70, cancellation: 200), generation: 0,
                   outputs: OBSKeys.Targets(), now: time)
    }

    @Test func tapRunsOnceAndChordsDoNothing() {
        let entries: [Entry?] = [key(refresh(.codex)), key(refresh(.all))]
        var keys = HAKeys()
        guard case .run(let press, longPress: false) = input(&keys, [0], held: [0], entries, at: 10) else {
            Issue.record("A tap must run on key-down")
            return
        }
        #expect(press.action(longPress: false) == refresh(.codex))
        #expect(input(&keys, [], held: [0], entries, at: 11) == .none)
        #expect(input(&keys, [], held: [], entries, at: 12) == .none)
        #expect(input(&keys, [0, 1], held: [0, 1], entries, at: 13) == .none)
        #expect(input(&keys, [1], held: [0, 1], entries, at: 14) == .none)
    }

    @Test func longPressRunsOnlyTheChosenAction() {
        let entries: [Entry?] = [key(.nextPage, long: refresh(.all))]
        for (end, action) in [(10.2, KeyAction.nextPage), (11.0, refresh(.all))] {
            var keys = HAKeys()
            #expect(input(&keys, [0], held: [0], entries, at: 10) == .none)
            guard case .run(let press, let longPress) = input(&keys, [], held: [], entries, at: end) else {
                Issue.record("The release must decide")
                continue
            }
            #expect(press.action(longPress: longPress) == action)
        }
    }

    // MARK: Permission to refresh

    @Test func unlockedKeysRefreshAnyAccount() throws {
        let board = try makeBoard(key(refresh(.codex), visible: false), key(.nextPage, long: refresh(.all)))
        #expect(try binding(0, .unlocked, board) == QuotaBinding(.codex))
        #expect(try binding(1, .unlocked, board, long: true) == QuotaBinding(.all))
        #expect(try binding(1, .unlocked, board) == nil)
    }

    @Test func lockedRefreshNeedsPermissionAndAShownAccount() throws {
        let shown = key(shows: .claudeMax, locked: true)
        let board = try makeBoard(shown, key(refresh(.claudeMax, locked: true)), key(refresh(.all, locked: true)),
                                  key(refresh(.codex, locked: true)), key(refresh(.claudeMax)),
                                  key(refresh(.claudeMax), visible: false))
        #expect(try binding(1, .locked, board)?.target == .claudeMax)
        #expect(try binding(2, .locked, board)?.target == .all)
        // Codex is shown nowhere on the lock screen, the others lack their own permission.
        for index in 3...5 { #expect(try binding(index, .locked, board) == nil, "Key \(index)") }

        // An action never makes its account visible, so there is nothing to refresh.
        let hidden = try makeBoard(key(refresh(.claudeMax, locked: true)), key(refresh(.all, locked: true)))
        for index in 0...1 { #expect(try binding(index, .locked, hidden) == nil) }
    }

    @Test func lockedRefreshReachesOnlyPagesTheLockScreenLeadsTo() throws {
        var board = try makeBoard(key(refresh(.codex, locked: true)), key(refresh(.all, locked: true)))
        let other = try board.addPage()
        try board.set(key(shows: .codex, locked: true), at: 0, on: other)
        try board.setPageLocked(other, enabled: true)
        for index in 0...1 { #expect(try binding(index, .locked, board) == nil) }
        #expect(try binding(0, .unlocked, board) != nil)

        try board.set(key(.nextPage), at: 2, on: board.normalStart)
        for index in 0...1 { #expect(try binding(index, .locked, board) != nil) }
    }

    @Test func onlyACurrentPermittedPressIsRefused() throws {
        func refuses(_ session: ConsoleSession, _ entry: Entry, on board: Board, long: Bool = false,
                     console: ConsoleSession? = nil) -> Bool {
            makeScreen(session, board).refusesQuota(for: press(0, entry), longPress: long,
                                                    console: console ?? session, board: board)
        }
        for target in [QuotaTarget.codex, .all] {
            let tap = key(refresh(target, locked: true)), long = key(.nextPage, long: refresh(target, locked: true))
            let board = try makeBoard(tap), changed = try makeBoard(long)
            #expect(refuses(.locked, tap, on: board))
            #expect(refuses(.locked, long, on: changed, long: true))
            #expect(!refuses(.locked, long, on: changed))

            // Allowed, or not permitted by the key itself.
            #expect(!refuses(.unlocked, tap, on: board))
            let shown = try makeBoard(tap, key(shows: .codex, locked: true))
            #expect(!refuses(.locked, tap, on: shown))
            for entry in [key(refresh(target)), key(refresh(target), visible: false)] {
                let blocked = try makeBoard(entry)
                #expect(!refuses(.locked, entry, on: blocked))
            }

            // The session or the key is no longer that of the press.
            #expect(!refuses(.locked, tap, on: board, console: .unlocked))
            #expect(!refuses(.unlocked, tap, on: board, console: .locked))
            #expect(!refuses(.unknown, tap, on: board))
            #expect(!refuses(.locked, tap, on: changed))
            // Saved, but the screen has not been refreshed yet.
            #expect(!makeScreen(.locked, board).refusesQuota(for: press(0, tap), longPress: false, console: .locked,
                                                             board: changed))
        }
    }

    @Test func refusalMarksOnlyItsOwnPress() {
        var feedback = PressFeedback()
        feedback.press([0], at: 10)
        feedback.mark(.cancelled, key: 0, started: 10, now: 10.1)
        #expect(feedback.presses.map(\.phase) == [.cancelled])
        feedback.press([0], at: 11)
        feedback.mark(.cancelled, key: 0, started: 10, now: 11.1)
        #expect(feedback.presses.map(\.phase) == [.pressed])
    }

    @Test func changedSessionOrKeyDropsTheRefresh() throws {
        var board = try makeBoard(key(refresh(.codex, locked: true), shows: .codex, locked: true))
        #expect(try binding(0, .unlocked, board, console: .locked) == nil)
        #expect(try binding(0, .locked, board, console: .unlocked) == nil)
        #expect(try binding(0, .unlocked, board, console: .unknown) == nil)
        #expect(try binding(0, .unknown, board) == nil)

        let screen = makeScreen(.unlocked, board)
        let old = press(0, try #require(screen.entries[0]))
        #expect(screen.quotaBinding(for: old, longPress: false, console: .unlocked, board: board) != nil)
        // Saved, but the screen has not been refreshed yet.
        try board.set(key(refresh(.all)), at: 0, on: board.normalStart)
        #expect(screen.quotaBinding(for: old, longPress: false, console: .unlocked, board: board) == nil)
        #expect(makeScreen(.unlocked, board).quotaBinding(for: old, longPress: false, console: .unlocked,
                                                          board: board) == nil)
    }

    // MARK: Faces

    @Test func unlockedKeyFollowsItsActionUnlessChosenOtherwise() throws {
        let rig = Rig()
        let board = try makeBoard(key(refresh(.claudePro)), key(refresh(.claudePro), shows: .codex),
                                  key(refresh(.claudePro), shows: .fixed), key(refresh(.all)), key(shows: .claudeMax),
                                  key(.nextPage))
        let faces = rig.faces(makeScreen(.unlocked, board), board)
        #expect(faces.prefix(6).map { $0?.quota?.account } == ["claudePro", "codex", nil, nil, "claudeMax", nil])
        #expect(faces.prefix(6).allSatisfy { $0?.tile == tile && $0?.state == nil })
        #expect(rig.reads == [.claudePro, .codex, .claudeMax])
    }

    @Test func lockedUsageNeedsAChosenDisplayWithPermission() throws {
        let rig = Rig()
        let board = try makeBoard(key(refresh(.claudeMax, locked: true)), key(shows: .claudePro),
                                  key(refresh(.claudeMax, locked: true), shows: .claudeMax),
                                  key(refresh(.codex), shows: .codex, locked: true))
        let screen = makeScreen(.locked, board)
        let before = rig.faces(screen, board)
        #expect(before.prefix(4).map { $0?.quota?.account } == [nil, nil, nil, "codex"])
        // Hidden accounts are not even read, and their changes leave no trace.
        #expect(rig.reads == [.codex])
        rig.primary = "5h 10%"
        let after = rig.faces(screen, board)
        #expect(Array(before.prefix(3)) == Array(after.prefix(3)) && before[3] != after[3])

        // Whether a key may refresh shows only in its icon.
        #expect(before[2]?.tile.symbol == tile.symbol)
        let blocked = try makeBoard(key(refresh(.codex)))
        #expect(rig.faces(makeScreen(.locked, blocked), blocked)[0]?.tile.symbol == "lock.fill")
        #expect(makeScreen(.unknown, board).quotaTarget(at: 3, board: board) == nil)
    }

    @Test func usageInAFolderNeedsThePermittedRoute() throws {
        var board = Board(first: [])
        let folder = try board.createFolder(name: "사용량")
        let item = key(refresh(.codex, locked: true), shows: .codex, locked: true)
        try board.set(item, at: 3, on: folder)
        try board.set(key(.folder(folder)), at: 0, on: board.normalStart)
        try board.setPageLocked(board.normalStart, enabled: true)
        var screen = makeScreen(.locked, board)
        let opened = screen.open(0, longPress: false, board: board)
        #expect(opened && screen.quotaTarget(at: 3, board: board) == .codex)
        #expect(screen.quotaBinding(for: press(3, item), longPress: false, console: .locked, board: board) != nil)

        try board.set(key(.folder(folder), visible: false), at: 0, on: board.normalStart)
        #expect(screen.quotaTarget(at: 3, board: board) == nil)
        #expect(screen.quotaBinding(for: press(3, item), longPress: false, console: .locked, board: board) == nil)
    }

    @Test func warningOfTheControlTakesTheKey() throws {
        let rig = Rig()
        let board = try makeBoard(key(.obs(.record), shows: .codex), key(.nextPage, long: .obs(.record), shows: .codex))
        for face in rig.faces(makeScreen(.unlocked, board), board).prefix(2) {
            #expect(face?.state == "미연결" && face?.tile.title == "녹화")
            #expect(face?.quota == nil)
        }
        #expect(rig.reads.isEmpty)
    }

    @Test func newUsageNeverTouchesTheInput() throws {
        let rig = Rig()
        let board = try makeBoard(key(refresh(.claudeMax)), key(.nextPage, long: refresh(.all), shows: .codex))
        let screen = makeScreen(.unlocked, board)
        let old = rig.faces(screen, board)
        rig.primary = "5h 79%"
        let new = rig.faces(screen, board)
        #expect(old != new)
        for holding in [false, true] {
            let plan = RepaintPlan(from: old, to: new, onlyIfChanged: true, holding: holding, deferred: false,
                                   screen: screen)
            #expect(plan.keepsInput && plan.valuesOnly && !plan.isDeferred)
        }
    }

    // MARK: Following the saved board

    @Test func savedAccountsAreFollowedWithoutADevice() throws {
        let gate = Gate(), follower = gate.makeFollower()
        defer { follower.follow(nil); gate.open() }
        let both = try makeBoard(key(shows: .claudeMax, locked: true), key(refresh(.codex)))
        follower.follow(both)
        follower.follow(both)
        follower.check()
        let open = QuotaFollower.Scope(accounts: [.claudeMax, .codex], session: .unlocked)
        #expect(gate.scopes == [open])

        // Manual refreshes need the session even if no key shows an account.
        follower.follow(try makeBoard(key(refresh(.all))))
        #expect(gate.scopes.last == QuotaFollower.Scope(accounts: [], session: .unlocked))
        // A board that failed to load.
        follower.follow(nil)
        #expect(gate.scopes.count == 3 && gate.scopes[2] == nil)
        #expect(follower.check() == nil)
    }

    @Test func pollingNoticesTheLock() async throws {
        let gate = Gate(), follower = gate.makeFollower()
        defer { follower.follow(nil); gate.open() }
        follower.follow(try makeBoard(key(shows: .claudeMax, locked: true), key(shows: .codex)))
        try await gate.waitForPause(1)
        gate.session = .locked
        gate.open()
        try await gate.waitForPause(2)
        #expect(gate.scopes.last == QuotaFollower.Scope(accounts: [.claudeMax], session: .locked))
        gate.session = .unknown
        gate.open()
        try await gate.waitForPause(3)
        #expect(gate.scopes.count == 3 && gate.scopes[2] == nil)
        // Polling goes on, so the end of the unknown state is noticed, too.
        gate.session = .unlocked
        gate.open()
        try await gate.waitForPause(4)
        #expect(gate.scopes.last == QuotaFollower.Scope(accounts: [.claudeMax, .codex], session: .unlocked))
    }

    @Test func boardsWithoutUsageAreCheckedOnlyOnDemand() throws {
        for board in [Board(first: []), try makeBoard(key(refresh(.all, locked: true)))] {
            let gate = Gate(), follower = gate.makeFollower()
            defer { follower.follow(nil); gate.open() }
            follower.follow(board)
            #expect(!follower.isPolling)
            // A manual refresh or a USB session event still reads the session at once.
            for session in [ConsoleSession.locked, .unlocked] {
                gate.session = session
                let expected = QuotaFollower.Scope(accounts: [], session: session)
                #expect(follower.check() == expected && gate.scopes.last == expected)
            }
            gate.session = .unknown
            #expect(follower.check() == nil)
            follower.sleep(true)
            follower.sleep(false)
            #expect(!follower.isPolling)
        }
    }

    @Test func pollingLastsAsLongAsAnyKeyShowsUsage() async throws {
        let gate = Gate(), follower = gate.makeFollower()
        defer { follower.follow(nil); gate.open() }
        let manual = try makeBoard(key(refresh(.all)))
        // Shown only once unlocked, so the unlock must be noticed.
        let shown = try makeBoard(key(shows: .codex))
        gate.session = .locked
        follower.follow(shown)
        #expect(follower.isPolling && gate.scopes.last == QuotaFollower.Scope(accounts: [], session: .locked))
        try await gate.waitForPause(1)
        gate.session = .unlocked
        gate.open()
        try await gate.waitForPause(2)
        #expect(gate.scopes.last == QuotaFollower.Scope(accounts: [.codex], session: .unlocked))

        follower.follow(manual)
        #expect(!follower.isPolling)
        #expect(gate.scopes.last == QuotaFollower.Scope(accounts: [], session: .unlocked))
        gate.open()

        follower.follow(shown)
        #expect(follower.isPolling)
        try await gate.waitForPause(3)
        #expect(gate.scopes.last == QuotaFollower.Scope(accounts: [.codex], session: .unlocked))
    }

    @Test func sleepStopsUntilTheWake() throws {
        let gate = Gate(), follower = gate.makeFollower()
        defer { follower.follow(nil); gate.open() }
        follower.follow(try makeBoard(key(shows: .codex, locked: true)))
        follower.sleep(true)
        #expect(gate.scopes.count == 2 && gate.scopes[1] == nil)
        #expect(follower.check() == nil)
        gate.session = .locked
        follower.sleep(false)
        #expect(gate.scopes.last == QuotaFollower.Scope(accounts: [.codex], session: .locked))
    }

    @Test func aD200AddsLockedAccountsOnlyIfItShowsTheLockScreen() throws {
        let gate = Gate(), follower = gate.makeFollower()
        defer { follower.follow(nil); gate.open() }
        let board = try makeBoard(key(shows: .codex, locked: true), key(shows: .claudeMax))
        gate.session = .locked
        follower.follow(nil, d200: board)
        #expect(gate.scopes.last == QuotaFollower.Scope(accounts: [], session: .locked))
        follower.follow(nil, d200: board, d200ShowsLocked: true)
        #expect(gate.scopes.last == QuotaFollower.Scope(accounts: [.codex], session: .locked))
    }
}
