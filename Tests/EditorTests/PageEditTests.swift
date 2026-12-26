import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-043, AC-045, AC-048

/// Naming, ordering, locking and deleting pages through the model. The consent is always a fake.
@MainActor
struct PageEditTests {
    @MainActor
    private final class Consent {
        var isGiven = true
        var asked: [[String]] = []
        /// Runs while the question is open.
        var meanwhile: (() -> Void)?

        func ask(_ labels: [String]) -> Bool {
            asked.append(labels)
            meanwhile?()
            return isGiven
        }
    }

    private func key(_ title: String, tap: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1), visible: true)
        entry.action = tap
        return entry
    }

    /// Pages with a visible key at 5 each. The first of the `shown` ones is the locked start page.
    private func pages(_ count: Int, shown: [Int] = []) throws -> Board {
        var board = Board(first: [])
        for _ in 1..<count { _ = try board.addPage() }
        for (index, page) in board.pages.enumerated() {
            try board.set(key("보임"), at: 5, on: page)
            try board.setPageLocked(page, enabled: shown.contains(index))
        }
        if let first = shown.first { try board.setStart(board.pages[first], locked: true) }
        return board
    }

    /// The same with a key at 1 on the first page that leads to the next one.
    private func linkedPages(_ count: Int, shown: [Int]) throws -> Board {
        var board = try pages(count, shown: shown)
        try board.set(key("다음", tap: .nextPage), at: 1, on: board.pages[0])
        return board
    }

    private func using(_ board: Board, _ check: (EditorModel, BoardStore, Consent) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(board)
        let consent = Consent()
        try check(EditorModel(store: store, confirmPageExposure: { consent.ask($0) }), store, consent)
    }

    private func enter(_ model: EditorModel, _ index: Int, _ action: KeyAction) {
        model.select(index)
        model.draft.title = "이동"
        model.draft.visible = true
        model.draft.action = action
    }

    // MARK: Edits

    @Test func eachPageEditIsSavedAndIsOneStep() throws {
        try using(try pages(3)) { (model, store, consent) throws in
            let ids = model.layout.pages
            model.navigate(to: ids[1])
            model.select(4)
            #expect(model.renamePage(ids[1], to: "업무"))
            #expect(model.layout.pageName(ids[1]) == "업무" && model.pageLabel == "업무")
            #expect(try store.load() == model.layout)
            #expect(model.movePage(ids[2], to: 0))
            #expect(model.layout.pages == [ids[2], ids[0], ids[1]])
            #expect(model.page == ids[1] && model.selection == 4)
            #expect(try store.load() == model.layout)

            model.undo()
            #expect(model.layout.pages == ids && model.layout.pageName(ids[1]) == "업무")
            model.undo()
            #expect(model.layout.pageName(ids[1]) == nil && model.undoTitle == nil)
            model.redo()
            model.redo()
            #expect(model.layout.pages.first == ids[2] && model.pageLabel == "업무")
            #expect(model.page == ids[1] && model.selection == 4)
            #expect(try store.load() == model.layout)
            #expect(consent.asked.isEmpty)
        }
    }

    @Test func unsavedInputSurvivesPageEdits() throws {
        try using(try pages(3)) { model, _, _ in
            let ids = model.layout.pages
            model.navigate(to: ids[1])
            model.select(4)
            model.draft.title = "입력"
            #expect(model.movePage(ids[1], to: 2))
            #expect(model.deletePage(ids[2], expected: model.layout))
            #expect(model.page == ids[1] && model.selection == 4 && model.draft.title == "입력")
            model.undo() // Unsaved input comes first.
            #expect(!model.hasUnsavedInput && model.layout.pages == [ids[0], ids[1]])
            model.undo()
            model.undo()
            #expect(model.layout.pages == ids)
        }
    }

    @Test func undoKeepsAPageWithAnUnfinishedChoice() throws {
        try using(try pages(1)) { model, _, _ in
            let first = model.page
            model.addPage()
            let added = model.page
            model.setIncomplete(true)
            model.undo()
            #expect(model.layout.pages == [first, added] && model.page == added && model.status.kind == .warning)
            model.setIncomplete(false)
            model.undo()
            #expect(model.layout.pages == [first] && model.page == first)
            model.redo()
            #expect(model.layout.pages == [first, added] && model.page == added)
        }
    }

    // MARK: Deleting

    @Test func startsAndTheLastPageStay() throws {
        try using(try pages(1)) { model, _, _ in
            #expect(model.pageDeletionBlocks(model.page).contains { $0.contains("마지막 페이지") })
            #expect(!model.deletePage(model.page, expected: model.layout))
        }
        try using(try pages(3, shown: [1])) { model, _, _ in
            let board = model.layout
            #expect(model.pageDeletionBlocks(board.pages[0]).contains { $0.contains("일반 시작") })
            #expect(model.pageDeletionBlocks(board.pages[1]).contains { $0.contains("잠금 시작") })
            #expect(!model.deletePage(board.pages[0], expected: board) && !model.deletePage(board.pages[1], expected: board))
            #expect(model.layout == board && model.pageDeletionBlocks(board.pages[2]).isEmpty)
        }
    }

    @Test func everyMultiActionThatOpensThePageKeepsIt() throws {
        var board = try pages(2)
        let target = board.pages[1]
        func list(_ name: String) -> MultiAction {
            MultiAction(name: name, steps: [MultiStep(command: .delay(1)), MultiStep(command: .page(target))])
        }
        let used = list("사용"), unused = list("미사용")
        try board.saveMulti(used)
        try board.saveMulti(unused)
        try board.set(key("실행", tap: .multi(used.id)), at: 3, on: board.pages[0])
        try using(board) { (model, store, _) throws in
            model.select(7)
            model.draft.title = "초안"
            model.draft.longAction = .multi(unused.id)
            let blocks = model.pageDeletionBlocks(target)
            #expect(blocks.count == 3)
            #expect(blocks.contains { $0.contains("‘사용’ 2단계") && $0.contains("4번") })
            #expect(blocks.contains { $0.contains("‘미사용’") && $0.contains("할당된 키 없음") })
            #expect(blocks.contains { $0.contains("저장 안 됨") && $0.contains("8번") && $0.contains("길게") })
            #expect(!model.deletePage(target, expected: model.layout))
            #expect(model.status.text.contains("‘미사용’"))
            #expect(model.layout == board)
            #expect(try store.load() == board)
        }
    }

    @Test func inputAndStaleReviewsBlockDeletion() throws {
        try using(try pages(3)) { (model, store, _) throws in
            let ids = model.layout.pages
            model.navigate(to: ids[1])
            model.select(4)
            model.draft.title = "입력"
            #expect(!model.deletePage(ids[1], expected: model.layout) && model.draft.title == "입력")
            model.revertDraft()
            model.setIncomplete(true)
            #expect(!model.deletePage(ids[1], expected: model.layout))
            model.setIncomplete(false)

            let reviewed = model.layout
            #expect(model.renamePage(ids[1], to: "새 이름"))
            #expect(!model.deletePage(ids[1], expected: reviewed) && model.layout.contains(ids[1]))

            let before = model.layout
            #expect(model.deletePage(ids[1], expected: before))
            #expect(!model.layout.contains(ids[1]) && model.page == ids[0])
            #expect(try store.load() == model.layout)
            model.undo()
            #expect(model.layout == before && model.page == ids[1] && model.selection == 4)
            #expect(try store.load() == before)
        }
    }

    @Test func deletingThePageBehindAFolderLeavesNoDeadRoute() throws {
        var board = try pages(2)
        let folder = try board.createFolder(name: "안")
        try using(board) { model, _, _ in
            let ids = model.layout.pages
            model.navigate(to: ids[1])
            model.navigate(to: folder)
            #expect(model.page == folder && model.canGoBack)
            #expect(model.deletePage(ids[1], expected: model.layout))
            #expect(model.page == ids[0] && !model.canGoBack && model.layout.contains(folder))
        }
    }

    // MARK: Consent

    @Test func savingAPageKeyAsksForThePagesItOpens() throws {
        try using(try pages(3, shown: [0, 1, 2])) { (model, store, consent) throws in
            let board = model.layout, ids = board.pages
            #expect(board.reachableLockedPages == [ids[0]])
            enter(model, 1, .nextPage)
            consent.isGiven = false
            model.saveDraft()
            #expect(consent.asked == [[board.pageLabel(ids[1])]])
            #expect(model.isDirty && model.layout == board)
            #expect(try store.load() == board)

            // Saving everything asks once, for all of it.
            enter(model, 2, .previousPage)
            consent.isGiven = true
            consent.asked = []
            #expect(model.saveAll())
            #expect(consent.asked == [[board.pageLabel(ids[1]), board.pageLabel(ids[2])]])
            #expect(model.layout.reachableLockedPages == Set(ids))
            #expect(try store.load() == model.layout)
        }
    }

    @Test func movingAPageAsksIfAnotherOneOpens() throws {
        try using(try linkedPages(3, shown: [0, 1, 2])) { model, _, consent in
            let board = model.layout, ids = board.pages
            consent.isGiven = false
            #expect(!model.movePage(ids[2], to: 1))
            #expect(consent.asked.count == 1 && model.layout == board && model.undoTitle == nil)
            consent.isGiven = true
            #expect(model.movePage(ids[2], to: 1))
            #expect(consent.asked.last == [model.label(for: ids[2])])
        }
    }

    @Test func startsAndSwitchesAskOnlyForMore() throws {
        try using(try pages(2, shown: [0, 1])) { model, _, consent in
            let ids = model.layout.pages
            #expect(model.setLockedStart(ids[1]))
            #expect(consent.asked == [[model.label(for: ids[1])]])
            #expect(model.setLockedStart(nil))
            #expect(consent.asked.count == 1)
            #expect(model.layout.activeLockedStart == nil && model.layout.lockedPages == ids)

            consent.isGiven = false
            model.setStart(ids[0], locked: true)
            #expect(!model.setLockedStart(ids[0]))
            #expect(consent.asked.count == 3 && model.layout.activeLockedStart == nil)
            consent.isGiven = true
            #expect(model.setLockedStart(ids[0]))
            #expect(model.setPageLocked(ids[0], enabled: false))
            #expect(consent.asked.count == 4)
            #expect(model.layout.activeLockedStart == nil && model.layout.lockedPages == [ids[1]])
        }
    }

    @Test func folderLinksThatLeadToAPageAsk() throws {
        var board = try pages(2, shown: [0, 1])
        let folder = try board.createFolder(name: "안")
        try board.set(key("다음", tap: .nextPage), at: 1, on: folder)
        let start = board.pages[0], other = board.pages[1], opener = key("열기", tap: .folder(folder))
        try using(board) { model, _, consent in
            consent.isGiven = false
            let link: (inout Board) throws -> Void = { try $0.set(opener, at: 2, on: start) }
            let isRefused = !model.applyFolderLinks(expected: model.layout, change: link)
            #expect(isRefused && model.layout == board)
            #expect(consent.asked == [[model.label(for: other)]])
            consent.isGiven = true
            let isApplied = model.applyFolderLinks(expected: model.layout, change: link)
            #expect(isApplied && model.layout.reachableLockedPages.contains(other))
        }
    }

    @Test func withoutAConsentClosureNothingOpens() throws {
        try using(try pages(2, shown: [0, 1])) { _, store, _ in
            let model = EditorModel(store: store), board = model.layout
            #expect(!model.setLockedStart(board.pages[1]) && model.layout == board)
        }
    }

    @Test func changesWhileAskingCancelTheSave() throws {
        let changes: [@MainActor (EditorModel) -> Void] = [
            { $0.draft.title = "바뀜" },
            { $0.select(9) },
            { $0.navigate(to: $0.layout.pages[1]) },
            { $0.activeProfile = .locked },
            { $0.reload() },
        ]
        for change in changes {
            try using(try pages(2, shown: [0, 1])) { (model, store, consent) throws in
                let board = model.layout
                consent.meanwhile = { change(model) }
                #expect(!model.setLockedStart(board.pages[1]))
                #expect(consent.asked.count == 1 && model.layout == board)
                #expect(try store.load() == board)
            }
        }
    }

    @Test func noOtherEditIsSavedWhileAsking() throws {
        try using(try pages(2, shown: [0, 1])) { model, _, consent in
            let ids = model.layout.pages
            #expect(model.renamePage(ids[0], to: "처음"))
            var results: [Bool] = []
            consent.meanwhile = {
                results.append(model.renamePage(ids[0], to: "끼어듦"))
                results.append(model.setLockedStart(nil))
                model.undo()
            }
            #expect(model.setLockedStart(ids[1]))
            #expect(results == [false, false] && consent.asked.count == 1)
            #expect(model.layout.pageName(ids[0]) == "처음" && model.layout.activeLockedStart == ids[1])
        }
    }

    // MARK: Lock settings while saving everything

    /// Adds a hidden key at 6 to every page of `pages`, next to the visible one at 5.
    private func swappablePages(_ count: Int, shown: [Int] = []) throws -> Board {
        var board = try pages(count, shown: shown)
        var hidden = key("숨김")
        hidden.visible = false
        for page in board.pages { try board.set(hidden, at: 6, on: page) }
        return board
    }

    private func show(_ model: EditorModel, _ index: Int, _ visible: Bool) {
        model.select(index)
        model.draft.visible = visible
    }

    @Test func swappingTheOnlyVisibleKeyKeepsTheLockedStart() throws {
        for hidesFirst in [true, false] {
            try using(try swappablePages(1, shown: [0])) { (model, store, consent) throws in
                let first = model.page
                for index in hidesFirst ? [5, 6] : [6, 5] { show(model, index, index == 6) }
                #expect(model.saveAll())
                #expect(model.layout.activeLockedStart == first && model.layout.lockedPages == [first])
                #expect(model.layout.slots(first, locked: true).map { $0 != nil } == (0..<15).map { $0 == 6 })
                #expect(try store.load() == model.layout)
                #expect(consent.asked.isEmpty)
            }
        }
    }

    @Test func undoingASwapNeverReopensThePageUnasked() throws {
        let board = try swappablePages(1, shown: [0])
        try using(board) { (model, store, _) throws in
            let first = model.page
            show(model, 5, false)
            show(model, 6, true)
            enter(model, 7, .nextPage)
            model.draft.visible = false
            #expect(model.saveAll())
            let saved = model.layout

            model.undo() // Only the last key, so the page stays on.
            #expect(model.historyWarning == nil && model.layout.activeLockedStart == first)
            model.undo()
            #expect(model.historyWarning == nil && model.layout.activeLockedStart == nil)
            #expect(model.layout.lockedPages.isEmpty)
            model.undo()
            #expect(model.historyWarning != nil && model.layout.lockedPages.isEmpty)
            model.confirmHistory()
            #expect(model.layout == board)
            #expect(try store.load() == board)

            model.redo()
            #expect(model.historyWarning == nil && model.layout.lockedPages.isEmpty)
            model.redo()
            #expect(model.historyWarning != nil && model.layout.lockedPages.isEmpty)
            model.confirmHistory()
            model.redo()
            #expect(model.historyWarning == nil && model.layout == saved)
            #expect(try store.load() == saved)
        }
    }

    @Test func swapsOnSeveralPagesKeepTheSameStart() throws {
        for hasStart in [true, false] {
            var board = try swappablePages(2, shown: [0, 1])
            if !hasStart { try board.setLockedStart(nil) }
            try using(board) { model, _, consent in
                let ids = model.layout.pages
                for id in ids {
                    model.navigate(to: id)
                    show(model, 5, false)
                }
                for id in ids.reversed() {
                    model.navigate(to: id)
                    show(model, 6, true)
                }
                #expect(model.saveAll())
                #expect(model.layout.lockedPages == ids)
                #expect(model.layout.activeLockedStart == (hasStart ? ids[0] : nil))
                #expect(consent.asked.isEmpty)
            }
        }
    }

    @Test func swappingKeysInAFolderKeepsItsPage() throws {
        var board = Board(first: [])
        let page = board.pages[0], folder = try board.createFolder(name: "안")
        var hidden = key("숨김")
        hidden.visible = false
        try board.set(key("보임"), at: 1, on: folder)
        try board.set(hidden, at: 2, on: folder)
        var opener = Entry(tile: Tile(title: "열기", symbol: "folder.fill", colorIndex: 0), kind: .folder)
        opener.child = folder
        try board.set(opener, at: 3, on: page)
        try board.setPageLocked(page, enabled: true)
        try using(board) { (model, store, consent) throws in
            model.navigate(to: folder)
            show(model, 1, false)
            show(model, 2, true)
            #expect(model.saveAll())
            #expect(model.layout.activeLockedStart == page && model.layout.lockedPages == [page])
            #expect(model.layout.slots(page, locked: true)[3] != nil)
            #expect(model.layout.slots(folder, locked: true)[2] != nil)
            #expect(try store.load() == model.layout)
            #expect(consent.asked.isEmpty)
        }
    }

    @Test func pagesThatWereOffStayOff() throws {
        try using(try swappablePages(1)) { model, _, _ in
            show(model, 5, false)
            show(model, 6, true)
            #expect(model.saveAll())
            #expect(model.layout.lockedPages.isEmpty && model.layout.activeLockedStart == nil)
        }
        // Lost in an earlier save, the setting does not come back with the next one.
        try using(try swappablePages(1, shown: [0])) { model, _, _ in
            show(model, 5, false)
            #expect(model.saveAll())
            #expect(model.layout.lockedPages.isEmpty && model.layout.activeLockedStart == nil)
            show(model, 6, true)
            #expect(model.saveAll())
            #expect(model.layout.lockedPages.isEmpty && model.layout.activeLockedStart == nil)
        }
    }

    @Test func swapsStillAskForPagesTheyOpen() throws {
        let board = try swappablePages(2, shown: [0, 1])
        try using(board) { (model, store, consent) throws in
            let ids = model.layout.pages
            show(model, 5, false)
            enter(model, 6, .nextPage)
            consent.isGiven = false
            #expect(!model.saveAll())
            #expect(consent.asked == [[board.pageLabel(ids[1])]])
            #expect(model.layout == board && model.draftEntries.count == 2)
            #expect(try store.load() == board)
            consent.isGiven = true
            #expect(model.saveAll())
            #expect(model.layout.activeLockedStart == ids[0] && model.layout.reachableLockedPages == Set(ids))
        }
    }

    // MARK: Consent after new timing

    @MainActor
    private final class QuitAnswers {
        var duringTiming: (() -> Void)?
        private(set) var timings = 0
        private(set) var reports: [String] = []

        var quitGuard: QuitGuard {
            QuitGuard(ask: { _ in .saveAll },
                      confirmTiming: { _ in
                          self.timings += 1
                          self.duringTiming?()
                          return true
                      },
                      report: { self.reports.append($0) })
        }
    }

    /// A board with the old delays, where a new key at 1 opens the second page and needs the new timing.
    private func usingLegacyTiming(_ check: (EditorModel, BoardStore, Consent, Board) throws -> Void) throws {
        var board = try pages(2, shown: [0, 1])
        board.usesCommonTiming = false
        try using(board) { model, store, consent in
            enter(model, 1, .nextPage)
            model.draft.longAction = .previousPage
            try check(model, store, consent, board)
        }
    }

    @Test func refusedPagesDoNotAskForTheTimingAgain() throws {
        try usingLegacyTiming { (model, store, consent, board) throws in
            let session = EditorSession(), draft = model.draft
            consent.isGiven = false
            session.saveAll(in: model)
            #expect(model.timingComparison != nil && consent.asked.isEmpty)
            session.confirmTiming(in: model)
            #expect(consent.asked.count == 1 && model.timingComparison == nil)
            #expect(session.sheet(for: model) == .review(.check))
            #expect(session.failure == model.status.text && model.status.text.contains("저장을 취소했습니다"))
            #expect(model.draft == draft && model.layout == board)
            #expect(try store.load() == board)

            consent.isGiven = true
            session.saveAll(in: model)
            session.confirmTiming(in: model)
            #expect(session.sheet(for: model) == nil && !model.needsReview)
            #expect(model.layout.usesCommonTiming && consent.asked.count == 2)
        }
    }

    @Test func refusedPagesCancelQuittingAfterOneQuestionEach() throws {
        try usingLegacyTiming { (model, store, consent, board) throws in
            let answers = QuitAnswers(), draft = model.draft
            consent.isGiven = false
            #expect(!answers.quitGuard.allowsQuit(model))
            #expect(answers.timings == 1 && consent.asked.count == 1)
            #expect(answers.reports == [model.status.text] && model.status.text.contains("저장을 취소했습니다"))
            #expect(model.draft == draft && model.timingComparison == nil)
            #expect(try store.load() == board)
        }
    }

    @Test func inputChangedDuringTheTimingIsComparedAgain() throws {
        try usingLegacyTiming { (model, _, consent, _) throws in
            let answers = QuitAnswers()
            answers.duringTiming = { model.draft.title = "바뀜" }
            #expect(answers.quitGuard.allowsQuit(model))
            #expect(answers.timings == 2 && consent.asked.count == 1 && answers.reports.isEmpty)
            #expect(model.tile(at: 1)?.title == "바뀜")
        }
    }

    // MARK: History and preview

    @Test func previewHidesWhereAFolderIsUsed() throws {
        var board = try pages(2, shown: [0])
        let folder = try board.createFolder(name: "안")
        try board.set(key("보임"), at: 1, on: folder)
        for page in board.pages { try board.set(key("열기", tap: .folder(folder)), at: 2, on: page) }
        try using(board) { model, _, _ in
            #expect(model.openFolderUsage == [])
            model.navigate(to: folder)
            #expect(model.openFolderUsage?.count == 2)
            model.activeProfile = .locked
            model.follow(2)
            #expect(model.page == folder && model.openFolderUsage == nil)
            model.activeProfile = .normal
            model.navigate(to: folder)
            #expect(model.openFolderUsage?.count == 2)
        }
    }

    @Test func historyNamesReopenedPagesAndAsksOnlyOnce() throws {
        try using(try linkedPages(2, shown: [0, 1])) { (model, store, consent) throws in
            let board = model.layout, other = board.pages[1]
            #expect(model.setPageLocked(other, enabled: false))
            let closed = model.layout
            model.undo()
            #expect(model.historyWarning?.contains(board.pageLabel(other)) == true && model.layout == closed)
            model.cancelHistory()
            #expect(try store.load() == closed)
            model.undo()
            model.confirmHistory()
            #expect(model.layout == board && consent.asked.isEmpty)
            model.redo() // Closing it again adds nothing.
            #expect(model.historyWarning == nil && model.layout == closed)
        }
    }

    @Test func historyFollowsOnlyShownPages() throws {
        // The next page is off, so the key leads past it.
        let board = try linkedPages(3, shown: [0, 2])
        #expect(board.reachableLockedPages == [board.pages[0], board.pages[2]])
        var plain = board
        try plain.set(key("다음"), at: 1, on: board.pages[0])
        #expect(LockGrants(board).panels(exceeding: LockGrants(plain)) == [board.pages[2]])
        #expect(!LockGrants(plain).exceeds(LockGrants(board)))
    }

    @Test func previewOpensOnlyWhatTheLockScreenReaches() throws {
        try using(try linkedPages(3, shown: [0, 1, 2])) { model, _, _ in
            let ids = model.layout.pages
            model.activeProfile = .locked
            #expect(model.page == ids[0] && model.occupiedCount == 2)
            model.navigate(to: ids[2])
            #expect(model.page == ids[0])
            model.follow(1)
            #expect(model.page == ids[1])
            model.navigate(to: ids[0])
            #expect(model.page == ids[0])
            #expect(!model.renamePage(ids[0], to: "금지") && model.layout.pageName(ids[0]) == nil)

            model.activeProfile = .normal
            #expect(model.setLockedStart(nil))
            model.activeProfile = .locked
            #expect(model.occupiedCount == 0)
            for id in ids {
                model.navigate(to: id)
                #expect(model.occupiedCount == 0)
            }
        }
    }
}
