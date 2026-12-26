import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-049

/// The lock permission sheet without any window, against a fake console and temporary board files.
/// No service is connected and no key is run.
@MainActor
struct LockPermissionsTests {
    @MainActor
    private final class Host {
        let model: EditorModel
        let store: BoardStore
        var console = ConsoleSession.unlocked
        /// Plans that reached the fake save.
        var plans: [LockPlan] = []
        /// Runs in the middle of the fake save, like the question about newly opened pages.
        var during: () -> Void = {}

        init(_ store: BoardStore) {
            self.store = store
            model = EditorModel(store: store)
        }

        /// With `fakesSave`, plans are only recorded, and succeed if the session still allows them.
        func open(fakesSave: Bool = false) -> LockPermissionsSession {
            guard fakesSave else { return LockPermissionsSession(model: model, console: { self.console }) }
            return LockPermissionsSession(model: model, console: { self.console }, save: { plan, unlocked in
                self.plans.append(plan)
                self.during()
                return unlocked()
            })
        }
    }

    private func power(_ entity: String, allowed: Bool = false) -> KeyAction {
        .ha(HABinding(serverID: UUID(), entityID: entity, controlLocked: allowed))
    }

    private func key(_ title: String, visible: Bool = true, tap: KeyAction? = nil, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 0), visible: visible)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    /// The first page is the locked start. No locked route leads to the second, which has a permission.
    private func makeBoard() throws -> Board {
        var board = Board(first: [])
        let first = board.pages[0], second = try board.addPage()
        try board.set(key("조명", tap: power("light.desk"), long: power("fan.desk")), at: 0, on: first)
        try board.set(key("녹화", tap: .obs(.record)), at: 1, on: first)
        try board.set(key("숨김", visible: false, tap: power("light.hidden")), at: 2, on: first)
        try board.set(key("선풍기", tap: power("fan.room", allowed: true)), at: 0, on: second)
        try board.setPageLocked(first, enabled: true)
        return board
    }

    private func using(_ board: Board, _ check: (Host) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(board)
        try check(Host(store))
    }

    private func input(_ board: Board, page: Int = 0, _ index: Int = 0, long: Bool = false) -> LockInput {
        LockInput(page: board.pages[page], index: index, longPress: long)
    }

    // MARK: Selection

    @Test func onlyEligibleGesturesCanBeSelected() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open()
            #expect(session.selected.isEmpty)
            for denied in [input(board, 1), input(board, 1, long: true), input(board, 2), input(board, 9)] {
                session.select(denied, true)
            }
            #expect(session.selected.isEmpty)

            let tap = input(board), long = input(board, long: true), remote = input(board, page: 1)
            for allowed in [tap, long, remote] { session.select(allowed, true) }
            #expect(session.selected == [tap, long, remote])
            #expect(session.catalog.sorted(session.selected) == [tap, long, remote])
            session.select(tap, false)
            #expect(session.selected == [long, remote])
            session.clearSelection()
            #expect(session.selected.isEmpty)
        }
    }

    @Test func mixedAndEmptySelectionsAreBlocked() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open(fakesSave: true)
            @MainActor func isRefused(_ isOn: Bool) -> Bool {
                session.requestSelection(allowing: isOn)
                return session.question == nil && session.notice?.kind == .warning
            }
            #expect(isRefused(true) && isRefused(false))

            let tap = input(board), remote = input(board, page: 1)
            session.select(tap, true)
            #expect(session.selectionBlock(allowing: true) == nil && isRefused(false))
            session.select(remote, true)
            #expect(isRefused(true) && isRefused(false))
            session.select(tap, false)
            #expect(session.selectionBlock(allowing: false) == nil && isRefused(true))
            #expect(host.plans.isEmpty && host.model.layout == board)
        }
    }

    // MARK: Confirmation

    @Test func gesturesAreAllowedOnlyAfterConfirmation() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open()
            let inputs = [input(board), input(board, long: true)]
            for input in inputs { session.select(input, true) }
            session.requestSelection(allowing: true)
            let question = try #require(session.question)
            #expect(!question.plan.details.isEmpty)
            #expect(host.model.layout == board)
            #expect(try host.store.load() == board)

            session.confirm(question.id)
            #expect(inputs.allSatisfy { LockPolicy.check($0, in: host.model.layout).granted })
            #expect(host.model.layout == question.plan.after)
            #expect(try host.store.load() == question.plan.after)
            #expect(session.selected.isEmpty && session.question == nil && session.notice?.kind == .success)
            #expect(session.catalog.board == question.plan.after)
        }
    }

    @Test func permissionOutOfReachCanBeRevoked() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open()
            let remote = input(board, page: 1)
            let status = LockPolicy.check(remote, in: board)
            #expect(status.granted && !status.canGrant)
            session.select(remote, true)
            session.requestSelection(allowing: false)
            session.confirm(try #require(session.question).id)
            #expect(!LockPolicy.check(remote, in: host.model.layout).granted)

            session.select(remote, true) // Without the permission there is nothing left to change.
            #expect(session.selected.isEmpty)
        }
    }

    @Test func cancelledAndOutdatedAnswersDoNothing() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open(fakesSave: true)
            let change = LockChange.home(input(board), true)
            session.request(change)
            let first = try #require(session.question)
            session.cancel()
            session.confirm(first.id)
            session.request(change)
            let second = try #require(session.question)
            session.confirm(first.id) // An answer to another question.
            #expect(session.question?.id == second.id && host.plans.isEmpty)

            session.select(input(board), true)
            #expect(host.model.renamePage(board.pages[0], to: "회의"))
            #expect(session.question == nil && session.selected.isEmpty && session.notice?.kind == .warning)
            #expect(session.catalog.names[board.pages[0]] == "회의")
            session.confirm(second.id)
            #expect(host.plans.isEmpty)
        }
    }

    // MARK: Session

    @Test func nothingHappensUnlessUnlocked() throws {
        let board = try makeBoard()
        for state in [ConsoleSession.locked, .unknown] {
            try using(board) { host in
                let session = host.open(fakesSave: true)
                session.select(input(board), true)
                session.requestSelection(allowing: true)
                let question = try #require(session.question)
                host.console = state
                session.confirm(question.id)
                #expect(!session.isUnlocked && session.question == nil && session.selected.isEmpty)

                session.select(input(board), true)
                session.request(.home(input(board), true))
                #expect(session.question == nil && session.selected.isEmpty && host.plans.isEmpty)
                #expect(!host.open().isUnlocked)
            }
        }
    }

    @Test func lockingEndsTheQuestionEvenIfItIsOverAlready() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open(fakesSave: true)
            @MainActor func ask() throws -> UUID {
                session.select(input(board), true)
                session.requestSelection(allowing: true)
                return try #require(session.question).id
            }
            // Seen by the regular check.
            var id = try ask()
            host.console = .locked
            session.check()
            #expect(!session.isUnlocked && session.question == nil)
            host.console = .unlocked
            session.check()
            #expect(session.isUnlocked && session.selected.isEmpty && session.notice?.kind == .warning)
            session.confirm(id)

            // Locked and unlocked, or slept and woke, between two checks.
            id = try ask()
            session.sessionChanged()
            #expect(session.isUnlocked && session.question == nil && session.selected.isEmpty)
            session.confirm(id)
            #expect(host.plans.isEmpty)
        }
    }

    @Test func sessionIsCheckedAgainWhileSaving() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open(fakesSave: true)
            @MainActor func confirm() throws {
                session.request(.home(input(board), true))
                session.confirm(try #require(session.question).id)
            }
            host.during = { session.sessionChanged() }
            try confirm()
            #expect(host.plans.count == 1 && session.isUnlocked && session.notice?.kind == .warning)

            host.during = { host.console = .locked }
            try confirm()
            #expect(host.plans.count == 2 && !session.isUnlocked && session.notice?.kind == .warning)

            host.console = .unlocked
            host.during = {}
            try confirm()
            #expect(host.plans.count == 3 && session.notice?.kind == .success)
        }
    }

    // MARK: Failure

    @Test func unsavedInputAndPreviewBlockChanges() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open(fakesSave: true), model = host.model
            let change = LockChange.home(input(board), true)
            @MainActor func isRefused() -> Bool {
                session.request(change)
                return session.block != nil && session.question == nil && session.notice?.kind == .warning
            }
            model.draft.title = "새 이름"
            #expect(isRefused())
            #expect(model.draft.title == "새 이름")
            model.revertDraft()
            model.setIncomplete(true)
            #expect(isRefused())
            model.setIncomplete(false)
            model.activeProfile = .locked
            #expect(isRefused())
            model.activeProfile = .normal

            // Input that came up while the question was open.
            session.request(change)
            let question = try #require(session.question)
            model.draft.title = "새 이름"
            session.confirm(question.id)
            #expect(host.plans.isEmpty && session.notice?.kind == .warning && model.isDirty)
        }
    }

    @Test func conflictKeepsBothBoards() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open()
            session.request(.home(input(board), true))
            let question = try #require(session.question)
            var other = board
            try other.renamePage(other.pages[0], to: "다른 곳")
            try host.store.save(other)

            session.confirm(question.id)
            #expect(host.model.layout == board)
            #expect(try host.store.load() == other)
            #expect(session.notice?.text == host.model.status.text && session.notice?.kind != .success)
        }
    }

    @Test func refusedChangeIsExplained() throws {
        let board = try makeBoard()
        try using(board) { host in
            let session = host.open(fakesSave: true)
            session.request(.home(input(board, 2), true)) // The key is hidden.
            #expect(session.question == nil && session.notice?.kind == .warning)
            #expect(session.notice?.text.isEmpty == false)
        }
    }

    // MARK: Contents

    @Test func catalogIncludesSharedAndUnreachablePlaces() throws {
        var board = try makeBoard()
        let shared = try board.createFolder(name: "공유"), unused = try board.createFolder(name: "미사용")
        try board.set(key("안", tap: power("light.inside")), at: 1, on: shared)
        try board.set(key("열기", tap: .folder(shared), long: .folder(shared)), at: 5, on: board.pages[0])
        let places = Dictionary(uniqueKeysWithValues: LockCatalog(board).places.map { ($0.id, $0) })
        #expect(places.count == 4)

        let start = try #require(places[board.pages[0]]), second = try #require(places[board.pages[1]])
        #expect(start.isStart && start.isOn && start.isReachable && start.grants == 0)
        #expect(!second.isOn && !second.isReachable && second.grants == 1)
        let open = try #require(places[shared]), closed = try #require(places[unused])
        #expect(open.isFolder && open.isReachable && open.uses == 2)
        #expect(closed.isFolder && !closed.isReachable && closed.uses == 0)
    }

    @Test func gesturesIncludeBuiltInHoldAndNavigation() throws {
        var board = try makeBoard()
        let first = board.pages[0]
        try board.set(key("말하기", tap: .discord(DiscordBinding(.talk))), at: 6, on: first)
        try board.set(key("다음", tap: .nextPage), at: 7, on: first)
        func gestures(_ index: Int) throws -> [LockGesture] {
            let catalog = LockCatalog(board)
            let key = try #require(catalog.keys(on: first).first { $0.index == index })
            return catalog.gestures(of: key) { _ in "동작" }
        }
        let recording = try gestures(1)
        #expect(recording.count == 2 && recording[1].action.contains("종료"))
        #expect(recording.allSatisfy { !$0.isSelectable && $0.opens == nil && !$0.reason.isEmpty })
        let hold = try gestures(6)
        #expect(hold.map(\.title) == ["누르는 동안"] && hold.allSatisfy { !$0.isSelectable })
        let alone = try gestures(7) // The only page that is shown while locked.
        #expect(alone[0].opens == false && !alone[0].isSelectable && alone[1].opens == nil)
        try board.setPageLocked(board.pages[1], enabled: true)
        let next = try gestures(7)
        #expect(next[0].opens == true && !next[0].isSelectable)
    }

    @Test func disclosuresAreIndependent() {
        let server = UUID()
        var entry = key("에어컨", tap: .ha(HABinding(serverID: server, entityID: "climate.room", controlLocked: true)),
                        long: power("fan.desk"))
        entry.display = KeyDisplay(kind: .temperature, serverID: server, entityID: "climate.room",
                                   attribute: "current_temperature")
        /// The kinds of all switches that match.
        func kinds(where matches: (LockSwitch) -> Bool) -> [LockSwitch.Kind] {
            LockKey(page: UUID(), index: 0, entry: entry, isShown: true).switches.filter(matches).map(\.id)
        }
        #expect(kinds { _ in true } == [.visible, .sensor, .home(false), .home(true)])
        // The permission to control the device does not disclose its state.
        #expect(kinds { $0.isOn } == [.visible])
        // The hidden value also hides the state of the same device, but not of another one.
        #expect(kinds { !$0.canSwitch } == [.home(false)])

        entry.homeStatusLocked = true
        #expect(kinds { $0.isOn } == [.visible, .home(false)])
        #expect(kinds { !$0.canSwitch }.isEmpty) // Can still be switched off.
        #expect(kinds { $0.note != nil } == [.visible, .home(false), .home(true)])
        entry.display?.showLocked = true
        #expect(kinds { $0.isOn } == [.visible, .sensor, .home(false)])
        #expect(kinds { $0.note != nil } == [.visible, .home(true)])
        #expect(kinds { $0.note?.contains("기본 아이콘") == true } == [.home(true)])

        entry.visible = false
        #expect(kinds { !$0.canSwitch } == [.home(true)])
    }

    @Test func connectionsAreToldApartFromPermissions() {
        var entry = key("키", tap: power("light.desk"), long: .discord(DiscordBinding(.mute)))
        #expect(LockConnectionNote.routes(of: entry) == [.service(.home), .service(.discord)])
        entry.serviceDisplay = .codex
        #expect(LockConnectionNote.routes(of: entry) == [.service(.home), .service(.discord), .quota])
        #expect(LockConnectionNote.accounts(of: entry) == [.codex])
        #expect(LockConnectionNote.routes(of: key("앱", tap: .nextPage)).isEmpty)

        let server = UUID()
        let connected = LockConnectionNote.Readiness(LinkState.connected)
        #expect(LockConnectionNote.home(.connected, server: server, needed: [server]) == connected)
        #expect(LockConnectionNote.home(.connected, server: server, needed: [UUID()]) != connected)
        #expect(LockConnectionNote.home(.off, server: nil, needed: [server]) == LockConnectionNote.Readiness(LinkState.off))
    }
}
