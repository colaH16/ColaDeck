import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-072. Two linked editors with temporary stores and a synthetic console. Never opens the UI or runs a key.
@MainActor
struct DeviceClipboardTests {
    private final class Console {
        var state = ConsoleSession.unlocked
        var writes: [DeckGrid: Int] = [:]
        var allowsExposure = false
        var asked: [[String]] = []
    }

    private struct Deck {
        let model: EditorModel
        let store: BoardStore
    }

    private func using(_ first: Board, _ second: Board, _ body: (Deck, Deck, Console) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let console = Console()
        func deck(_ board: Board) throws -> Deck {
            let grid = board.grid
            let store = BoardStore(url: dir.appending(path: "\(grid.rawValue)/board.json"), grid: grid)
            try store.save(board)
            let model = EditorModel(store: store, confirmPageExposure: { labels in
                console.asked.append(labels)
                return console.allowsExposure
            }, clipboardSession: { console.state })
            model.onStored = { _ in console.writes[grid, default: 0] += 1 }
            return Deck(model: model, store: store)
        }
        let one = try deck(first), two = try deck(second)
        one.model.linkClipboard(with: two.model)
        // The models refer to each other only weakly.
        defer { withExtendedLifetime((one.model, two.model)) {} }
        try body(one, two, console)
    }

