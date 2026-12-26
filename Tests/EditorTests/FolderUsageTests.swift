import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-046

/// Where shared folders are used, what keeps them from being deleted, and which links would form a cycle.
@MainActor
struct FolderUsageTests {
    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    /// A multi-action whose second step opens the folder.
    private func addList(_ name: String, opening folder: UUID, to model: EditorModel) -> MultiAction {
        let list = MultiAction(name: name, steps: [MultiStep(command: .delay(5)), MultiStep(command: .folder(folder))])
        #expect(model.saveMulti(list, replacing: nil))
        return list
    }

    private func edit(_ model: EditorModel, at index: Int, _ action: KeyAction, longPress: Bool = false) {
        model.select(index)
        var draft = model.draft
        draft.title = "키 \(index + 1)"
        draft.bind(action, longPress: longPress)
        model.draft = draft
    }

    private func save(_ model: EditorModel, at index: Int, _ action: KeyAction, longPress: Bool = false) {
        edit(model, at: index, action, longPress: longPress)
        model.saveDraft()
        #expect(!model.isDirty)
    }

    private func texts(_ model: EditorModel, _ folder: UUID) -> [String] {
        let names = FolderLinks.names(in: model.layout)
        return model.folderUsage(folder).map { $0.text(names: names) }
    }

    // MARK: Usage

