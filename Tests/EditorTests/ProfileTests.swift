import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Profiles apart from the decks that show them. Temporary files and preferences only. No device, window or service.
@MainActor
struct ProfileTests {
    private func using(_ saved: [ProfileID] = [], damaged: ProfileID? = nil,
                       _ check: (URL, UserDefaults) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        for id in saved { try store(id, in: root).save(Board(first: [], grid: id)) }
        if let damaged {
            let url = file(damaged, in: root)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("broken".utf8).write(to: url)
        }
        try check(root, defaults)
    }

    private func file(_ id: ProfileID, in root: URL) -> URL {
        root.appending(path: id == .mk2 ? "board.json" : "D200/board.json")
    }

    private func store(_ id: ProfileID, in root: URL) -> BoardStore { BoardStore(url: file(id, in: root), grid: id) }

    private func open(_ root: URL, _ defaults: UserDefaults) -> EditorWorkspace {
        EditorWorkspace(root: root, preferences: ProfilePreferences(defaults))
    }

    private func key(_ title: String, _ action: KeyAction? = nil, long: KeyAction? = nil, visible: Bool = false) -> Entry {
        var key = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 0), visible: visible)
        key.action = action
        key.longAction = long
        return key
    }

    // MARK: Which profiles exist

    @Test func theSampleInMemoryIsNoSavedProfile() throws {
        try using { root, defaults in
            let workspace = open(root, defaults)
            #expect(!workspace.mk2.store.hasStoredFile && !workspace.d200.store.hasStoredFile)
            #expect(workspace.profiles == [.mk2] && workspace.selected == .mk2)
            // Nothing is decided for good before something was saved.
            #expect(ProfilePreferences(defaults).profile(on: .mk2) == nil)
        }
    }

    @Test(arguments: ProfileID.allCases)
    func theOnlySavedProfileIsUsedEverywhere(_ id: ProfileID) throws {
        try using([id]) { root, defaults in
            let workspace = open(root, defaults)
            #expect(workspace.profiles == [id] && workspace.selected == id)
            #expect(workspace.profile(on: .mk2) == id && workspace.profile(on: .d200) == id)
        }
    }

    @Test func twoSavedProfilesStayApart() throws {
        try using([.mk2, .d200]) { root, defaults in
            let before = try ProfileID.allCases.map { try Data(contentsOf: file($0, in: root)) }
            let workspace = open(root, defaults)
            #expect(workspace.profiles == [.mk2, .d200])
            #expect(workspace.profile(on: .mk2) == .mk2 && workspace.profile(on: .d200) == .d200)
            #expect(workspace.activate(.d200, on: [.mk2, .d200]))
            let after = try ProfileID.allCases.map { try Data(contentsOf: file($0, in: root)) }
            #expect(before == after)
        }
    }

    @Test func aSecondProfileDoesNotTakeOverADeck() throws {
        try using([.mk2]) { root, defaults in
            let workspace = open(root, defaults)
            #expect(workspace.select(.d200) && workspace.profiles == [.mk2, .d200])
            workspace.d200.draft.title = "새 키"
            workspace.d200.saveDraft()
            let next = open(root, defaults)
            #expect(next.profiles == [.mk2, .d200] && next.selected == .d200)
            #expect(next.profile(on: .d200) == .mk2)
        }
    }

    @Test func aDamagedProfileStaysVisibleAndIsNotActivated() throws {
        try using([.mk2], damaged: .d200) { root, defaults in
            let workspace = open(root, defaults)
            #expect(workspace.d200.store.hasStoredFile && workspace.profiles == [.mk2, .d200])
            var changes = 0
            workspace.onActivation = { changes += 1 }
            #expect(!workspace.activate(.d200, on: .mk2) && changes == 0)
            #expect(workspace.profile(on: .mk2) == .mk2)
            let retained = try Data(contentsOf: file(.d200, in: root))
            #expect(retained == Data("broken".utf8))
        }
    }

    // MARK: Choices of this Mac

    @Test func selectionNamesAndActivationSurviveARestart() throws {
        try using([.mk2, .d200]) { root, defaults in
            let first = open(root, defaults)
            var changes = 0
            first.onActivation = { changes += 1 }
            #expect(first.select(.d200) && first.rename(.d200, to: "  방송\n용 "))
            #expect(!first.rename(.mk2, to: " ") && !first.rename(.mk2, to: first.d200.profileName))
            #expect(first.activate(.d200, on: .mk2) && first.activate(.d200, on: .mk2))
            #expect(changes == 1)

            let next = open(root, defaults)
            #expect(next.selected == .d200 && next.d200.profileName == "방송 용")
            #expect(next.mk2.profileName == "프로필 1")
            #expect(next.profile(on: .mk2) == .d200 && next.profile(on: .d200) == .d200)
        }
    }

    @Test func aRefusedSelectionIsNotRemembered() throws {
        try using([.mk2, .d200]) { root, defaults in
            let workspace = open(root, defaults)
            workspace.mk2.navigationInput = { .composing }
            #expect(!workspace.select(.d200))
            #expect(ProfilePreferences(defaults).selected == nil && open(root, defaults).selected == .mk2)
        }
    }

    @Test func anotherDeckOfAKindFollowsItsKind() throws {
        try using([.mk2, .d200]) { root, defaults in
            let workspace = open(root, defaults)
            let second = DeckID(kind: .mk2, instance: "second")
            #expect(workspace.profile(on: second) == .mk2)
            #expect(workspace.activate(.d200, on: second))
            #expect(workspace.profile(on: second) == .d200 && workspace.profile(on: .mk2) == .mk2)

            let next = open(root, defaults)
            #expect(next.profile(on: second) == .d200 && next.profile(on: .mk2) == .mk2)
            #expect(next.profile(on: DeckID(kind: .mk2, instance: "third")) == .mk2)
            // A profile that is gone falls back to that of the kind.
            try FileManager.default.removeItem(at: file(.d200, in: root))
            #expect(open(root, defaults).profile(on: second) == .mk2)
        }
    }

    // MARK: Geometry

    @Test func theLastKeyKeepsItsPlaceInStorage() throws {
        try using([.mk2]) { root, defaults in
            let workspace = open(root, defaults), model = workspace.mk2
            model.select(14)
            model.draft.title = "마지막"
            model.saveDraft()
            let saved = model.layout
            workspace.showGeometry(of: [.d200])
            #expect(model.displayGrid == .d200 && model.showsStorage && model.isStorage(14))
            #expect(model.tile(at: 14)?.title == "마지막" && model.occupancyText == "0/14칸 사용 · 보관함 1/1")
            model.draft.title = "고침"
            model.saveDraft()

            workspace.showGeometry(of: [.mk2, .d200])
            #expect(model.displayGrid == .mk2 && !model.showsStorage && model.tile(at: 14)?.title == "고침")
            // Without a deck the profile keeps its last look.
            workspace.showGeometry(of: [])
            #expect(model.displayGrid == .mk2 && saved.grid == model.layout.grid)
        }
    }

    @Test func theLockOfTheLastKeyFollowsTheStoredSlotAndNotTheDrawnDeck() throws {
        try using([.mk2, .d200]) { root, defaults in
            let workspace = open(root, defaults)
            for drawn in DeckGrid.allCases {
                for model in workspace.models { model.geometry = drawn }
                #expect(!workspace.mk2.isNeverLocked(14) && workspace.d200.isNeverLocked(14))
                #expect(!workspace.mk2.isNeverLocked(13) && !workspace.d200.isNeverLocked(13))
                #expect(workspace.mk2.isStorage(14) == (drawn == .d200))
            }
        }
    }

    @Test func theLastKeyWorksWhileUnlockedButWasNeverApprovedForTheLock() throws {
        var board = Board(first: [], grid: .d200)
        let root = board.normalStart
        try board.set(key("보임", visible: true), at: 0, on: root)
        try board.set(key("마지막", visible: true), at: 14, on: root)
        try board.setPageLocked(root, enabled: true)
        var screen = DeviceScreen()
        screen.transition(to: .unlocked, board: board.deckBoard(locked: false))
        #expect(screen.entries.count == 15 && screen.entries[14]?.tile.title == "마지막")
        screen.transition(to: .locked, board: board.deckBoard(locked: true))
        #expect(screen.entries.count == 14 && screen.entries[0] != nil)
        #expect(board.deckBoard(locked: true) == board)
    }

    // MARK: Shared navigation

    /// Key 1 opens the folder. Key 2 opens it only after a long press.
    private func makeBoard(_ grid: DeckGrid = .mk2) throws -> (board: Board, folder: UUID) {
        var board = Board(first: [], grid: grid)
        let folder = try board.createFolder(name: "폴더")
        try board.set(key("열기", .folder(folder)), at: 1, on: board.normalStart)
        try board.set(key("길게", long: .folder(folder)), at: 2, on: board.normalStart)
        return (board, folder)
    }

    @Test func bothDecksTakeTheSameWayInAndBack() throws {
        let (board, folder) = try makeBoard()
        var stream = DeviceScreen(), follower = DeckFollower()
        stream.transition(to: .unlocked, board: board)
        follower.update(.mk2, board: board, shared: stream)
        let first = follower.token

        // A key of the follower moves the shared screen once.
        let opened = follower.input(1, down: true, held: [1], board: board, now: 1)
        stream = try #require(opened)
        #expect(stream.page == folder && stream.path.map(\.index) == [1])
        follower.update(.mk2, board: board, shared: stream)
        #expect(follower.token != first && follower.screen.place == stream.place)
        let release = follower.input(1, down: false, held: [], board: board, now: 1.1)
        #expect(release == nil)

        // Back on the other deck leads both to the same key.
        let returned = stream.press([0], board: board)
        follower.update(.mk2, board: board, shared: stream)
        #expect(returned && stream.page == board.normalStart && follower.screen.place == stream.place)
    }

    @Test func theTokenChangesOnlyWithTheMeaningOfTheKeys() throws {
        var (board, _) = try makeBoard()
        var follower = DeckFollower()
        follower.update(.mk2, board: board)
        let first = follower.token
        follower.update(.mk2, board: board)
        #expect(follower.token == first)
        try board.set(key("다른 키"), at: 5, on: board.normalStart)
        follower.update(.mk2, board: board)
        #expect(follower.token != first)
    }

    @Test func aLockShowsOnlyApprovedKeysAndStartsOver() throws {
        let made = try makeBoard(.d200), folder = made.folder
        var board = made.board
        try board.set(key("보임", visible: true), at: 0, on: board.normalStart)
        try board.set(key("마지막", visible: true), at: 14, on: board.normalStart)
        try board.setPageLocked(board.normalStart, enabled: true)
        let open = board.deckBoard(locked: false), locked = board.deckBoard(locked: true)
        var follower = DeckFollower()
        follower.update(.d200, board: open)
        var inside = follower.screen
        let opened = inside.press([1], board: open)
        follower.move(to: inside)
        follower.update(.d200, board: open)
        #expect(opened && follower.screen.page == folder)

        let unlockedToken = follower.token
        follower.update(.d200, board: locked, session: .locked)
        #expect(follower.screen.session == .locked && follower.token != unlockedToken)
        #expect(follower.screen.page == board.lockedStart && follower.screen.path.isEmpty)
        let shown = follower.screen.entries.enumerated().filter { $0.element != nil }.map(\.offset)
        #expect(shown == [0])

        // The way in from before the lock does not come back.
        let lockedToken = follower.token
        follower.update(.d200, board: open)
        #expect(follower.screen.page == board.normalStart && follower.token != lockedToken)
    }

    @Test func aScreenOfAnotherSessionIsNeverShared() throws {
        let (board, _) = try makeBoard()
        var stream = DeviceScreen(), follower = DeckFollower()
        stream.transition(to: .unlocked, board: board)
        follower.update(.mk2, board: board, session: .locked, shared: stream)
        #expect(follower.screen.session == .locked && follower.screen.entries.allSatisfy { $0 == nil })
    }

    @Test func profilesWithTheSameFirstPageAreIsolated() throws {
        let (one, folder) = try makeBoard()
        let two = Board(first: [], grid: .d200).deckBoard(locked: false)
        #expect(one.normalStart == two.normalStart)
        var follower = DeckFollower()
        follower.update(.mk2, board: one)
        let next = follower.input(1, down: true, held: [1], board: one, now: 1)
        follower.move(to: try #require(next))
        follower.update(.mk2, board: one)
        #expect(follower.screen.page == folder)
        let token = follower.token
        follower.update(.d200, board: two)
        #expect(follower.screen.page == two.normalStart && follower.screen.path.isEmpty && follower.token != token)
    }

    @Test func aLongPressIsDecidedOnRelease() throws {
        let (board, folder) = try makeBoard()
        let long = PressTiming.common.long
        var follower = DeckFollower()
        follower.update(.mk2, board: board)
        let down = follower.input(2, down: true, held: [2], board: board, now: 1)
        let short = follower.input(2, down: false, held: [], board: board, now: 1 + long / 2)
        #expect(down == nil && short == nil)

        _ = follower.input(2, down: true, held: [2], board: board, now: 10)
        let opened = follower.input(2, down: false, held: [], board: board, now: 10 + long + 0.01)
        #expect(opened?.page == folder && opened?.path.first?.longPress == true)

        // The page changed while the key was held.
        _ = follower.input(2, down: true, held: [2], board: board, now: 20)
        var other = follower.screen
        let moved = other.press([1], board: board)
        follower.update(.mk2, board: board, shared: other)
        let late = follower.input(2, down: false, held: [], board: board, now: 20 + long + 0.01)
        #expect(moved && late == nil)
    }

    @Test func otherActionsAndChordsNeverMoveTheDeck() throws {
        var (board, _) = try makeBoard()
        try board.set(key("앱", .local(.app("/Example.app"))), at: 3, on: board.normalStart)
        var follower = DeckFollower()
        follower.update(.mk2, board: board)
        let app = follower.input(3, down: true, held: [3], board: board, now: 1)
        let release = follower.input(3, down: false, held: [], board: board, now: 1.1)
        let chord = follower.input(1, down: true, held: [1, 3], board: board, now: 2)
        #expect(app == nil && release == nil && chord == nil)
    }
}
