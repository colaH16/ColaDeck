import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-049

/// Ordinary edits inside a folder must not leave its key with a permission that returns unasked.
@MainActor
struct FolderValueEditTests {
    private let server = UUID()

    private func key(_ title: String, visible: Bool = true) -> Entry {
        Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1), visible: visible)
    }

    /// A page for the lock screen with a plain key at 5, and a folder key at 0 that shows a sensor while
    /// locked. The folder has a visible key at 1 and a hidden one at 2.
    private func using(_ check: (EditorModel, BoardStore, UUID) throws -> Void) throws {
        var board = Board(first: [])
        let page = board.normalStart, folder = try board.createFolder(name: "안")
        try board.set(key("하나"), at: 1, on: folder)
        try board.set(key("둘", visible: false), at: 2, on: folder)
        var link = Entry(tile: Tile(title: "열기", symbol: "folder", colorIndex: 0), kind: .folder)
        link.child = folder
        link.display = KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.room", showLocked: true)
        try board.set(link, at: 0, on: page)
        try board.set(key("보임"), at: 5, on: page)
        try board.setPageLocked(page, enabled: true)

        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(board)
        let model = EditorModel(store: store)
        #expect(opener(in: model)?.shownDisplay(locked: true) != nil)
        try check(model, store, folder)
    }

    private func opener(in model: EditorModel) -> Entry? {
        model.layout.slots(model.layout.normalStart)[0]
    }

    private func edit(_ index: Int, in folder: UUID, visible: Bool, _ model: EditorModel) {
        model.navigate(to: folder)
        model.select(index)
        model.draft.visible = visible
    }

    /// Saves the visibility of a key in the folder, then selects the folder key again.
    private func show(_ index: Int, in folder: UUID, _ visible: Bool, _ model: EditorModel) {
        edit(index, in: folder, visible: visible, model)
        model.saveDraft()
        #expect(model.selectedEntry?.visible == visible && !model.isDirty)
        selectOpener(model)
    }

    private func selectOpener(_ model: EditorModel) {
        model.navigate(to: model.layout.normalStart)
        model.select(0)
    }

    // MARK: Saved keys

    @Test func hiddenFolderKeyReturnsWithoutItsValue() throws {
        try using { model, store, folder in
            show(1, in: folder, false, model)
            #expect(opener(in: model)?.visible == false && opener(in: model)?.display?.showLocked == false)
            show(2, in: folder, true, model)
            let entry = try #require(try store.load().slots(model.page)[0])
            #expect(entry.visible && entry.display?.entityID == "sensor.room")
            #expect(entry.shownDisplay(locked: true) == nil && entry.shownDisplay(locked: false) != nil)
        }
    }

    @Test func clearingTheLastVisibleKeyWithdrawsToo() throws {
        try using { model, _, folder in
            model.navigate(to: folder)
            model.select(1)
            model.clearSelection()
            #expect(opener(in: model)?.visible == false && opener(in: model)?.display?.showLocked == false)
        }
    }

    @Test func anotherVisibleKeyKeepsThePermission() throws {
        try using { model, _, folder in
            let before = opener(in: model)
            model.draft.title = "새 이름"
            show(2, in: folder, true, model)
            show(1, in: folder, false, model)
            #expect(opener(in: model) == before)
            #expect(model.draft.title == "새 이름" && model.draft.display?.showLocked == true)
        }
    }

    // MARK: Unsaved input

    @Test func draftAndItsEarlierStepsLoseThePermission() throws {
        try using { model, store, folder in
            model.draft.title = "가"
            model.draft.title = "나"
            show(1, in: folder, false, model)
            #expect(model.draft.title == "나" && model.draft.display?.showLocked == false)
            model.undo()
            #expect(model.historyWarning == nil)
            #expect(model.draft.title == "가" && model.draft.display?.showLocked == false)

            show(1, in: folder, true, model)
            model.saveDraft()
            let entry = try #require(try store.load().slots(model.page)[0])
            #expect(entry.tile.title == "가" && entry.visible && entry.display?.showLocked == false)
        }
    }

    @Test(arguments: [false, true])
    func savingAllWithdrawsInAnyOrder(hidesFirst: Bool) throws {
        try using { model, store, folder in
            if hidesFirst { edit(1, in: folder, visible: false, model) }
            selectOpener(model)
            model.draft.title = "새 이름"
            if !hidesFirst { edit(1, in: folder, visible: false, model) }

            let preview = try model.lockPreviewDraft()
            #expect(model.saveAll() && model.layout == preview)
            let entry = try #require(try store.load().slots(model.layout.normalStart)[0])
            #expect(entry.tile.title == "새 이름" && !entry.visible && entry.display?.showLocked == false)
        }
    }

    @Test func permissionGivenWhileHiddenIsKept() throws {
        try using { model, _, folder in
            show(1, in: folder, false, model)
            model.setDisplayShownWhileLocked(true)
            _ = model.createFolder(name: "다른 폴더") // Another save does not take it back.
            #expect(model.draft.display?.showLocked == true)
            model.saveDraft()
            #expect(opener(in: model)?.visible == false && opener(in: model)?.display?.showLocked == true)
            show(1, in: folder, true, model)
            #expect(opener(in: model)?.shownDisplay(locked: true) != nil)
        }
    }

    @Test func hidingTheOldFolderOnlyWithdrawsItsInheritedGrant() throws {
        try using { model, _, folder in
            let other = try #require(model.createFolder(name: "다른 폴더"))
            selectOpener(model)
            model.draft.child = other
            let app = AppTarget(path: "/Example.app", bundleID: "test.example", identity: "test")
            model.draft.appBackground = AppBackground(target: app)
            model.draft.appBackground?.showLocked = true
            #expect(model.draft.display?.showLocked == true)
            show(1, in: folder, false, model)
            #expect(model.draft.child == other)
            #expect(model.draft.display?.showLocked == false)
            #expect(model.draft.appBackground?.showLocked == true)
        }
    }

    // MARK: History

    @Test func undoAsksBeforeTheValueReturns() throws {
        try using { model, store, folder in
            let board = model.layout
            show(1, in: folder, false, model)
            let hidden = model.layout
            model.undo()
            #expect(model.historyWarning != nil && model.layout == hidden)
            model.confirmHistory()
            #expect(model.layout == board)
            let restored = try store.load()
            #expect(restored == board)
            model.redo()
            #expect(model.historyWarning == nil && model.layout == hidden)
            let reloaded = try store.load()
            #expect(reloaded == hidden)
        }
    }
}
