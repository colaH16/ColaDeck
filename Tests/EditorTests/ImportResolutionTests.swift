import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-053: imported keys that still need a decision. Synthetic boards in a temporary folder only.
@MainActor
struct ImportResolutionTests {
    /// The imported page has an unsupported key at 8 and an unapproved one at 15. Its folder has an
    /// unsupported key at 3.
    private func using(_ check: (EditorModel, BoardStore, Board) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        // The caption alone must never count as an issue.
        try store.save(Board(first: [Tile(title: "지원하지 않는 동작", symbol: "nosign", colorIndex: 1)]))
        let model = EditorModel(store: store)
        let before = model.layout
        let isImported = model.applyElgatoImport(expected: before) { board in
            var next = board
            let page = try next.addPage()
            let folder = try next.createFolder(name: "가져온 폴더")
            var link = Entry(tile: Tile(title: "폴더", symbol: "folder.fill", colorIndex: 0))
            link.action = .folder(folder)
            try next.set(link, at: 0, on: page)
            try next.set(Self.key("가", .unsupported), at: 7, on: page)
            try next.set(Self.key("나", .unapproved), at: 14, on: page)
            try next.set(Self.key("다", .unsupported), at: 2, on: folder)
            return next
        }
        try #require(isImported)
        try check(model, store, before)
    }

    nonisolated private static func key(_ title: String, _ issue: ImportIssue) -> Entry {
        var tile = Tile(title: title, symbol: "star", colorIndex: 2)
        tile.subtitle = "설명"
        var entry = Entry(tile: tile)
        entry.importIssue = issue
        return entry
    }

    private func titles(_ model: EditorModel) -> [String] {
        model.layout.unresolvedImports.map(\.entry.tile.title)
    }

    private func find(_ title: String, in model: EditorModel) throws -> UnresolvedImport {
        try #require(model.layout.unresolvedImports.first { $0.entry.tile.title == title })
    }

    // MARK: List

    @Test func listCountsFoldersAndSurvivesRelaunch() throws {
        try using { model, store, _ in
            let keys = model.layout.unresolvedImports
            #expect(titles(model) == ["가", "나", "다"])
            #expect(keys.map(\.issue) == [.unsupported, .unapproved, .unsupported])
            #expect(keys.map(\.slot.index) == [7, 14, 2])
            let counts = ImportCounts(keys, in: model.layout)
            #expect(counts.total == 3 && counts.inFolders == 1 && counts.unsupported == 2)
            #expect(EditorModel(store: store).layout.unresolvedImports == keys)
        }
    }

    @Test func wholeImportIsOneStep() throws {
        try using { model, store, before in
            let after = model.layout
            model.undo()
            #expect(model.layout == before && model.undoTitle == nil)
            #expect(model.layout.unresolvedImports.isEmpty)
            let afterUndo = try store.load()
            #expect(afterUndo == before)
            model.redo()
            #expect(model.layout == after && titles(model) == ["가", "나", "다"])
        }
    }

    @Test func listFollowsMoveSwapAndDelete() throws {
        try using { model, _, _ in
            #expect(model.moveKey(from: 7, to: 8))
            let movedIndex = try find("가", in: model).slot.index
            #expect(movedIndex == 8)
            #expect(model.moveKey(from: 8, to: 14))
            #expect(titles(model) == ["나", "가", "다"])
            model.undo()
            #expect(titles(model) == ["가", "나", "다"])

            model.select(8)
            model.clearSelection()
            #expect(titles(model) == ["나", "다"])
            model.undo()
            #expect(titles(model) == ["가", "나", "다"])
            model.redo()
            #expect(titles(model) == ["나", "다"])
        }
    }

    @Test func onlyASavedActionResolvesByEditing() throws {
        try using { model, _, _ in
            let key = try find("가", in: model)
            #expect(model.openImportedKey(key))
            model.draft.title = "새 이름"
            model.saveDraft()
            #expect(titles(model) == ["새 이름", "나", "다"], "A new caption decides nothing")

            model.draft.action = .nextPage
            #expect(titles(model).count == 3, "Not saved yet")
            model.saveDraft()
            #expect(titles(model) == ["나", "다"] && model.slots[7]?.action == .nextPage)
            model.undo()
            #expect(titles(model) == ["새 이름", "나", "다"])
            model.redo()
            #expect(titles(model) == ["나", "다"])
        }
    }

    // MARK: Jump

    @Test func openingAKeyReachesPagesAndFolders() throws {
        try using { model, _, before in
            let layout = model.layout
            for title in ["다", "가", "나"] {
                for start in [Profile.normal, .locked] {
                    model.activeProfile = .normal
                    model.navigate(to: before.normalStart)
                    model.activeProfile = start
                    let key = try find(title, in: model)
                    #expect(model.openImportedKey(key))
                    #expect(model.page == key.slot.page && model.selection == key.slot.index && !model.preview)
                    #expect(model.selectedEntry == key.entry)
                }
            }
            #expect(model.layout == layout && !model.hasUnsavedInput)
        }
    }

