import Combine
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Synthetic key reports, boards and peers only. Nothing here opens an app, sends a key or connects.

private let tile = Tile(title: "장면", symbol: "star", colorIndex: 1)

private func key(_ tap: KeyAction?, long: KeyAction? = nil) -> Entry {
    var entry = Entry(tile: tile, visible: true)
    entry.action = tap
    entry.longAction = long
    return entry
}

private func list(_ name: String, endingIn last: MultiCommand = .delay(2)) -> MultiAction {
    MultiAction(name: name, steps: [MultiStep(command: .delay(1)), MultiStep(command: last)])
}

/// A list as if taken at key-down. The focus watches nothing, and the `MultiLocal` is never asked to run.
@MainActor private func taken(_ list: MultiAction) -> HAKeys.Multi {
    let focus = ShortcutFocus(center: NotificationCenter(), clock: { 0 }, front: { nil }, identify: { _ in nil })
    return HAKeys.Multi(list: list, local: MultiLocal(focus: focus), captured: MultiCapture())
}

/// Two root pages and a folder. Key 2 of the first page runs `list`, and key 14 goes to the second page.
/// Only the first page is open while locked.
private struct Scene {
    var board = Board(first: [])
    let first: UUID
    let second: UUID
    let folder: UUID

    init() throws {
        first = board.normalStart
        second = try board.addPage()
        folder = try board.createFolder(name: "작업")
        try board.set(key(.nextPage), at: 14, on: first)
        try board.setPageLocked(first, enabled: true)
    }

    mutating func bind(_ list: MultiAction, long: Bool = false) throws {
        try board.saveMulti(list)
        try board.set(long ? key(nil, long: .multi(list.id)) : key(.multi(list.id)), at: 2, on: first)
    }

    func screen(_ session: ConsoleSession = .unlocked) -> DeviceScreen {
        var live = DeviceScreen()
        live.transition(to: session, board: board)
        return live
    }
}

@MainActor struct MultiControllerTests {
    // MARK: Decision

    private func input(_ keys: inout HAKeys, _ entry: Entry, down: Set<Int>, physical: Set<Int>? = nil,
                       multis: HAKeys.Multis = HAKeys.Multis(), at time: TimeInterval) -> HAKeys.Outcome {
        keys.input(down: down, held: down, physical: physical ?? down, entries: [entry, nil], commonTiming: true,
                   settings: LongPressSettings(recognition: 70, cancellation: 200), generation: 1,
                   outputs: OBSKeys.Targets(), multis: multis, now: time)
    }

    @Test func tapListRunsOnceOnDownAndNeverOnRelease() throws {
        let start = taken(list("하나"))
        let entry = key(.multi(start.list.id))
        var keys = HAKeys()
        let down = input(&keys, entry, down: [0], multis: HAKeys.Multis(tap: start), at: 10)
        guard case .run(let press, let longPress) = down else {
            Issue.record("The list did not start")
            return
        }
        #expect(!longPress && press.multis.list(longPress: false) == start)
        #expect(press.multis.list(longPress: true) == nil)
        let up = input(&keys, entry, down: [], at: 10.1)
        #expect(up == .none && keys.press == nil)

        let chord = input(&keys, entry, down: [0], physical: [0, 1], multis: HAKeys.Multis(tap: start), at: 11)
        #expect(chord == .none)
    }

    @Test func eachGestureKeepsTheListOfItsOwnKeyDown() {
        let tap = taken(list("짧게")), long = taken(list("길게"))
        let entry = key(.multi(tap.list.id), long: .multi(long.list.id))
        for (end, expected) in [(10.2, tap), (11.0, long)] {
            var keys = HAKeys()
            let down = input(&keys, entry, down: [0], multis: HAKeys.Multis(tap: tap, long: long), at: 10)
            #expect(down == .none && keys.press != nil)
            // What is found at the release does not count.
            let up = input(&keys, entry, down: [], multis: HAKeys.Multis(tap: taken(list("나중"))), at: end)
            guard case .run(let press, let longPress) = up else {
                Issue.record("Nothing was decided")
                continue
            }
            #expect(press.multis.list(longPress: longPress) == expected)
            #expect(press.action(longPress: longPress) == .multi(expected.list.id))
        }
        var keys = HAKeys()
        _ = input(&keys, entry, down: [0], multis: HAKeys.Multis(tap: tap, long: long), at: 10)
        let late = input(&keys, entry, down: [], at: 12)
        #expect(late == .cancelled(0))
    }

