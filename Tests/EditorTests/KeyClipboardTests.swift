import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-065. A temporary store and a synthetic console. Never opens the UI or runs a key.
@MainActor
struct KeyClipboardTests {
    private final class Session {
        var state = ConsoleSession.unlocked
        var writes = 0
    }

    private func using(_ board: Board, _ body: (EditorModel, BoardStore, Session) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(board)
        let session = Session()
        let model = EditorModel(store: store, clipboardSession: { session.state })
        model.onStored = { _ in session.writes += 1 }
        try body(model, store, session)
    }

    private func key(_ title: String, visible: Bool = false) -> Entry {
        Entry(tile: Tile(title: title, symbol: "star", colorIndex: 2), visible: visible)
    }

    @Test func copiesCompleteKeyAndKeepsSharedLinks() throws {
        var board = Board(first: [])
        let root = board.normalStart
        let target = try board.createFolder(name: "대상")
        let shared = try board.createFolder(name: "연결")
        let list = MultiAction(name: "목록", steps: [MultiStep(command: .delay(1)), MultiStep(command: .delay(2))])
        try board.saveMulti(list)
        var original = key("원본")
        original.tile.subtitle = "둘째 줄"
        original.action = .multi(list.id)
        original.longAction = .folder(shared)
        original.cancelOverride = true
        original.appBackground = AppBackground(target: AppTarget(path: "/Apps/Demo.app", bundleID: "test.app",
                                                                 identity: "fixture"))
        try board.set(original, at: 1, on: root)
        try using(board) { model, store, session in
            #expect(model.copyKey(at: 1, cut: false))
            model.navigate(to: target)
            #expect(!model.pasteKey(at: 0, move: false))
            #expect(!model.copyKey(at: 0, cut: true))
            #expect(model.pasteKey(at: 2, move: false))
            #expect(model.layout.slots(root)[1] == original && model.layout.slots(target)[2] == original)
            #expect(model.layout.references(to: shared).count == 2)
            #expect(model.layout.multiReferences(to: list.id).count == 2)
            #expect(session.writes == 1 && model.clipboard != nil)
            try #expect(store.load() == model.layout)
            model.undo()
            #expect(model.layout == board && model.undoTitle == nil)
            model.redo()
            #expect(model.layout.slots(target)[2] == original)
            #expect(session.writes == 3)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func cutAndForcedMoveAreAtomic(_ cut: Bool, _ occupied: Bool) throws {
        var board = Board(first: [])
        let root = board.normalStart
        let folder = try board.createFolder(name: "출발")
        var source = key("미해결")
        source.importIssue = .unsupported
        try board.set(source, at: 3, on: folder)
        if occupied { try board.set(key("도착"), at: 4, on: root) }
        try using(board) { model, store, session in
            model.navigate(to: folder)
            #expect(model.copyKey(at: 3, cut: cut))
            try #expect(store.load() == board)
            #expect(model.layout == board && session.writes == 0 && model.undoTitle == nil)
            model.navigate(to: root)
            #expect(model.pasteKey(at: 4, move: !cut))
            let after = model.layout
            #expect(after.slots(folder)[3] == board.slots(root)[4] && after.slots(root)[4] == source)
            #expect(model.clipboard == nil && model.pasteQuestion == nil && session.writes == 1)
            try #expect(store.load() == after)
            model.undo()
            #expect(model.layout == board && model.undoTitle == nil)
            model.redo()
            #expect(model.layout == after && model.redoTitle == nil)
        }
    }

    @Test func replacementAndLockGrantUseOneConfirmation() throws {
        var board = Board(first: [])
        let root = board.normalStart
        let other = try board.addPage()
        var light = key("조명", visible: true)
        light.action = .ha(HABinding(serverID: UUID(), entityID: "light.desk", controlLocked: true))
        light.homeStatusLocked = true
        try board.set(light, at: 1, on: other)
        try board.set(key("교체", visible: true), at: 2, on: root)
        try board.setPageLocked(root, enabled: true)
        try using(board) { model, store, session in
            model.navigate(to: other)
            #expect(model.copyKey(at: 1, cut: false))
            model.navigate(to: root)
            #expect(!model.pasteKey(at: 2, move: false))
            let question = try #require(model.pasteQuestion)
            #expect(question.contains("교체") && question.contains("잠금"))
            model.cancelPaste()
            #expect(!model.confirmPaste() && model.layout == board && session.writes == 0)
            #expect(!model.pasteKey(at: 2, move: false))
            #expect(model.confirmPaste())
            #expect(model.pasteQuestion == nil && session.writes == 1)
            #expect(model.layout.slots(root, locked: true)[2] == light && model.layout.slots(other)[1] == light)
            try #expect(store.load() == model.layout)
            model.undo()
            #expect(model.historyWarning != nil)
            model.confirmHistory()
            #expect(model.layout == board)
            model.redo()
            #expect(model.historyWarning != nil && model.layout == board)
            model.confirmHistory()
            #expect(model.layout.slots(root)[2] == light)
        }
    }

    @Test(arguments: [true, false])
    func replacingVisibleContentChecksBothDirections(move: Bool) throws {
        var board = Board(first: [])
        let root = board.normalStart
        let hidden = try board.addPage()
        try board.set(key("공개", visible: true), at: 3, on: root)
        try board.set(key("개인", visible: true), at: 4, on: hidden)
        try board.setPageLocked(root, enabled: true)
        try using(board) { model, _, session in
            model.navigate(to: hidden)
            #expect(model.copyKey(at: 4, cut: move))
            model.navigate(to: root)
            #expect(!model.pasteKey(at: 3, move: false))
            #expect(model.confirmPaste())
            let changed = model.layout
            model.undo()
            #expect(model.historyWarning != nil && model.layout == changed)
            model.cancelHistory()
            #expect(session.writes == 1 && model.layout == changed)
            model.undo()
            model.confirmHistory()
            #expect(model.layout == board)
            model.redo()
            #expect(model.historyWarning != nil && model.layout == board)
            model.confirmHistory()
            #expect(model.layout == changed && session.writes == 3)
        }
    }

    @Test func movingAKeyCanExposeAnEntireFolder() throws {
        var board = Board(first: [])
        let root = board.normalStart
        let other = try board.addPage()
        let shared = try board.createFolder(name: "공용")
        try board.set(key("비공개", visible: true), at: 3, on: shared)
        var link = key("연결", visible: true)
        link.action = .folder(shared)
        try board.set(link, at: 4, on: other)
        try board.set(key("기존", visible: true), at: 2, on: root)
        try board.setPageLocked(root, enabled: true)
        try using(board) { model, _, session in
            model.navigate(to: other)
            #expect(model.copyKey(at: 4, cut: true))
            model.navigate(to: root)
            #expect(!model.pasteKey(at: 1, move: false))
            #expect(model.pasteQuestion?.contains("공용") == true)
            #expect(session.writes == 0 && model.layout == board)
            #expect(model.confirmPaste())
            #expect(model.layout.slots(shared, locked: true)[3] != nil)
            #expect(model.layout.slots(other)[4] == nil && session.writes == 1)
        }
    }

    @Test func blocksDraftsAndChangedSources() throws {
        var board = Board(first: [])
        let root = board.normalStart
        try board.set(key("원본"), at: 1, on: root)
        try using(board) { model, _, session in
            model.select(1)
            model.draft.title = "작성 중"
            #expect(!model.copyKey(at: 1, cut: true))
            model.revertDraft()
            #expect(model.copyKey(at: 1, cut: true))
            model.select(2)
            model.setIncomplete(true)
            #expect(!model.pasteKey(at: 2, move: false))
            model.setIncomplete(false)
            model.draft.title = "대상 초안"
            #expect(!model.pasteKey(at: 2, move: false))
            model.select(1)
            model.draft.title = "변경"
            #expect(!model.pasteKey(at: 3, move: false) && session.writes == 0)
            model.saveDraft()
            #expect(!model.pasteKey(at: 3, move: false))
            #expect(model.copyKey(at: 1, cut: false))
            #expect(model.pasteKey(at: 3, move: false))
            model.select(2)
            #expect(model.draft.title == "대상 초안" && model.isDirty)
        }
    }

    @Test func rejectsCyclesThroughSharedListsAndUnsavedLinks() throws {
        var board = Board(first: [])
        let parent = try board.createFolder(name: "상위")
        let child = try board.createFolder(name: "하위")
        let list = MultiAction(name: "목록", steps: [MultiStep(command: .delay(1)), MultiStep(command: .folder(parent))])
        try board.saveMulti(list)
        var link = key("연결")
        link.action = .multi(list.id)
        try board.set(link, at: 1, on: board.normalStart)
        try using(board) { model, _, session in
            #expect(model.copyKey(at: 1, cut: true))
            model.navigate(to: parent)
            #expect(!model.pasteKey(at: 1, move: false))
            model.select(3)
            #expect(model.linkFolder(child, longPress: false))
            model.navigate(to: child)
            #expect(!model.pasteKey(at: 2, move: false))
            #expect(model.layout == board && model.hasUnsavedInput && session.writes == 0)
        }
    }

    @Test func movingNavigationCannotInvalidateAnUnsavedMultiLink() throws {
        var board = Board(first: [])
        let folder = try board.createFolder(name: "공용")
        let go = MultiStep(command: .folder(folder))
        let source = MultiAction(name: "원본", steps: [MultiStep(command: .delay(1)), MultiStep(command: .delay(2)), go])
        let target = MultiAction(name: "대상", steps: [MultiStep(command: .delay(3)), MultiStep(command: .delay(4))])
        try board.saveMulti(source)
        try board.saveMulti(target)
        try using(board) { model, store, session in
            model.navigate(to: folder)
            model.select(2)
            #expect(model.linkMulti(target.id, at: MultiSlotLink(longPress: false, in: model)))
            let before = model.draft
            model.clipboard = .step(source, go.id, cut: true)
            var edit = MultiListEdit(editing: target)
            try edit.pasteStep(source, id: go.id, move: true, in: model.layout)
            #expect(!model.saveMulti(edit.result, replacing: target, moving: edit.moving))
            #expect(model.draft == before && model.isDirty && model.layout == board)
            try #expect(store.load() == board)
            #expect(session.writes == 0)
        }
    }

    @Test func staleConfirmationLockAndDiskConflictPreserveBothKeys() throws {
        var board = Board(first: [])
        let root = board.normalStart
        try board.set(key("원본"), at: 1, on: root)
        try board.set(key("대상"), at: 2, on: root)
        try using(board) { model, store, session in
            session.state = .unknown
            #expect(!model.copyKey(at: 1, cut: false))
            session.state = .unlocked
            model.activeProfile = .locked
            #expect(!model.copyKey(at: 1, cut: false))
            model.activeProfile = .normal
            #expect(model.copyKey(at: 1, cut: false))
            #expect(!model.pasteKey(at: 2, move: false))
            model.select(3)
            #expect(!model.confirmPaste())
            #expect(!model.pasteKey(at: 2, move: false))
            session.state = .locked
            #expect(!model.confirmPaste())
            session.state = .unlocked
            #expect(!model.pasteKey(at: 2, move: false))
            model.invalidateTargetPicks()
            #expect(model.clipboard == nil && !model.confirmPaste())
            #expect(model.copyKey(at: 1, cut: false))
            #expect(!model.pasteKey(at: 2, move: false))
            var external = board
            try external.set(key("외부 변경"), at: 2, on: root)
            try store.save(external)
            #expect(!model.confirmPaste())
            #expect(model.isProtected && model.layout == board && session.writes == 0)
            try #expect(store.load() == external)
        }
    }
}