    @Test func openingAKeyLeavesTheHubAfterItsSheet() throws {
        try using { model, _, _ in
            var navigation = SettingsNavigation(.importing)
            navigation.open(.importedKeys, in: model)
            #expect(navigation.editor == .importedKeys && !navigation.canClose)
            navigation.leaveFromEditor()
            navigation.closeEditor() // The sheet's binding reports the same dismissal.
            navigation.open(.general, in: model)
            #expect(navigation.editor == nil && navigation.canClose)
            let leaves = navigation.finishLeaving()
            let leavesAgain = navigation.finishLeaving()
            #expect(leaves && !leavesAgain)

            navigation.open(.importedKeys, in: model)
            #expect(navigation.editor == .importedKeys)
            navigation.closeEditor()
            let leavesAfterClosing = navigation.finishLeaving()
            #expect(!leavesAfterClosing, "Closing the list returns to the hub")
        }
    }

    // MARK: Resolve

    @Test func resolvingOnlyRemovesTheIssueAndIsOneStep() throws {
        try using { model, store, before in
            for title in ["가", "다"] {
                let key = try find(title, in: model), old = model.layout
                #expect(model.resolveImportedKey(key))
                var expected = old, entry = key.entry
                entry.importIssue = nil
                try expected.set(entry, at: key.slot.index, on: key.slot.page)
                #expect(model.layout == expected && !titles(model).contains(title))
                let reloaded = try store.load()
                #expect(reloaded == expected)

                model.undo()
                #expect(model.layout == old && model.page == key.slot.page && model.selection == key.slot.index)
                model.redo()
                #expect(model.layout == expected)
            }
            #expect(titles(model) == ["나"])
            #expect(EditorModel(store: store).layout.unresolvedImports.count == 1)
            #expect(model.layout.lockedPages == before.lockedPages)
            #expect(model.layout.reachableLockedPages == before.reachableLockedPages)
            #expect(model.layout.pages.last.map(model.layout.lockableKeyCount) == 0)
        }
    }

    @Test func resolvingKeepsUnsavedInput() throws {
        try using { model, _, _ in
            let page = model.page
            model.select(4)
            model.draft.title = "다른 입력"
            model.select(7)
            model.draft.title = "작성 중"
            let draft = model.draft
            let key = try find("가", in: model)
            #expect(model.resolveImportedKey(key))
            #expect(model.page == page && model.selection == 7 && model.draft == draft && model.isDirty)
            #expect(model.hasDraft(at: 4))

            model.saveDraft()
            #expect(model.slots[7]?.tile.title == "작성 중" && titles(model) == ["나", "다"],
                    "Input from before must not bring the issue back")
            #expect(model.hasDraft(at: 4))
        }
    }

    @Test func undoOrderStaysValidWithUnsavedInput() throws {
        try using { model, _, _ in
            model.select(7)
            model.draft.title = "작성 중"
            let key = try find("가", in: model)
            #expect(model.resolveImportedKey(key))
            model.undo()
            #expect(!model.isDirty && titles(model) == ["나", "다"], "Unsaved input goes first")
            model.undo()
            #expect(titles(model) == ["가", "나", "다"])
            model.redo()
            model.redo()
            #expect(model.draft.title == "작성 중" && titles(model) == ["나", "다"])
        }
    }

    // MARK: Stale and blocked

    @Test func staleKeysAreRefused() throws {
        try using { model, _, _ in
            let key = try find("가", in: model)
            #expect(model.moveKey(from: 7, to: 14))
            let layout = model.layout
            #expect(!model.resolveImportedKey(key) && !model.openImportedKey(key))
            #expect(model.layout == layout && model.selection == 14)
        }
    }

    @Test func nothingIsResolvedWhileSavingIsBlocked() throws {
        try using { model, store, _ in
            let key = try find("가", in: model), layout = model.layout
            model.activeProfile = .locked
            #expect(!model.resolveImportedKey(key) && model.layout == layout)
            model.activeProfile = .normal

            var other = layout
            _ = try other.addPage()
            try store.save(other)
            #expect(!model.resolveImportedKey(key) && model.isProtected && model.layout == layout)
            let onDisk = try store.load()
            #expect(onDisk == other)
            #expect(!model.openImportedKey(key))
        }
    }

    @Test func selectionNeverPassesToAnotherKey() throws {
        try using { model, _, _ in
            var selection = ImportSelection()
            let first = try find("가", in: model)
            selection.select(first.slot, in: model.layout.unresolvedImports)
            #expect(selection.key == first)
            #expect(model.moveKey(from: 7, to: 14))
            selection.refresh(model.layout.unresolvedImports)
            #expect(selection.key == nil, "Another key is in the slot now")

            let last = try find("다", in: model)
            #expect(model.resolveImportedKey(last))
            selection.advance(to: 2, in: model.layout.unresolvedImports)
            #expect(selection.key?.entry.tile.title == "가")
            selection.advance(to: 0, in: [])
            #expect(selection.key == nil)
        }
    }
}
