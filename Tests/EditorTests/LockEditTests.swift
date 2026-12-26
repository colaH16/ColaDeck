import Combine
import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-049

/// Lock permissions as they pass through drafts, reviewed plans and history. No key is ever run.
@MainActor
struct LockEditTests {
    private final class Counter {
        var value = 0
    }

    private let server = UUID()

    private func key(_ title: String, visible: Bool = true, tap: KeyAction? = nil, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1), visible: visible)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func light(_ name: String, controlLocked: Bool = false) -> KeyAction {
        .ha(HABinding(serverID: server, entityID: "light.\(name)", controlLocked: controlLocked))
    }

    /// Two pages that may be shown while locked, each with a plain key at 5. The first one also has a
    /// light without any permission at 1, and nothing leads to the second.
    private func fixture() throws -> Board {
        var board = Board(first: [])
        _ = try board.addPage()
        for page in board.pages {
            try board.set(key("보임"), at: 5, on: page)
            try board.setPageLocked(page, enabled: true)
        }
        try board.set(key("조명", tap: light("a")), at: 1, on: board.pages[0])
        return board
    }

    /// `asked` counts the questions about newly opened pages, which are answered with `consents`.
    private func using(_ board: Board, consents: Bool = false,
                       _ check: (EditorModel, BoardStore, URL, Counter) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        try store.save(board)
        let asked = Counter()
        let model = EditorModel(store: store, confirmPageExposure: { _ in
            asked.value += 1
            return consents
        })
        try check(model, store, url, asked)
    }

    private func apply(_ plan: LockPlan, to model: EditorModel, unlocked: Bool = true) -> Bool {
        model.applyLockPlan(plan, unlocked: { unlocked })
    }

    private func previewFailure(_ model: EditorModel) -> String? {
        do {
            _ = try model.lockPreviewDraft()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: Preview of unsaved input

    @Test func previewIsWhatSaveAllWritesAndChangesNothing() throws {
        let board = try fixture()
        try using(board, consents: true) { (model, store, url, asked) throws in
            #expect(try model.lockPreviewDraft() == board)
            model.select(2)
            model.draft.title = "다음"
            model.draft.action = .nextPage
            model.draft.visible = true
            model.navigate(to: board.pages[1])
            model.select(3)
            model.draft.title = "둘째"

            let original = try Data(contentsOf: url)
            let status = model.status, payload = model.dragPayload(for: 0), undo = model.undoTitle
            let drafts = model.draftEntries.map { $0.draft }
            let changes = Counter()
            let watch = model.objectWillChange.sink { _ in changes.value += 1 }
            let preview = try model.lockPreviewDraft()
            watch.cancel()

            #expect(changes.value == 0 && asked.value == 0)
            #expect(model.layout == board && model.draftEntries.map { $0.draft } == drafts)
            #expect(model.page == board.pages[1] && model.selection == 3)
            #expect(model.status == status && model.undoTitle == undo)
            #expect(model.dragPayload(for: 0) == payload && model.diagnostic == nil)
            #expect(try Data(contentsOf: url) == original)
            #expect(preview.reachableLockedPages == Set(board.pages))

            #expect(model.saveAll() && asked.value == 1)
            #expect(model.layout == preview)
            #expect(try store.load() == preview)
        }
    }

    @Test func previewIncludesCommonTimingWithoutAsking() throws {
        var board = Board(first: [])
        board.usesCommonTiming = false
        try using(board) { model, _, _, _ in
            model.select(1)
            model.draft.title = "이동"
            model.draft.longAction = .nextPage
            let preview = try model.lockPreviewDraft()
            #expect(preview.usesCommonTiming && !model.layout.usesCommonTiming)
            #expect(model.timingComparison == nil && model.isDirty)
        }
    }

    @Test func previewNamesTheKeyThatCannotBeSaved() throws {
        var board = try fixture()
        let folder = try board.createFolder(name: "안")
        try using(board) { model, _, _, _ in
            model.navigate(to: folder)
            model.select(3)
            model.draft.title = String(repeating: "가", count: DeckSpec.maxTitleLength + 1)
            model.navigate(to: board.pages[1])
            let status = model.status
            let text = try #require(previewFailure(model))
            #expect(text.contains("폴더 ‘안’ · 4번") && text.contains(SaveBlock.titleTooLong(excess: 1).text))
            #expect(model.page == board.pages[1] && model.selection == 0 && model.status == status)
        }
        try using(board) { model, _, _, _ in
            model.select(2)
            #expect(!LockDraftOption(model).available)
            model.setIncomplete(true)
            #expect(model.draftEntries.isEmpty)
            #expect(LockDraftOption(model).available)
            #expect(LockDraftOption(model).title.contains("선택 중"))
            var preview = LockPreviewSession()
            preview.load(.draft, from: model)
            #expect(preview.failure?.contains("페이지 1 · 3번") == true)
            preview.load(.saved, from: model)
            #expect(preview.board == board && preview.failure == nil)
            #expect(previewFailure(model)?.contains("페이지 1 · 3번") == true)
            #expect(model.unsavedLocations == ["페이지 1 · 3번"])
        }
    }

    @Test func previewRefusesDraftsThatOnlyConflictTogether() throws {
        var board = Board(first: [])
        let first = try board.createFolder(name: "가"), second = try board.createFolder(name: "나")
        try using(board) { model, _, _, _ in
            for (page, target) in [(first, second), (second, first)] {
                model.navigate(to: page)
                model.select(2)
                model.draft.title = "열기"
                model.draft.action = .folder(target)
            }
            let status = model.status
            #expect(previewFailure(model)?.contains(" · 3번: ") == true)
            #expect(model.layout == board && model.draftEntries.count == 2 && model.status == status)
        }
    }

    @Test func previewRefusesAConflictingFile() throws {
        let board = try fixture()
        try using(board) { model, store, _, _ in
            var other = board
            _ = try other.addPage()
            try store.save(other)
            model.select(2)
            model.draft.title = "입력"
            #expect(!model.saveAll() && model.isProtected)
            #expect(previewFailure(model) == model.status.text)
        }
    }

    // MARK: Reviewed plans

    @Test func planIsSavedAsOneStep() throws {
        let board = try fixture()
        try using(board) { (model, store, _, _) throws in
            let input = LockInput(page: board.pages[0], index: 1, longPress: false)
            let plan = try LockPolicy.plan(.execute([input], true), in: board)
            #expect(apply(plan, to: model))
            #expect(model.layout == plan.after)
            #expect(model.layout.slots(input.page)[1]?.ha?.controlLocked == true)
            #expect(try store.load() == plan.after)

            model.undo() // Withdrawing the permission needs no consent, but giving it again does.
            #expect(model.historyWarning == nil && model.layout == board && model.undoTitle == nil)
            model.redo()
            #expect(model.historyWarning != nil && model.layout == board)
            model.confirmHistory()
            #expect(try store.load() == plan.after)
        }
    }

    @Test func reviewedPagesAreNotAskedAboutAgain() throws {
        var board = try fixture()
        try board.set(key("다음", visible: false, tap: .nextPage), at: 2, on: board.pages[0])
        try using(board) { model, _, _, asked in
            let plan = try LockPolicy.plan(.visible(board.pages[0], 2, true), in: board)
            #expect(apply(plan, to: model))
            #expect(asked.value == 0)
            #expect(model.layout.reachableLockedPages == Set(board.pages))
            model.undo()
            model.redo() // Undo and redo still ask, since the page opens again.
            #expect(model.historyWarning != nil && model.layout == board)
        }
    }

    @Test func outdatedOrForgedPlansChangeNothing() throws {
        let board = try fixture()
        try using(board) { model, _, url, _ in
            let original = try Data(contentsOf: url)
            let input = LockInput(page: board.pages[0], index: 1, longPress: false)
            let plan = try LockPolicy.plan(.execute([input], true), in: board)
            @MainActor func refuses(_ plan: LockPlan, unlocked: Bool = true) throws {
                #expect(!apply(plan, to: model, unlocked: unlocked))
                #expect(model.layout == board && !model.isProtected)
                #expect(try Data(contentsOf: url) == original)
            }
            var wider = plan.after
            try wider.set(key("더", tap: .nextPage), at: 2, on: board.pages[0])
            var older = board
            _ = try older.addPage()

            try refuses(plan, unlocked: false)
            try refuses(LockPlan(before: board, after: wider, change: plan.change, details: plan.details))
            try refuses(LockPlan(before: board, after: plan.after, change: plan.change, details: plan.details + ["다름"]))
            try refuses(LockPlan(before: older, after: plan.after, change: plan.change, details: plan.details))
            try refuses(LockPlan(before: board, after: board, change: plan.change, details: plan.details))
            #expect(model.undoTitle == nil)

            model.select(3)
            model.draft.title = "입력"
            try refuses(plan)
            #expect(model.draft.title == "입력")
            model.revertDraft()
            model.setIncomplete(true)
            try refuses(plan)
            model.setIncomplete(false)
            model.activeProfile = .locked
            try refuses(plan)
            model.activeProfile = .normal
            #expect(apply(plan, to: model))
        }
    }

    @Test func sessionIsCheckedAgainBeforeWriting() throws {
        let board = try fixture()
        try using(board) { (model, store, _, _) throws in
            let input = LockInput(page: board.pages[0], index: 1, longPress: false)
            let plan = try LockPolicy.plan(.home(input, true), in: board)
            let calls = Counter()
            let locked = model.applyLockPlan(plan, unlocked: {
                calls.value += 1
                return calls.value == 1
            })
            #expect(!locked && calls.value == 2 && model.layout == board && model.undoTitle == nil)
            #expect(try store.load() == board)

            // Input that arrives while the session is checked is not passed over either.
            calls.value = 0
            let interrupted = model.applyLockPlan(plan, unlocked: {
                calls.value += 1
                if calls.value == 2 { model.draft.title = "그사이" }
                return true
            })
            #expect(!interrupted && model.layout == board && model.draft.title == "그사이")
            model.revertDraft()

            #expect(apply(plan, to: model))
            #expect(model.layout.slots(input.page)[1]?.homeStatusLocked == true)
            #expect(model.layout.slots(input.page)[1]?.ha?.controlLocked == false)
        }
    }

    @Test func planNeverOverwritesAnOutsideChange() throws {
        let board = try fixture()
        try using(board) { (model, store, _, _) throws in
            let input = LockInput(page: board.pages[0], index: 1, longPress: false)
            let plan = try LockPolicy.plan(.execute([input], true), in: board)
            var other = board
            _ = try other.addPage()
            try store.save(other)
            #expect(!apply(plan, to: model))
            #expect(model.isProtected && model.layout == board)
            #expect(try store.load() == other)
        }
    }

    // MARK: Own state of an entity

    @Test func ownStatusEndsWithVisibilityAndTarget() throws {
        var board = try fixture()
        let page = board.pages[0]
        var entry = key("조명", tap: light("a"), long: light("b"))
        entry.homeStatusLocked = true
        entry.longHomeStatusLocked = true
        try board.set(entry, at: 1, on: page)

        func check(_ edit: (inout TileDraft) -> Void, keeps tap: Bool, _ long: Bool) throws {
            try using(board, consents: true) { model, _, _, _ in
                model.select(1)
                #expect(model.draft.homeStatusLocked && model.draft.longHomeStatusLocked)
                edit(&model.draft)
                #expect(model.draft.homeStatusLocked == tap && model.draft.longHomeStatusLocked == long)
                #expect(model.saveAll())
                let saved = model.layout.slots(page)[1]
                #expect(saved?.homeStatusLocked == tap && saved?.longHomeStatusLocked == long)
            }
        }
        try check({ $0.title = "이름" }, keeps: true, true)
        try check({ $0.ha?.controlLocked = true }, keeps: true, true)
        try check({ $0.visible = false }, keeps: false, false)
        try check({ $0.action = light("c") }, keeps: false, true)
        try check({ $0.longAction = .nextPage }, keeps: true, false)
        try check({ $0.action = nil }, keeps: false, true)
        // Trading the gestures gives neither of them the permission of the other.
        try check({ (draft: inout TileDraft) in swap(&draft.action, &draft.longAction) }, keeps: false, false)
    }

    @Test func ownStatusIsNeverGivenUnasked() throws {
        try using(try fixture()) { model, _, _, _ in
            model.select(1)
            model.draft.ha?.controlLocked = true
            #expect(!model.draft.homeStatusLocked && !model.draft.longHomeStatusLocked)
            model.draft.homeStatusLocked = true
            #expect(model.draft.homeStatusLocked)
            model.draft.visible = false
            model.draft.visible = true
            #expect(!model.draft.homeStatusLocked)
            model.draft.longHomeStatusLocked = true // There is no long press.
            #expect(!model.draft.longHomeStatusLocked)
        }
    }

    @Test func restoredInputsKeepOwnStatusOnlyWhileVisible() throws {
        var board = try fixture()
        var entry = key("조명", tap: light("a"))
        entry.homeStatusLocked = true
        try board.set(entry, at: 1, on: board.pages[0])
        for hides in [false, true] {
            try using(board) { model, _, _, _ in
                model.select(1)
                model.removeInputs()
                #expect(!model.draft.homeStatusLocked)
                if hides {
                    model.draft.visible = false
                    model.draft.visible = true
                }
                model.restoreInputs(of: .press)
                #expect(model.draft.ha?.entityID == "light.a" && model.draft.homeStatusLocked == !hides)
            }
        }
    }

    // MARK: History

    @Test func undoAsksBeforeOwnStatusReturns() throws {
        var board = try fixture()
        let page = board.pages[0]
        var entry = key("조명", tap: light("a"))
        entry.homeStatusLocked = true
        try board.set(entry, at: 1, on: page)
        try using(board) { (model, store, _, _) throws in
            model.select(1)
            model.draft.homeStatusLocked = false
            model.saveDraft()
            let withdrawn = model.layout
            #expect(withdrawn.slots(page)[1]?.homeStatusLocked == false)
            model.undo()
            #expect(model.historyWarning != nil && model.layout == withdrawn)
            model.confirmHistory()
            #expect(try store.load() == board)
        }
    }

    @Test func permissionsCountForEachKeyAndGesture() throws {
        let board = try fixture()
        let page = board.pages[0]
        func setting(_ entries: [Entry]) throws -> Board {
            var next = board
            for (offset, entry) in entries.enumerated() { try next.set(entry, at: offset + 1, on: page) }
            return next
        }
        func shown(_ entry: Entry) -> Entry {
            var entry = entry
            entry.homeStatusLocked = true
            return entry
        }
        func widens(_ current: Board, to restored: Board) -> Bool {
            LockGrants(restored).exceeds(LockGrants(current))
        }

        // As many permissions as before, but on the other key.
        let plain = [key("하나", tap: light("a")), key("둘", tap: light("a"))]
        let control = [key("하나", tap: light("a", controlLocked: true)), key("둘", tap: light("a", controlLocked: true))]
        for given in [control, plain.map(shown)] {
            let first = try setting([given[0], plain[1]]), second = try setting([plain[0], given[1]])
            #expect(widens(first, to: second) && widens(second, to: first))
            // A key takes its own permissions along, whether it trades places or moves.
            var swapped = first
            try swapped.swapSlots(1, 2, on: page)
            #expect(!widens(first, to: swapped) && !widens(swapped, to: first))
            var moved = first
            try moved.move(from: 1, to: 8, on: page)
            #expect(!widens(first, to: moved) && !widens(moved, to: first))
        }

        // The same light by the other gesture.
        var tap = key("키", tap: light("a"), long: light("a")), long = tap
        tap.homeStatusLocked = true
        long.longHomeStatusLocked = true
        let byTap = try setting([tap]), byLong = try setting([long])
        #expect(widens(byTap, to: byLong) && widens(byLong, to: byTap))
    }
}