    private func key(_ title: String, _ action: KeyAction? = nil, visible: Bool = false) -> Entry {
        var key = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 2), visible: visible)
        key.action = action
        return key
    }

    private func empty(_ grid: DeckGrid) -> Board { Board(first: [], grid: grid) }

    private func other(_ grid: DeckGrid) -> DeckGrid { grid == .mk2 ? .d200 : .mk2 }

    private func light() -> KeyAction {
        .ha(HABinding(serverID: UUID(), entityID: "light.desk", controlLocked: true))
    }

    // MARK: Copy

    /// Both first pages have the same ID, and the key goes to the slot number it came from.
    @Test(arguments: DeckGrid.allCases)
    func copiesTheWholeGraphAsOneStepBetweenIdenticalPlaces(_ grid: DeckGrid) throws {
        var board = empty(grid)
        let root = board.normalStart
        let folder = try board.createFolder(name: "공용")
        let open = MultiStep(command: .local(.app("/Example.app"), wait: true))
        let chord = ShortcutChord(keyCode: 0, modifiers: .command)
        let list = MultiAction(name: "목록", steps: [
            open, MultiStep(command: .shortcut(chord, openedBy: open.id)), MultiStep(command: .folder(folder))
        ])
        try board.saveMulti(list)
        var original = key("원본", .multi(list.id))
        original.longAction = .folder(folder)
        try board.set(original, at: 14, on: root)
        let before = empty(other(grid))
        #expect(before.normalStart == root)

        try using(board, before) { source, target, console in
            #expect(source.model.copyKey(at: 14, cut: false))
            #expect(target.model.hasForeignClip && !source.model.hasForeignClip)
            #expect(!target.model.pasteKey(at: 14, move: false))
            let question = try #require(target.model.pasteQuestion)
            #expect(question.contains("프로필 1") && question.contains("프로필 2"))
            #expect(target.model.layout == before && console.writes.isEmpty)
            #expect(target.model.confirmPaste())

            let after = target.model.layout
            let copy = try #require(after.slots(root)[14])
            let copiedList = try #require(after.multis.first)
            let copiedFolder = try #require(after.folderIDs.first)
            #expect(after.multis.count == 1 && after.folderIDs.count == 1)
            #expect(copiedList.id != list.id && copiedFolder != folder)
            #expect(copy.tile == original.tile)
            #expect(copy.action == .multi(copiedList.id) && copy.longAction == .folder(copiedFolder))
            #expect(copiedList.steps[0].id != open.id)
            #expect(copiedList.steps[1].command == .shortcut(chord, openedBy: copiedList.steps[0].id))
            #expect(copiedList.steps[2].command == .folder(copiedFolder))

            #expect(source.model.layout == board && source.model.undoTitle == nil)
            try #expect(source.store.load() == board)
            try #expect(target.store.load() == after)
            #expect(console.writes == [other(grid): 1])

            target.model.undo()
            #expect(target.model.layout == before && target.model.undoTitle == nil)
            target.model.redo()
            #expect(target.model.layout == after && target.model.redoTitle == nil)
            #expect(source.model.layout == board && console.writes == [other(grid): 3])
        }
    }

    @Test func sameSlotOnBothModelsIsReplacedOnlyAfterConsent() throws {
        var mk2 = empty(.mk2), d200 = empty(.d200)
        let root = mk2.normalStart
        try mk2.set(key("원본"), at: 1, on: root)
        try d200.set(key("기존"), at: 1, on: root)
        try using(mk2, d200) { source, target, console in
            #expect(source.model.copyKey(at: 1, cut: false))
            #expect(!target.model.pasteKey(at: 1, move: false))
            #expect(target.model.pasteQuestion?.contains("교체") == true)
            target.model.cancelPaste()
            #expect(!target.model.confirmPaste() && target.model.layout == d200 && console.writes.isEmpty)
            #expect(!target.model.pasteKey(at: 1, move: false))
            #expect(target.model.confirmPaste())
            #expect(target.model.layout.slots(root)[1] == key("원본") && source.model.layout == mk2)
            // The copy can be pasted again, without a question where nothing is lost.
            #expect(target.model.pasteKey(at: 2, move: false))
            #expect(target.model.layout.slots(root)[2] == key("원본"))
        }
    }

    @Test func lockGrantsStayOnTheSource() throws {
        var mk2 = empty(.mk2), d200 = empty(.d200)
        let root = mk2.normalStart
        var original = key("조명", light(), visible: true)
        original.homeStatusLocked = true
        try mk2.set(original, at: 1, on: root)
        try d200.set(key("보임", visible: true), at: 0, on: root)
        try d200.setPageLocked(root, enabled: true)
        try using(mk2, d200) { source, target, _ in
            #expect(source.model.copyKey(at: 1, cut: false))
            #expect(!target.model.pasteKey(at: 1, move: false))
            #expect(target.model.confirmPaste())
            let copy = try #require(target.model.layout.slots(root)[1])
            #expect(!copy.visible && !copy.homeStatusLocked && copy.ha?.controlLocked == false)
            #expect(copy.ha?.entityID == original.ha?.entityID && copy.ha?.serverID == original.ha?.serverID)
            #expect(target.model.layout.slots(root, locked: true)[1] == nil)
            #expect(source.model.layout.slots(root)[1] == original)
        }
    }

    @Test func fixedPageIsRejectedEvenIfItsIDExistsHere() throws {
        var mk2 = empty(.mk2)
        let root = mk2.normalStart
        let list = MultiAction(name: "이동", steps: [MultiStep(command: .delay(1)), MultiStep(command: .page(root))])
        try mk2.saveMulti(list)
        try mk2.set(key("이동", .multi(list.id)), at: 1, on: root)
        let d200 = empty(.d200)
        try using(mk2, d200) { source, target, console in
            #expect(source.model.copyKey(at: 1, cut: false))
            #expect(!target.model.pasteKey(at: 1, move: false))
            #expect(target.model.status.text.contains("특정 페이지"))
            #expect(target.model.pasteQuestion == nil && target.model.layout == d200 && console.writes.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func differentTimingIsExplainedBeforeALongPressIsCopied(_ nested: Bool) throws {
        var mk2 = empty(.mk2)
        let root = mk2.normalStart
        mk2.usesCommonTiming = false
        var held = key("길게")
        held.longAction = .nextPage
        if nested {
            let folder = try mk2.createFolder(name: "공용")
            try mk2.set(held, at: 1, on: folder)
            try mk2.set(key("열기", .folder(folder)), at: 1, on: root)
        } else {
            try mk2.set(held, at: 1, on: root)
        }
        try mk2.set(key("짧게", .nextPage), at: 2, on: root)
        let d200 = empty(.d200)
        try using(mk2, d200) { source, target, console in
            #expect(source.model.copyKey(at: 1, cut: false))
            #expect(!target.model.pasteKey(at: 1, move: false))
            #expect(target.model.pasteQuestion?.contains("롱클릭") == true)
            #expect(target.model.layout == d200 && console.writes.isEmpty)
            #expect(target.model.confirmPaste())
            #expect(target.model.layout.usesCommonTiming && !source.model.layout.usesCommonTiming)

            // Without a long press there is nothing to warn about.
            #expect(source.model.copyKey(at: 2, cut: false))
            #expect(target.model.pasteKey(at: 2, move: false))
        }
    }

    // MARK: Occupancy

    @Test(arguments: DeckGrid.allCases)
    func occupancyCountsStorageSeparately(_ grid: DeckGrid) throws {
        var board = empty(grid)
        let root = board.normalStart
        try board.set(key("보임", visible: true), at: 0, on: root)
        try board.set(key("숨김"), at: 1, on: root)
        try board.set(key("마지막"), at: 14, on: root)
        try board.setPageLocked(root, enabled: true)
        try using(board, empty(other(grid))) { deck, peer, _ in
            #expect(deck.model.occupancyText == (grid == .mk2 ? "3/15칸 사용" : "2/14칸 사용 · 보관함 1/1"))
            #expect(peer.model.occupancyText == (grid == .mk2 ? "0/14칸 사용 · 보관함 0/1" : "0/15칸 사용"))
            deck.model.activeProfile = .locked
            #expect(deck.model.occupancyText.hasSuffix("/\(grid.keyCount)칸 사용"))
        }
    }

    // MARK: Refusals

    @Test func sourceInLockedPreviewIsExplained() throws {
        var mk2 = empty(.mk2), d200 = empty(.d200)
        let root = mk2.normalStart
        try mk2.set(key("원본"), at: 1, on: root)
        try d200.set(key("기존"), at: 1, on: root)
        try using(mk2, d200) { source, target, console in
            #expect(source.model.copyKey(at: 1, cut: false))
            #expect(!target.model.pasteKey(at: 1, move: false) && target.model.pasteQuestion != nil)
            source.model.activeProfile = .locked
            #expect(!target.model.confirmPaste())
            #expect(target.model.status.text.contains("잠금 미리보기"))
            #expect(!target.model.pasteKey(at: 2, move: false))
            #expect(target.model.status.text.contains("잠금 미리보기"))
            #expect(target.model.layout == d200 && console.writes.isEmpty)

            source.model.activeProfile = .normal
            #expect(target.model.pasteKey(at: 2, move: false))
            #expect(target.model.layout.slots(root)[2] == key("원본"))
        }
    }

    @Test func changedDependencyAfterTheQuestionWritesNothing() throws {
        var mk2 = empty(.mk2), d200 = empty(.d200)
        let root = mk2.normalStart
        let folder = try mk2.createFolder(name: "공용")
        try mk2.set(key("열기", .folder(folder)), at: 1, on: root)
        try d200.set(key("기존"), at: 1, on: root)
        try using(mk2, d200) { source, target, console in
            #expect(source.model.copyKey(at: 1, cut: false))
            #expect(!target.model.pasteKey(at: 1, move: false) && target.model.pasteQuestion != nil)
            // The key itself stays the same.
            source.model.renameFolder(folder, name: "새 이름")
            #expect(source.model.layout.slots(root)[1] == mk2.slots(root)[1])
            #expect(!target.model.confirmPaste())
            #expect(!target.model.pasteKey(at: 1, move: false) && target.model.pasteQuestion == nil)
            #expect(target.model.layout == d200 && console.writes == [.mk2: 1])

            // Only the file knows about this change.
            #expect(source.model.copyKey(at: 1, cut: false))
            #expect(!target.model.pasteKey(at: 1, move: false) && target.model.pasteQuestion != nil)
            var external = source.model.layout
            try external.renameFolder(folder, name: "외부 변경")
            try source.store.save(external)
            #expect(!target.model.confirmPaste())
            #expect(target.model.layout == d200 && target.model.undoTitle == nil && console.writes == [.mk2: 1])
            try #expect(target.store.load() == d200)
            try #expect(source.store.load() == external)
        }
    }

    @Test(arguments: DeckGrid.allCases)
    func keysNeverMoveToTheOtherModel(_ grid: DeckGrid) throws {
        var board = empty(grid)
        try board.set(key("원본"), at: 1, on: board.normalStart)
        let before = empty(other(grid))
        try using(board, before) { source, target, console in
            #expect(source.model.copyKey(at: 1, cut: false))
            #expect(!target.model.pasteKey(at: 2, move: true))
            #expect(target.model.pasteQuestion == nil && target.model.hasForeignClip)
            // Cutting also withdraws the earlier copy.
            #expect(source.model.copyKey(at: 1, cut: true))
            #expect(target.model.clipboard == nil && !target.model.hasForeignClip)
            #expect(!target.model.pasteKey(at: 2, move: false))
            #expect(source.model.layout == board && target.model.layout == before && console.writes.isEmpty)
            #expect(source.model.pasteKey(at: 2, move: false))
            #expect(source.model.layout.slots(board.normalStart)[1] == nil)
        }
    }

    @Test func lockEndsTheQuestionAndClearsBothClipboards() throws {
        var mk2 = empty(.mk2), d200 = empty(.d200)
        let root = mk2.normalStart
        try mk2.set(key("원본"), at: 1, on: root)
        try d200.set(key("기존"), at: 1, on: root)
        try using(mk2, d200) { source, target, console in
            for state in [ConsoleSession.locked, .unknown] {
                #expect(source.model.copyKey(at: 1, cut: false))
                #expect(!target.model.pasteKey(at: 1, move: false) && target.model.pasteQuestion != nil)
                console.state = state
                #expect(!target.model.confirmPaste())
                #expect(!target.model.pasteKey(at: 2, move: false))
                console.state = .unlocked
                #expect(!target.model.confirmPaste())
            }
            for cleared in [source.model, target.model] {
                #expect(source.model.copyKey(at: 1, cut: false))
                #expect(!target.model.pasteKey(at: 1, move: false) && target.model.pasteQuestion != nil)
                cleared.invalidateTargetPicks()
                #expect(source.model.clipboard == nil && target.model.clipboard == nil)
                #expect(target.model.pasteQuestion == nil && !target.model.confirmPaste())
                #expect(!target.model.pasteKey(at: 2, move: false))
            }
            #expect(target.model.layout == d200 && console.writes.isEmpty)
        }
    }

    // MARK: Fifteenth position

    /// `occupied` makes the drop a swap with a hidden key.
    @Test(arguments: [false, true])
    func activatingTheStoredKeyNeedsReview(_ occupied: Bool) throws {
        var board = empty(.d200)
        let root = board.normalStart
        let stored = key("조명", light(), visible: true)
        try board.set(key("보임", visible: true), at: 0, on: root)
        try board.set(stored, at: 14, on: root)
        if occupied { try board.set(key("숨김"), at: 3, on: root) }
        try board.setPageLocked(root, enabled: true)
        try using(board, empty(.mk2)) { deck, _, console in
            let model = deck.model
            #expect(!model.acceptDrop([model.dragPayload(for: 14)], at: 3))
            #expect(console.asked == [[board.pageLabel(root)]])
            #expect(model.layout == board && console.writes.isEmpty)

            console.allowsExposure = true
            #expect(model.acceptDrop([model.dragPayload(for: 14)], at: 3))
            let active = model.layout
            #expect(active.slots(root, locked: true)[3] == stored)
            #expect(active.slots(root)[14] == board.slots(root)[3])

            // Going back to storage allows less. Only the way out of it asks.
            model.undo()
            #expect(model.historyWarning == nil && model.layout == board)
            model.redo()
            #expect(model.historyWarning != nil && model.layout == board)
            model.cancelHistory()
            #expect(model.layout == board)
            model.redo()
            model.confirmHistory()
            #expect(model.layout == active)
        }
    }

    @Test func undoingStorageNeedsReviewAndSoDoesPastingFromIt() throws {
        var board = empty(.d200)
        let root = board.normalStart
        let active = key("조명", light(), visible: true)
        try board.set(key("보임", visible: true), at: 0, on: root)
        try board.set(active, at: 3, on: root)
        try board.setPageLocked(root, enabled: true)
        try using(board, empty(.mk2)) { deck, _, console in
            let model = deck.model
            #expect(model.acceptDrop([model.dragPayload(for: 3)], at: 14))
            let stored = model.layout
            #expect(console.asked.isEmpty && stored.slots(root, locked: true)[14] == nil)
            #expect(stored.slots(root)[14] == active)
            model.undo()
            #expect(model.historyWarning != nil && model.layout == stored)
            model.confirmHistory()
            #expect(model.layout == board)
            model.redo()
            #expect(model.historyWarning == nil && model.layout == stored)

            #expect(model.copyKey(at: 14, cut: true))
            #expect(!model.pasteKey(at: 3, move: false))
            #expect(model.pasteQuestion?.contains("잠금") == true && model.layout == stored)
            #expect(model.confirmPaste())
            #expect(model.layout == board)
        }
    }
}
