import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-043, AC-048

/// What the page manager and the page menu offer, without any window.
@MainActor
struct PageManagerTests {
    /// Three pages, each with one visible key to the next page, all shown while locked from the first.
    private func threePages() throws -> Board {
        var board = Board(first: [])
        _ = try board.addPage()
        _ = try board.addPage()
        for page in board.pages {
            var key = Entry(tile: Tile(title: "다음", symbol: "star", colorIndex: 0), visible: true)
            key.action = .nextPage
            try board.set(key, at: 0, on: page)
            if !board.lockedPages.contains(page) { try board.setPageLocked(page, enabled: true) }
        }
        try board.setLockedStart(board.pages[0])
        return board
    }

    private func usingModel(_ board: Board, _ check: (EditorModel) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(board)
        try check(EditorModel(store: store, confirmPageExposure: { _ in true }))
    }

    @Test func labelsUseNamesAndRejectAmbiguity() throws {
        var board = try threePages()
        let pages = board.pages
        try board.renamePage(pages[0], to: "회의")
        #expect(pages.map { BoardPlace.label(for: $0, in: board) } == ["회의", "페이지 2", "페이지 3"])
        #expect(BoardPlace.location(of: 1, on: pages[0], in: board) == "회의 · 2번")

        #expect(throws: BoardError.duplicatePageName) { try board.renamePage(pages[1], to: "회의") }
        #expect(throws: BoardError.reservedPageName) { try board.renamePage(pages[1], to: "페이지 3") }
        #expect(BoardPlace.label(for: pages[1], in: board) == "페이지 2")
    }

    @Test func routesFollowTheOrderAndSkipHiddenPages() throws {
        var board = try threePages()
        let (a, b, c) = (board.pages[0], board.pages[1], board.pages[2])
        #expect(PagePlan.route(of: a, in: board, locked: false) == PageRoute(previous: c, next: b))
        try board.movePage(c, to: 1)
        for locked in [false, true] {
            #expect(PagePlan.route(of: a, in: board, locked: locked) == PageRoute(previous: b, next: c))
        }
        try board.setPageLocked(b, enabled: false)
        #expect(PagePlan.route(of: a, in: board, locked: true) == PageRoute(previous: c, next: c))
        #expect(PagePlan.route(of: b, in: board, locked: true) == nil)
        #expect(PagePlan.route(of: b, in: board, locked: false) == PageRoute(previous: c, next: a))
    }

    @Test func droppedRowsGetTheirFinalIndex() {
        #expect(PagePlan.finalIndex(from: 0, toGap: 3) == 2)
        #expect(PagePlan.finalIndex(from: 2, toGap: 0) == 0)
        #expect(PagePlan.finalIndex(from: 1, toGap: 1) == 1)
        #expect(PagePlan.finalIndex(from: 1, toGap: 2) == 1)
    }

    @Test func emptyPagesCannotBeShownAndWarnAboutTheirExit() throws {
        var board = try threePages()
        let empty = try board.addPage()
        #expect(!PagePlan.canSwitchLock(empty, in: board))
        #expect(!PagePlan.eligible(in: board).contains(empty))
        #expect(PagePlan.notes(for: empty, in: board) == [.noExit])
        #expect(PagePlan.canSwitchLock(board.pages[0], in: board))
        #expect(PagePlan.notes(for: board.pages[0], in: board).isEmpty)
    }

    @Test func unreachableAndDeadEndPagesOnlyWarn() throws {
        var board = try threePages()
        let (a, b) = (board.pages[0], board.pages[1])
        try board.set(Entry(tile: Tile(title: "표시", symbol: "star", colorIndex: 0), visible: true), at: 0, on: a)
        #expect(PagePlan.notes(for: a, in: board) == [.noExit, .noLockedExit])
        #expect(PagePlan.notes(for: b, in: board) == [.unreachable])
        #expect(PagePlan.eligible(in: board).contains(b))
    }

    @Test func hidingTheStartTakesAReplacementOrHidesEverything() throws {
        let board = try threePages()
        let (a, b, c) = (board.pages[0], board.pages[1], board.pages[2])
        try usingModel(board) { model in
            #expect(!model.hideLockedStart(a, replacement: a))
            #expect(!model.hideLockedStart(a, replacement: UUID()))
            #expect(model.layout.activeLockedStart == a)

            #expect(model.hideLockedStart(a, replacement: b))
            #expect(model.layout.activeLockedStart == b && model.layout.lockedPages == [b, c])

            #expect(model.hideLockedStart(b, replacement: nil))
            #expect(model.layout.activeLockedStart == nil && model.layout.lockedPages == [c])

            model.undo()
            if model.historyWarning != nil { model.confirmHistory() }
            #expect(model.layout.activeLockedStart == b && model.layout.lockedPages == [b, c])
            model.undo()
            if model.historyWarning != nil { model.confirmHistory() }
            #expect(model.layout == board)
        }
    }

    @Test func thePreviewNamesOnlyReachablePages() throws {
        var board = try threePages()
        let (a, b, c) = (board.pages[0], board.pages[1], board.pages[2])
        try board.renamePage(a, to: "비밀")
        try board.setPageLocked(b, enabled: false)
        try usingModel(board) { model in
            #expect(model.menuPages == [a, b, c] && !model.isBlackout)
            model.activeProfile = .locked
            #expect(model.menuPages == [a, c])

            model.activeProfile = .normal
            #expect(model.setLockedStart(nil))
            #expect(model.menuPages == [a, b, c] && !model.isBlackout)
            model.activeProfile = .locked
            #expect(model.isBlackout && model.menuPages.isEmpty)
            #expect(model.pageMenuTitle == EditorModel.allHidden)
        }
    }
}