    @Test func savedUsageNamesKeysGesturesAndSteps() throws {
        try usingStore { model, _ in
            let folder = try #require(model.createFolder(name: "공용"))
            #expect(model.folderUsage(folder).isEmpty && model.folderDeletionBlock(folder) == nil)
            save(model, at: 2, .folder(folder))
            save(model, at: 3, .folder(folder), longPress: true)
            let run = addList("회의", opening: folder, to: model)
            _ = addList("대기", opening: folder, to: model)
            save(model, at: 4, .multi(run.id), longPress: true)

            #expect(texts(model, folder) == [
                "페이지 1 · 3번 키 · 짧게 누르기",
                "페이지 1 · 4번 키 · 길게 누르기",
                "페이지 1 · 5번 키 · 길게 누르기 · 다중 동작 ‘회의’ 2단계",
                "다중 동작 ‘대기’ 2단계 · 할당된 키 없음",
            ])
            #expect(!model.hasDraftReference(to: folder))
            #expect(model.folderDeletionBlock(folder)?.contains("다중 동작") == true)
            #expect(model.folderUsage(model.page).isEmpty) // Pages are not folders.
        }
    }

    @Test func anUnassignedListAloneKeepsItsFolder() throws {
        try usingStore { model, store in
            let folder = try #require(model.createFolder(name: "공용"))
            _ = addList("대기", opening: folder, to: model)
            #expect(texts(model, folder) == ["다중 동작 ‘대기’ 2단계 · 할당된 키 없음"])
            #expect(model.folderDeletionBlock(folder) != nil)
            model.deleteFolder(folder)
            #expect(try store.load().contains(folder))
        }
    }

    @Test func foldersWithEqualNamesAreToldApart() throws {
        try usingStore { model, _ in
            let shared = try #require(model.createFolder(name: "공용"))
            let first = try #require(model.createFolder(name: "같음"))
            let second = try #require(model.createFolder(name: "같음"))
            save(model, at: 1, .folder(first))
            _ = addList("이동", opening: second, to: model)
            for folder in [first, second] {
                model.navigate(to: folder)
                save(model, at: 5, .folder(shared))
            }
            let found = Set(texts(model, shared))
            #expect(found == [
                "같음 (페이지 1 2번에서 열림) · 6번 키 · 짧게 누르기",
                "같음 (다중 동작 ‘이동’에서 열림) · 6번 키 · 짧게 누르기",
            ])
        }
    }

    // MARK: Drafts

    @Test func unsavedLinksAreListedAndKeepTheFolder() throws {
        try usingStore { model, store in
            let folder = try #require(model.createFolder(name: "공용"))
            edit(model, at: 6, .folder(folder), longPress: true)
            edit(model, at: 1, .folder(folder))
            model.select(0)
            #expect(texts(model, folder) == [
                "저장 안 됨 · 페이지 1 · 2번 키 · 짧게 누르기", "저장 안 됨 · 페이지 1 · 7번 키 · 길게 누르기",
            ])
            #expect(model.folderUsage(folder).allSatisfy(\.isDraft) && model.hasDraftReference(to: folder))
            #expect(model.folderDeletionBlock(folder)?.contains("저장하지 않은") == true)

            // Relies on the check in `deleteFolder` itself, not only on the disabled button.
            model.deleteFolder(folder)
            #expect(try store.load().contains(folder))
            model.select(1)
            #expect(model.draft.action == .folder(folder))

            model.revertDraft()
            model.select(6)
            model.revertDraft()
            #expect(!model.hasDraftReference(to: folder) && model.folderDeletionBlock(folder) == nil)
            model.deleteFolder(folder)
            #expect(!model.layout.contains(folder))
        }
    }

    @Test func unsavedKeysInsideTheFolderKeepIt() throws {
        try usingStore { model, store in
            let root = model.page
            let folder = try #require(model.createFolder(name: "공용"))
            let other = try #require(model.createFolder(name: "다른"))
            model.navigate(to: folder)
            edit(model, at: 3, .nextPage)
            model.navigate(to: root)
            #expect(texts(model, folder) == ["저장 안 됨 · 이 폴더 안 4번 키"])
            #expect(model.hasDraftReference(to: folder) && !model.hasDraftReference(to: other))
            model.deleteFolder(folder)
            #expect(try store.load().contains(folder))
            model.navigate(to: folder)
            #expect(model.hasDraft(at: 3))
        }
    }

    @Test func draftsReachTheFolderThroughListsAndFolderKeys() throws {
        try usingStore { model, _ in
            let folder = try #require(model.createFolder(name: "공용"))
            let list = addList("회의", opening: folder, to: model)
            edit(model, at: 1, .multi(list.id))
            #expect(texts(model, folder) == [
                "다중 동작 ‘회의’ 2단계 · 할당된 키 없음",
                "저장 안 됨 · 페이지 1 · 2번 키 · 짧게 누르기 · 다중 동작 ‘회의’ 2단계",
            ])
            #expect(model.hasDraftReference(to: folder))

            // A folder key without a chosen folder keeps the saved one.
            var board = model.layout
            var key = Entry(tile: Tile(title: "폴더", symbol: "folder.fill", colorIndex: 0), kind: .folder)
            key.child = folder
            try board.set(key, at: 8, on: model.page)
            var draft = TileDraft(entry: key)
            draft.child = nil
            let found = FolderUsage.drafts(of: folder, in: board, drafts: [(page: model.page, index: 8, draft: draft)])
            #expect(found == [.key(.init(page: model.page, index: 8, isLong: false), through: nil, isDraft: true)])
        }
    }

    // MARK: Cycles

    @Test func pickerLeavesOutFoldersThatLeadBackThroughLists() throws {
        try usingStore { model, _ in
            let outer = try #require(model.createFolder(name: "바깥"))
            let middle = try #require(model.createFolder(name: "가운데"))
            let inner = try #require(model.createFolder(name: "안"))
            let free = try #require(model.createFolder(name: "자유"))
            let list = addList("이동", opening: middle, to: model)
            #expect(Set(model.linkableFolders) == [outer, middle, inner, free])

            model.navigate(to: outer)
            save(model, at: 1, .multi(list.id), longPress: true)
            model.navigate(to: middle)
            save(model, at: 1, .folder(inner))
            model.navigate(to: inner)
            #expect(model.linkableFolders == [free])

            model.select(2)
            for folder in [outer, middle, inner] {
                for longPress in [false, true] {
                    #expect(!model.linkFolder(folder, longPress: longPress) && !model.isDirty)
                }
            }
            #expect(model.linkFolder(free, longPress: false))
            #expect(model.draft.action == .folder(free) && model.draft.title == "자유")
            model.saveDraft()
            #expect(!model.isDirty)

            // Shared folders are not cycles.
            model.navigate(to: outer)
            #expect(Set(model.linkableFolders) == [middle, inner, free])
        }
    }

    @Test func unsavedLinksCannotFormACycleTogether() throws {
        try usingStore { model, _ in
            let first = try #require(model.createFolder(name: "첫째"))
            let second = try #require(model.createFolder(name: "둘째"))
            let list = addList("첫째로", opening: first, to: model)
            model.navigate(to: first)
            model.select(1)
            #expect(model.linkFolder(second, longPress: false))
            #expect(model.linkableFolders == [second]) // Its own draft does not get in the way.
            model.navigate(to: second)
            model.select(1)
            #expect(!model.linkFolder(first, longPress: true) && !model.isDirty)
            #expect(!model.linkableMultis.contains(where: { $0.id == list.id }))
            let link = MultiSlotLink(longPress: true, in: model)
            #expect(!model.linkMulti(list.id, at: link) && !model.isDirty)

            model.navigate(to: first)
            model.select(1)
            model.revertDraft()
            model.navigate(to: second)
            #expect(model.linkableFolders == [first])
            #expect(model.linkableMultis.contains(where: { $0.id == list.id }))
        }
    }

    @Test func existingLinksInsideAListsFolderAreNoCandidates() throws {
        var board = Board(first: [])
        let outer = try board.createFolder(name: "바깥")
        let inner = try board.createFolder(name: "안")
        let end = try board.createFolder(name: "끝")
        let list = MultiAction(name: "이동", steps: [MultiStep(command: .delay(5)), MultiStep(command: .folder(inner))])
        try board.saveMulti(list)
        func key(_ action: KeyAction) -> Entry {
            var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0))
            entry.action = action
            return entry
        }
        try board.set(key(.multi(list.id)), at: 1, on: outer)
        try board.set(key(.folder(end)), at: 1, on: inner)
        try board.set(key(.folder(end)), at: 1, on: board.normalStart)

        #expect(FolderLinks.candidates(in: board, for: outer).map(\.reference.page) == [board.normalStart])
        let reference = try #require(board.references(to: end).first { $0.page == inner })
        let before = board
        #expect(throws: FolderLinks.Failure.incompatible) {
            try FolderLinks.repoint([.init(reference: reference, folder: end)], to: outer, in: &board)
        }
        #expect(board == before)
    }
}