    @Test func capturesOfTwoKeyDownsAreNeverEqual() {
        let same = list("하나")
        let first = taken(same), second = taken(same)
        #expect(first == first && first != second)
    }

    // MARK: Capture

    @Test func listsAreTakenOnlyForOneUnlockedKey() throws {
        var scene = try Scene()
        let tap = list("짧게"), long = list("길게")
        try scene.board.saveMulti(tap)
        try scene.board.saveMulti(long)
        let both = key(.multi(tap.id), long: .multi(long.id))
        let entries: [Entry?] = [both, key(.nextPage), nil, key(.multi(UUID()))]
        let board = scene.board
        let mac = Probe()
        let keys = MultiKeys(console: { mac.readConsole() }, prepare: { mac.take($0, pressed: $1) })
        func find(_ down: Set<Int>, physical: Set<Int>? = nil, screen: ConsoleSession = .unlocked) -> HAKeys.Multis {
            keys.lists(down: down, physical: physical ?? down, entries: entries, screen: screen, board: board, pressed: 10)
        }

        let found = find([0])
        #expect(found.tap?.list == tap && found.long?.list == long)
        #expect(found.tap?.local !== found.long?.local)
        #expect(mac.names == ["짧게", "길게"] && mac.times == [10, 10] && mac.asked == 1)

        for other in [find([1]), find([2]), find([3]), find([9]), find([]), find([0, 1]), find([0], physical: [0, 1]),
                      find([0], screen: .locked), find([0], screen: .unknown)] {
            #expect(other == HAKeys.Multis())
        }
        // Not even the session is read for any of those.
        #expect(mac.asked == 1 && mac.names.count == 2)

        mac.console = .locked
        let behindLock = find([0])
        #expect(behindLock == HAKeys.Multis() && mac.names.count == 2)
    }

    // MARK: Navigation

    @Test func finalFolderKeepsItsRoute() throws {
        for longPress in [false, true] {
            var scene = try Scene()
            let end = MultiCommand.folder(scene.folder)
            try scene.bind(list("폴더", endingIn: end), long: longPress)
            try scene.board.set(key(.nextPage), at: 5, on: scene.folder)
            var live = scene.screen()

            // Only a finished run may go there.
            let pressed = live.press([2], board: scene.board)
            let opened = live.open(2, longPress: longPress, board: scene.board)
            #expect(!pressed && !opened && live.page == scene.first)

            let finished = live.finish(end, from: 2, longPress: longPress, board: scene.board)
            #expect(finished && live.page == scene.folder)
            #expect(live.path == [.init(page: scene.first, index: 2, longPress: longPress)])

            // Unrelated edits keep the route, and ordinary keys go on from it.
            try scene.board.set(key(nil), at: 9, on: scene.folder)
            live.refresh(scene.board)
            #expect(live.page == scene.folder)
            var onward = live
            let next = onward.press([5], board: scene.board)
            #expect(next && onward.page == scene.second && onward.path.isEmpty)

            let back = live.press([0], board: scene.board)
            #expect(back && live.page == scene.first && live.path.isEmpty)
        }
    }

    @Test func routeEndsWithItsListOrTheLock() throws {
        var scene = try Scene()
        let end = MultiCommand.folder(scene.folder)
        var shared = list("폴더", endingIn: end)
        try scene.bind(shared)
        var live = scene.screen()
        let finished = live.finish(end, from: 2, longPress: false, board: scene.board)
        #expect(finished)

        var locked = live
        locked.transition(to: .locked, board: scene.board)
        #expect(locked.page == scene.first && locked.path.isEmpty)

        // Neither a page that is off nor an unknown session shows anything.
        var closed = scene.board
        try closed.setPageLocked(scene.first, enabled: false)
        for (session, board) in [(ConsoleSession.locked, closed), (.unknown, scene.board)] {
            var dark = live
            dark.transition(to: session, board: board)
            #expect(dark.page == nil && dark.path.isEmpty)
            #expect(dark.entries.allSatisfy { $0 == nil })
        }

        shared.steps[1].command = .delay(3)
        try scene.board.saveMulti(shared)
        let back = live.press([0], board: scene.board)
        #expect(!back, "The key no longer leads here")
        live.refresh(scene.board)
        #expect(live.page == scene.first && live.path.isEmpty)
    }

