import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-042, AC-044, AC-045, AC-046

/// Saving everything at once, undo and redo across pages. Uses real stores in temporary folders only.
@MainActor
struct EditSessionRegressionTests {
    private struct Fixture {
        var board: Board
        let first: UUID
        let second: UUID
    }

    private func key(_ title: String) -> Entry {
        Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1))
    }

    /// Keys at 1, 2 and 4 of the first page, and at 3 of the second.
    private func fixture() throws -> Fixture {
        var board = Board(first: [])
        let first = board.normalStart
        for index in [1, 2, 4] { try board.set(key("처음 \(index)"), at: index, on: first) }
        let second = try board.addPage()
        try board.set(key("처음 3"), at: 3, on: second)
        return Fixture(board: board, first: first, second: second)
    }

    private func using(_ board: Board, _ check: (EditorModel, BoardStore, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        try store.save(board)
        try check(EditorModel(store: store), store, url)
    }

    private func go(_ model: EditorModel, _ page: UUID, _ index: Int) {
        if model.page != page { model.navigate(to: page) }
        model.select(index)
    }

    /// Makes exactly one edit, without saving it.
    private func edit(_ model: EditorModel, _ page: UUID, _ index: Int, _ change: (inout TileDraft) -> Void) {
        go(model, page, index)
        var draft = model.draft
        change(&draft)
        model.draft = draft
    }

    private func unsaved(_ model: EditorModel, _ page: UUID, _ index: Int) -> TileDraft? {
        model.draftEntries.first { $0.page == page && $0.index == index }?.draft
    }

    /// The title as edited, whether it is saved or not, and whatever page is open.
    private func title(_ model: EditorModel, _ page: UUID, _ index: Int) -> String? {
        unsaved(model, page, index)?.title ?? model.layout.slots(page)[index]?.tile.title
    }

    private func savedTitle(_ store: BoardStore, _ page: UUID, _ index: Int) throws -> String? {
        try store.load().slots(page)[index]?.tile.title
    }

    private func setWritable(_ writable: Bool, _ url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: writable ? 0o700 : 0o500],
            ofItemAtPath: url.deletingLastPathComponent().path(percentEncoded: false)
        )
    }

    // MARK: Drafts and saving

    @Test func draftsOnSeveralPanelsAreRevertedAloneAndSavedTogether() throws {
        var setup = try fixture()
        let folder = try setup.board.createFolder(name: "공용")
        let (first, second) = (setup.first, setup.second)
        try using(setup.board) { model, store, url in
            let original = try Data(contentsOf: url)
            // The same slot everywhere, so that only the panel tells the drafts apart.
            edit(model, first, 1) { $0.title = "가" }
            edit(model, second, 1) { $0.title = "나" }
            edit(model, folder, 1) { $0.title = "다" }
            edit(model, first, 2) { $0.title = "버릴 입력" }
            #expect(model.draftEntries.count == 4 && Set(model.unsavedLocations).count == 4)
            #expect(try Data(contentsOf: url) == original)

            model.revertDraft()
            #expect(unsaved(model, first, 2) == nil && title(model, first, 2) == "처음 2")
            #expect(title(model, first, 1) == "가" && title(model, second, 1) == "나" && title(model, folder, 1) == "다")

            #expect(model.saveAll())
            #expect(model.draftEntries.isEmpty && model.unsavedLocations.isEmpty && !model.hasUnsavedInput)
            #expect(try savedTitle(store, first, 1) == "가")
            #expect(try savedTitle(store, second, 1) == "나")
            #expect(try savedTitle(store, folder, 1) == "다")
            #expect(try savedTitle(store, first, 2) == "처음 2")

            let reopened = EditorModel(store: BoardStore(url: url))
            #expect(reopened.layout == model.layout && !reopened.hasUnsavedInput)
            #expect(reopened.undoTitle == nil && reopened.redoTitle == nil)
        }
    }

    @Test func oneBadDraftOnAnotherPageSavesNothing() throws {
        let setup = try fixture()
        let (first, second) = (setup.first, setup.second)
        let preset = ClimatePreset(serverID: UUID(), climateID: "climate.a",
                                   item: HAPreset(entityID: "scene.cool", title: "냉방"))
        let cases: [(name: String, change: (inout TileDraft) -> Void)] = [
            ("긴 이름", { $0.title = String(repeating: "가", count: DeckSpec.maxTitleLength + 1) }),
            ("이름과 아이콘 없음", { $0.title = ""; $0.symbol = "" }),
            ("없는 다중 동작", { $0.action = .multi(UUID()) }),
            ("에어컨 폴더 밖의 프리셋", { $0.action = .preset(preset) }),
            ("말하기와 길게", { $0.action = .discord(DiscordBinding(.talk)); $0.longAction = .nextPage })
        ]
        for (name, change) in cases {
            try using(setup.board) { model, store, url in
                let original = try Data(contentsOf: url)
                edit(model, second, 3, change)
                let bad = try #require(unsaved(model, second, 3), "\(name)")
                edit(model, first, 1) { $0.title = "정상 1" }
                edit(model, first, 2) { $0.title = "정상 2" }

                #expect(!model.saveAll(), "\(name)")
                #expect(try Data(contentsOf: url) == original, "\(name)")
                #expect(model.layout == setup.board && !model.isProtected, "\(name)")
                #expect(unsaved(model, second, 3) == bad && model.unsavedLocations.count == 3, "\(name)")
                #expect(title(model, first, 1) == "정상 1" && title(model, first, 2) == "정상 2", "\(name)")

                go(model, second, 3)
                model.revertDraft()
                #expect(model.saveAll(), "\(name)")
                #expect(try savedTitle(store, first, 1) == "정상 1", "\(name)")
                #expect(try savedTitle(store, first, 2) == "정상 2", "\(name)")
                #expect(try savedTitle(store, second, 3) == "처음 3", "\(name)")
            }
        }
    }

    // AC-042, AC-044. Selecting the current page again need not change the inspector's scope.
    @Test func reopeningTheSameSlotKeepsAnUnfinishedChoice() throws {
        var setup = try fixture()
        try setup.board.set(key("원래 이름"), at: 0, on: setup.first)
        try using(setup.board) { model, store, url in
            let original = try Data(contentsOf: url)
            model.setIncomplete(true)
            model.navigate(to: setup.first)
            #expect(model.needsReview && !model.saveAll())
            model.draft.title = "새 이름"
            model.navigate(to: setup.first)
            model.saveDraft()
            #expect(!model.saveAll())
            #expect(try Data(contentsOf: url) == original)
            model.setIncomplete(false)
            #expect(model.saveAll())
            #expect(try savedTitle(store, setup.first, 0) == "새 이름")
            model.setIncomplete(true)
            model.activeProfile = .locked
            #expect(!model.needsReview)
        }
    }

    @Test func incompleteChoiceBlocksSavingUntilFinishedOrAbandoned() throws {
        let setup = try fixture()
        let (first, second) = (setup.first, setup.second)
        try using(setup.board) { model, store, url in
            let original = try Data(contentsOf: url)
            edit(model, first, 1) { $0.title = "완성" }
            model.setIncomplete(true)
            model.saveDraft()
            #expect(!model.saveAll())
            #expect(try Data(contentsOf: url) == original)
            #expect(model.unsavedLocations.count == 1 && title(model, first, 1) == "완성")
            model.setIncomplete(false)
            #expect(model.saveAll())
            #expect(try savedTitle(store, first, 1) == "완성")
        }
        // Leaving for another key or another page abandons only the choice.
        let departures: [@MainActor (EditorModel) -> Void] = [{ $0.select(7) }, { $0.navigate(to: second) }]
        for leave in departures {
            try using(setup.board) { model, store, url in
                let original = try Data(contentsOf: url)
                edit(model, first, 1) { $0.title = "남는 입력" }
                go(model, first, 8)
                model.setIncomplete(true)
                #expect(model.unsavedLocations.count == 2 && model.draftEntries.count == 1)
                #expect(!model.saveAll())
                #expect(try Data(contentsOf: url) == original)

                leave(model)
                #expect(model.unsavedLocations.count == 1 && title(model, first, 1) == "남는 입력")
                #expect(model.saveAll())
                #expect(try savedTitle(store, first, 1) == "남는 입력")
                #expect(try store.load().slots(first)[8] == nil)
            }
        }
    }

    @Test func savingAllWaitsForConsentToNewTiming() throws {
        var setup = try fixture()
        setup.board.usesCommonTiming = false
        let (first, second) = (setup.first, setup.second)
        try using(setup.board) { model, store, url in
            let original = try Data(contentsOf: url)
            edit(model, second, 3) { $0.action = .nextPage; $0.longAction = .previousPage }
            edit(model, first, 1) { $0.title = "함께" }

            #expect(!model.saveAll() && model.timingComparison != nil)
            #expect(!model.saveAll() && model.timingComparison != nil) // Asking again is not consent.
            #expect(try Data(contentsOf: url) == original)
            model.cancelTimingChange()
            model.confirmTimingChange()
            #expect(model.draftEntries.count == 2 && model.timingComparison == nil)
            #expect(try Data(contentsOf: url) == original)

            #expect(!model.saveAll())
            model.confirmTimingChange()
            #expect(model.unsavedLocations.isEmpty && !model.hasUnsavedInput)
            let saved = try store.load()
            #expect(saved.usesCommonTiming && saved.slots(second)[3]?.longAction == .previousPage)
            #expect(saved.slots(first)[1]?.tile.title == "함께")
        }
    }

    // MARK: Undo and redo

    /// Undoes or redoes to the end. Returns the keys of the first page that each step changed.
    private func run(_ model: EditorModel, redoing: Bool, on page: UUID) -> [[Int]] {
        let keys = [1, 2, 4]
        var steps: [[Int]] = []
        while (redoing ? model.redoTitle : model.undoTitle) != nil, steps.count < 10 {
            let before = keys.map { title(model, page, $0) }
            if redoing { model.redo() } else { model.undo() }
            let after = keys.map { title(model, page, $0) }
            steps.append(keys.indices.filter { before[$0] != after[$0] }.map { keys[$0] })
        }
        return steps
    }

    @Test func undoFollowsTheLatestEditOfEachKeyAcrossASave() throws {
        let setup = try fixture()
        let page = setup.first
        try using(setup.board) { model, store, url in
            edit(model, page, 1) { $0.title = "하나" }
            edit(model, page, 2) { $0.title = "둘" }
            edit(model, page, 1) { $0.title = "하나 더" }
            #expect(model.saveAll())
            let saved = try store.load()
            edit(model, page, 4) { $0.title = "넷" }

            // Unsaved input goes first, and leaves the file alone.
            model.undo()
            #expect(title(model, page, 4) == "처음 4" && model.draftEntries.isEmpty)
            #expect(try store.load() == saved)
            model.redo()
            #expect(title(model, page, 4) == "넷")
            #expect(try store.load() == saved)

            // The first edit of key 1 may be a step of its own, but only as the oldest one.
            let undone = run(model, redoing: false, on: page)
            #expect(Array(undone.prefix(3)) == [[4], [1], [2]])
            #expect(undone.count <= 4 && undone.dropFirst(3).allSatisfy { $0 == [1] })
            #expect(model.undoTitle == nil && model.draftEntries.isEmpty)
            #expect(try store.load() == setup.board)
            #expect(EditorModel(store: BoardStore(url: url)).layout == setup.board)

            let redone = run(model, redoing: true, on: page)
            #expect(redone == Array(undone.reversed()))
            #expect(model.redoTitle == nil)
            #expect(try store.load() == saved)
            #expect(title(model, page, 1) == "하나 더" && title(model, page, 2) == "둘")
            #expect(unsaved(model, page, 4)?.title == "넷") // Still not saved.
        }
    }

    @Test func undoReachesAPageThatIsNotOpenAndSurvivesReopening() throws {
        let setup = try fixture()
        let (first, second) = (setup.first, setup.second)
        try using(setup.board) { model, store, url in
            edit(model, first, 1) { $0.title = "앞" }
            edit(model, second, 3) { $0.title = "뒤" }
            #expect(model.saveAll())
            let saved = try store.load()
            go(model, first, 2)

            model.undo()
            let reopened = EditorModel(store: BoardStore(url: url))
            #expect(reopened.layout.slots(second)[3] == setup.board.slots(second)[3])
            #expect(reopened.layout.slots(first)[1]?.tile.title == "앞")
            model.undo()
            #expect(try store.load() == setup.board)
            model.redo()
            model.redo()
            #expect(try store.load() == saved)
            #expect(EditorModel(store: BoardStore(url: url)).layout == saved)
        }
    }

    @Test func newEditDiscardsRedo() throws {
        let setup = try fixture()
        let page = setup.first
        try using(setup.board) { model, store, _ in
            edit(model, page, 1) { $0.title = "취소할 저장" }
            #expect(model.saveAll())
            model.undo()
            #expect(model.redoTitle != nil)

            edit(model, page, 2) { $0.title = "새 입력" }
            #expect(model.redoTitle == nil)
            model.redo()
            #expect(title(model, page, 1) == "처음 1" && title(model, page, 2) == "새 입력")
            let unchanged = try store.load()
            #expect(unchanged == setup.board)
            #expect(model.saveAll())
            let saved = try store.load()
            #expect(saved.slots(page)[1]?.tile.title == "처음 1")
            #expect(saved.slots(page)[2]?.tile.title == "새 입력")
        }
    }

    // MARK: Blocked writes

    @Test func outsideChangeIsNeverOverwrittenBySavingAll() throws {
        let setup = try fixture()
        let (first, second) = (setup.first, setup.second)
        try using(setup.board) { model, store, _ in
            edit(model, first, 1) { $0.title = "내 입력" }
            edit(model, second, 3) { $0.title = "다른 쪽 입력" }
            var other = setup.board
            try other.set(key("외부"), at: 4, on: first)
            try store.save(other)

            #expect(!model.saveAll() && model.isProtected)
            #expect(try store.load() == other)
            #expect(model.draftEntries.count == 2 && title(model, second, 3) == "다른 쪽 입력")
            #expect(!model.saveAll()) // Still blocked, also when repeated.
            #expect(try store.load() == other)

            model.reload()
            #expect(!model.isProtected && model.layout == other && model.draftEntries.isEmpty)
            model.undo()
            model.redo()
            #expect(try store.load() == other)
        }
    }

    @Test func outsideChangeIsNeverOverwrittenByUndo() throws {
        let setup = try fixture()
        let page = setup.first
        try using(setup.board) { model, store, _ in
            edit(model, page, 1) { $0.title = "저장함" }
            #expect(model.saveAll())
            let saved = model.layout
            var other = saved
            try other.set(key("외부"), at: 4, on: page)
            try store.save(other)
            model.undo()
            #expect(model.isProtected && model.layout == saved)
            #expect(try store.load() == other)
            model.redo()
            #expect(try store.load() == other)
        }
    }

    @Test func lockedPreviewNeitherSavesNorUndoes() throws {
        let setup = try fixture()
        let page = setup.first
        try using(setup.board) { model, store, url in
            edit(model, page, 1) { $0.title = "저장함" }
            #expect(model.saveAll())
            edit(model, page, 2) { $0.title = "입력 중" }
            let before = model.layout, bytes = try Data(contentsOf: url)

            model.activeProfile = .locked
            #expect(!model.saveAll())
            model.undo()
            model.redo()
            #expect(model.layout == before)
            #expect(try Data(contentsOf: url) == bytes)

            model.activeProfile = .normal
            #expect(model.draftEntries.count == 1 && title(model, page, 2) == "입력 중")
            #expect(model.saveAll())
            #expect(try savedTitle(store, page, 2) == "입력 중")
        }
    }

    @Test func failedWritesKeepDraftsAndHistory() throws {
        let setup = try fixture()
        let (first, second) = (setup.first, setup.second)
        try using(setup.board) { model, store, url in
            defer { try? setWritable(true, url) } // Otherwise the folder could not be removed.
            edit(model, first, 1) { $0.title = "앞" }
            edit(model, second, 3) { $0.title = "뒤" }
            try setWritable(false, url)
            #expect(!model.saveAll() && !model.isProtected)
            #expect(model.draftEntries.count == 2 && model.layout == setup.board)
            try setWritable(true, url)
            #expect(model.saveAll())
            let saved = try store.load()

            try setWritable(false, url)
            model.undo()
            #expect(model.layout == saved && model.undoTitle != nil && !model.isProtected)
            try setWritable(true, url)
            #expect(try store.load() == saved)
            model.undo()
            model.undo()
            #expect(try store.load() == setup.board)
        }
    }

    // MARK: Lock permission

    /// A key that may control a light while locked, at 1 of the first page.
    private func permittedBoard() throws -> Board {
        var board = try fixture().board
        var light = Entry(tile: Tile(title: "조명", symbol: "star", colorIndex: 1), visible: true)
        light.action = .ha(HABinding(serverID: UUID(), entityID: "light.lamp", controlLocked: true))
        try board.set(light, at: 1, on: board.normalStart)
        return board
    }

    @Test func undoReturnsALockPermissionOnlyAfterConfirmation() throws {
        let board = try permittedBoard()
        try using(board) { model, store, _ in
            edit(model, board.normalStart, 1) { $0.ha?.controlLocked = false }
            #expect(model.saveAll())
            let withdrawn = try store.load()
            #expect(withdrawn.slots(board.normalStart)[1]?.ha?.controlLocked == false)

            model.undo()
            #expect(model.historyWarning != nil && model.layout == withdrawn)
            #expect(try store.load() == withdrawn)
            model.cancelHistory()
            #expect(model.historyWarning == nil && model.undoTitle != nil && model.layout == withdrawn)
            model.confirmHistory() // Nothing is pending anymore.
            #expect(try store.load() == withdrawn)

            model.undo()
            #expect(model.historyWarning != nil)
            model.confirmHistory()
            #expect(model.historyWarning == nil && model.layout == board)
            #expect(try store.load() == board)

            // Withdrawing the permission again needs no consent.
            model.redo()
            #expect(model.historyWarning == nil)
            #expect(try store.load() == withdrawn)
        }
    }

    @Test func confirmedPermissionDoesNotOverwriteAnOutsideChange() throws {
        let board = try permittedBoard()
        try using(board) { model, store, _ in
            edit(model, board.normalStart, 1) { $0.ha?.controlLocked = false }
            #expect(model.saveAll())
            model.undo()
            #expect(model.historyWarning != nil)
            var other = try store.load()
            try other.set(key("외부"), at: 4, on: board.normalStart)
            try store.save(other)
            model.confirmHistory()
            #expect(try store.load() == other)
            #expect(model.layout.slots(board.normalStart)[1]?.ha?.controlLocked == false)
        }
    }

    // MARK: Folders

    @Test func folderStaysWhileAnyDraftNeedsIt() throws {
        var setup = try fixture()
        let folder = try setup.board.createFolder(name: "연결 예정")
        let (first, second) = (setup.first, setup.second)
        let cases: [(name: String, page: UUID, change: (inout TileDraft) -> Void)] = [
            ("폴더 키", second, { $0.title = "열기"; $0.kind = .folder; $0.child = folder }),
            ("짧게", second, { $0.title = "열기"; $0.action = .folder(folder) }),
            ("길게", second, { $0.title = "열기"; $0.action = .nextPage; $0.longAction = .folder(folder) }),
            ("폴더 안의 입력", folder, { $0.title = "안쪽" })
        ]
        for (name, page, change) in cases {
            try using(setup.board) { model, store, url in
                let original = try Data(contentsOf: url)
                edit(model, page, 6, change)
                let draft = try #require(unsaved(model, page, 6), "\(name)")
                go(model, first, 1) // The draft is not on the open page.

                model.deleteFolder(folder)
                #expect(model.layout == setup.board && model.status.kind != .success, "\(name)")
                #expect(unsaved(model, page, 6) == draft, "\(name)")
                #expect(try Data(contentsOf: url) == original, "\(name)")

                go(model, page, 6)
                model.revertDraft()
                model.deleteFolder(folder)
                #expect(!model.layout.contains(folder), "\(name)")
                #expect(try !store.load().contains(folder), "\(name)")
            }
        }
    }
}