    @Test func finalPageStartsANewRoute() throws {
        var scene = try Scene()
        let end = MultiCommand.page(scene.second)
        let paged = list("페이지", endingIn: end)
        try scene.board.saveMulti(paged)
        try scene.board.set(key(.multi(paged.id)), at: 4, on: scene.folder)
        try scene.board.set(key(.folder(scene.folder)), at: 1, on: scene.first)
        var live = scene.screen()
        let opened = live.press([1], board: scene.board)
        let finished = live.finish(end, from: 4, longPress: false, board: scene.board)
        #expect(opened && finished && live.page == scene.second && live.path.isEmpty)
    }

    @Test func onlyTheEndOfTheKeysOwnListMoves() throws {
        var scene = try Scene()
        let end = MultiCommand.folder(scene.folder)
        try scene.bind(list("폴더", endingIn: end))
        let refused: [(MultiCommand, Int, Bool)] = [
            (.page(scene.second), 2, false), (.folder(UUID()), 2, false), (.delay(1), 2, false),
            (end, 3, false), (end, 14, false), (end, 2, true), (end, 99, false)
        ]
        for (command, index, longPress) in refused {
            var live = scene.screen()
            let finished = live.finish(command, from: index, longPress: longPress, board: scene.board)
            #expect(!finished && live.page == scene.first && live.path.isEmpty)
        }
        for session in [ConsoleSession.locked, .unknown] {
            var live = scene.screen(session)
            let before = live.page
            #expect(before == (session == .locked ? scene.first : nil))
            let finished = live.finish(end, from: 2, longPress: false, board: scene.board)
            #expect(!finished && live.page == before)
        }
    }

    // MARK: Progress

    private func place(_ live: DeviceScreen, generation: UInt64 = 1) -> MultiProgress.Place {
        MultiProgress.Place(generation: generation, page: live.page, path: live.path)
    }

    @Test func secondPressIsSeenOnceEvenWithoutARelease() {
        var progress = MultiProgress()
        let reports: [(Set<Int>, Set<Int>)] = [([2], [2]), ([2], []), ([2, 5], [5]), ([5], []), ([2], [2]), ([], []), ([2], [2])]
        for (physical, expected) in reports {
            let down = progress.observe(physical)
            #expect(down == expected)
        }
        // Ending a run does not make a key that is still held look like a new press.
        progress.cancel()
        let held = progress.observe([2])
        #expect(held.isEmpty)
    }

    @Test func updatesBelongToTheLatestRunOnly() throws {
        let scene = try Scene()
        let live = scene.screen()
        var progress = MultiProgress()
        let old = progress.begin(list("하나"), key: 2, longPress: false, started: 10, at: place(live))
        let started = progress.update(old, status: "실행 중", step: "1/2")
        #expect(started == .shown && progress.owns("실행 중"))
        #expect(progress.shownStep(at: 2, on: scene.first) == "1/2")
        #expect(progress.shownStep(at: 3, on: scene.first) == nil)
        #expect(progress.shownStep(at: 2, on: scene.second) == nil)

        let ended = progress.update(old, status: "완료", step: nil)
        #expect(ended == .shown && progress.shownStep(at: 2, on: scene.first) == nil)
        let late = progress.update(old, status: "일부 실패", step: nil)
        #expect(late == .late && progress.owns("일부 실패") && !progress.owns("완료"))

        let new = progress.begin(list("둘"), key: 3, longPress: false, started: 20, at: place(live))
        let stale = progress.update(old, status: "일부 실패", step: nil)
        #expect(stale == .ignored && !progress.owns("일부 실패"))
        _ = progress.update(new, status: "실행 중", step: "1/2")
        progress.cancel()
        let cancelled = progress.update(new, status: "실행 중", step: "2/2")
        #expect(cancelled == .ignored && progress.run == nil && progress.step == nil && !progress.owns("실행 중"))
    }

    @Test func leavingOrEditingEndsThePermission() throws {
        var scene = try Scene()
        var shared = list("하나")
        try scene.bind(shared)
        var live = scene.screen()
        var progress = MultiProgress()
        let id = progress.begin(shared, key: 2, longPress: false, started: 10, at: place(live))
        #expect(progress.allows(id, at: place(live), board: scene.board))
        #expect(!progress.allows(UUID(), at: place(live), board: scene.board))
        // A new device generation comes with every lock, unlock and connection.
        #expect(!progress.allows(id, at: place(live, generation: 2), board: scene.board))

        let left = live.press([14], board: scene.board)
        #expect(left && !progress.allows(id, at: place(live), board: scene.board))
        progress.moved(to: place(live))
        #expect(progress.allows(id, at: place(live), board: scene.board), "The list itself moved there")

        shared.steps[0].command = .delay(9)
        try scene.board.saveMulti(shared)
        #expect(!progress.allows(id, at: place(live), board: scene.board))
        progress.cancel()
        #expect(!progress.allows(id, at: place(live), board: scene.board))
    }

    // MARK: Drawing

    @Test func progressNeverTouchesTheInputRevision() throws {
        let live = try Scene().screen()
        func plan(_ old: DeviceFace, _ new: DeviceFace, holding: Bool = false) -> RepaintPlan {
            RepaintPlan(from: [old], to: [new], onlyIfChanged: true, holding: holding, deferred: false, screen: live)
        }
        let idle = DeviceFace(tile: tile, state: "켜짐")
        var first = idle, second = idle
        first.progress = "1/2"
        second.progress = "2/2"
        for (old, new) in [(idle, first), (first, second), (second, idle)] {
            let change = plan(old, new)
            // Drawn at once, unlike a live value, and without cancelling a held key.
            #expect(change.keepsInput && change.displayOnly && !change.valuesOnly && !change.isDeferred)
            #expect(!plan(old, new, holding: true).isDeferred)
        }
        var switched = second
        switched.state = "꺼짐"
        #expect(!plan(first, switched).keepsInput, "A real change still counts next to the progress")
    }

    @Test func progressReplacesStateAndValueButNotTheTitle() throws {
        var face = DeviceFace(tile: tile, state: "켜짐", value: "23 °C")
        #expect(face.drawnState == "켜짐" && face.drawnValue == "23 °C")
        face.progress = "2/5"
        #expect(face.drawnState == "2/5" && face.drawnValue == nil && face.tile == tile)
        face.progress = nil
        #expect(face == DeviceFace(tile: tile, state: "켜짐", value: "23 °C"))
    }

    @Test func warningsKeepTheKeyToThemselves() throws {
        let socket = LightSocket()
        let home = HomeAssistant(makeSocket: { _ in socket }, console: { .unlocked }, now: { 1_000 }, automaticTimer: false)
        let credentials = try HACredentials(address: "https://home.invalid", token: "synthetic")
        home.connect(credentials)
        for message in [HAIncoming.challenge, .authorized, .result(1, true), .snapshot(2, [socket.light])] {
            socket.emit(message)
        }
        try #require(home.ready)

        var scene = try Scene()
        let shared = list("하나")
        try scene.board.saveMulti(shared)
        let light = HABinding(serverID: credentials.id, entityID: "light.a")
        var chosen = key(.multi(shared.id))
        chosen.serviceDisplay = .microphone
        let entries = [key(.multi(shared.id)), key(.ha(light), long: .multi(shared.id)), chosen]
        for (index, entry) in entries.enumerated() { try scene.board.set(entry, at: index, on: scene.first) }
        let live = scene.screen()
        // Discord stays disconnected, which is a warning for a key that shows its microphone.
        let services = ServiceReader(
            discord: DiscordClient(session: { .unlocked }, open: { throw DiscordSocketError.closed },
                                   load: { throw DiscordAuthError.storage }, renew: { $0 }, saveGrant: { _ in },
                                   deleteGrant: {}),
            obs: OBSClient(wireFactory: { fatalError("Never connects") }, vault: NoVault(), session: { .unlocked }))
        func face(_ index: Int) throws -> DeviceFace {
            let entry = try #require(live.entries[index])
            var face = DeviceFace(entry, at: index, screen: live, board: scene.board, home: home, services: services)
            face.show(progress: "1/2", of: entry, at: index, screen: live, board: scene.board, home: home,
                      services: services)
            return face
        }
        let plain = try face(0), power = try face(1), microphone = try face(2)
        #expect(plain.drawnState == "1/2")
        #expect(power.state == "켜짐" && power.drawnState == "1/2", "An ordinary state comes back afterwards")
        #expect(microphone.state != nil && microphone.progress == nil)

        socket.emit(nil)
        let offline = try face(1)
        #expect(offline.state == "미연결" && offline.drawnState == "미연결")
    }

    @Test func lockedListKeyShowsALock() throws {
        var scene = try Scene()
        try scene.bind(list("하나"))
        let home = HomeAssistant(makeSocket: { _ in LightSocket() }, console: { .unlocked }, now: { 1_000 },
                                 automaticTimer: false)
        let expected: [(ConsoleSession, String)] = [(.unlocked, tile.symbol), (.locked, "lock.fill")]
        for (session, symbol) in expected {
            let live = scene.screen(session)
            let entry = try #require(live.entries[2])
            let face = DeviceFace(entry, at: 2, screen: live, board: scene.board, home: home, service: { _ in nil })
            #expect(face.tile.symbol == symbol)
        }
    }

    // MARK: With the runner

    @Test(.timeLimit(.minutes(1))) func finishedListOpensItsFolder() async throws {
        let stage = try Stage()
        await stage.run()
        #expect(stage.steps == ["1/2", "2/2", nil] && stage.moves == 1)
        #expect(stage.live.page == stage.scene.folder)
        #expect(stage.live.path == [.init(page: stage.scene.first, index: 2, longPress: false)])
        #expect(stage.runner.key == nil && stage.progress.step == nil)
    }

    @Test(.timeLimit(.minutes(1))) func leavingDuringAListStopsItBeforeItsFolder() async throws {
        let stage = try Stage()
        stage.onDelay = { _ = stage.live.press([14], board: stage.scene.board) }
        await stage.run()
        #expect(stage.moves == 0 && stage.live.page == stage.scene.second && stage.live.path.isEmpty)
        #expect(stage.runner.key == nil && stage.steps.last == .some(nil))
    }
}

/// Stands for the Mac at key-down, and records what was asked of it.
@MainActor private final class Probe {
    var console = ConsoleSession.unlocked
    private(set) var asked = 0
    private(set) var names: [String] = []
    private(set) var times: [TimeInterval] = []

    func readConsole() -> ConsoleSession {
        asked += 1
        return console
    }

    func take(_ list: MultiAction, pressed: TimeInterval) -> HAKeys.Multi {
        names.append(list.name)
        times.append(pressed)
        return taken(list)
    }
}

/// One light that is on. Nothing is sent anywhere.
@MainActor private final class LightSocket: HASocket {
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?
    let light = HAEntity(id: "light.a", name: "Test", state: "on", updated: Date(timeIntervalSince1970: 1_700_000_000))

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) {}
    func cancel() {}
    /// Nil loses the connection.
    func emit(_ message: HAIncoming?) { callback?(message) }
}

private struct NoVault: OBSCredentialStore {
    func read() async throws -> OBSLogin { throw OBSVaultError.notFound }
    func save(_ login: OBSLogin) async throws {}
    func remove() async throws {}
}

/// Joins the real runner to the screen in the same way as the controller, for a delay followed by a folder.
@MainActor private final class Stage {
    let scene: Scene
    var live: DeviceScreen
    var progress = MultiProgress()
    var onDelay: @MainActor () -> Void = {}
    private(set) var steps: [String?] = []
    private(set) var moves = 0
    private let action: MultiAction
    private(set) lazy var runner = makeRunner()
    private func makeRunner() -> MultiRunner { MultiRunner(clock: { 0 }, pause: { [weak self] seconds in
        // Longer than any delay here: the limit of the whole list, which its end cancels.
        if seconds > 10 {
            try await Task.sleep(for: .seconds(seconds))
        } else {
            self?.onDelay()
        }
    }) }

    init() throws {
        var scene = try Scene()
        action = list("폴더", endingIn: .folder(scene.folder))
        try scene.bind(action)
        self.scene = scene
        live = scene.screen()
    }

    private var place: MultiProgress.Place {
        MultiProgress.Place(generation: 1, page: live.page, path: live.path)
    }

    /// Returns once the list has ended.
    func run() async {
        let id = progress.begin(action, key: 2, longPress: false, started: 10, at: place)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            runner.start(action, key: 2, peers: Self.unused, isValid: {
                self.progress.allows(id, at: self.place, board: self.scene.board)
            }, navigate: { command in
                self.moves += 1
                guard self.live.finish(command, from: 2, longPress: false, board: self.scene.board) else { return false }
                self.progress.moved(to: self.place)
                return true
            }, update: { status, step in
                self.steps.append(step)
                _ = self.progress.update(id, status: status, step: step)
                if step == nil { done.resume() }
            })
        }
    }

    /// The list needs no peer, so each of them would be a mistake.
    private static let unused = MultiPeers(
        local: { _, _, _ in .blocked("unused") }, service: { _, _ in .blocked("unused") }, matches: { _ in false },
        launch: { _ in nil }, ready: { _ in false }, connected: { _ in false }, watch: { _, _ in AnyCancellable {} },
        homeConnection: { 0 }, home: { _, _, _, _ in .blocked("unused") }, obs: { _, _ in .blocked("unused") },
        discord: { _, _ in .blocked("unused") }, cancelLocal: {})
}
