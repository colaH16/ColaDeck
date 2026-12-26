import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-044, AC-045, AC-052

/// Undo, redo and saving everything at once, as edited through the model. No key is ever run.
@MainActor
struct EditorHistoryTests {
    /// Only with `allowingExposure` may a save open a page to the lock screen. Undo and redo ask on their own.
    private func using(_ board: Board = Board(first: []), allowingExposure: Bool = false,
                       _ check: (EditorModel, BoardStore, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        try store.save(board)
        try check(EditorModel(store: store, confirmPageExposure: { _ in allowingExposure }), store, url)
    }

    private func edit(_ model: EditorModel, _ index: Int, _ title: String) {
        model.select(index)
        model.draft.title = title
    }

    private func save(_ model: EditorModel, _ index: Int, _ title: String) {
        edit(model, index, title)
        model.saveDraft()
        #expect(model.selectedEntry?.tile.title == title && !model.isDirty)
    }

    private func title(_ model: EditorModel, _ index: Int) -> String? {
        model.tile(at: index)?.title
    }

    // MARK: Unsaved input

    @Test func draftStepsNeverTouchTheFile() throws {
        try using { model, _, url in
            let original = try Data(contentsOf: url)
            #expect(model.undoTitle == nil && model.redoTitle == nil)
            edit(model, 0, "가")
            edit(model, 3, "나")
            edit(model, 0, "다")
            model.draft.title = "다" // Not a change.

            model.undo()
            #expect(model.selection == 0 && model.draft.title == "가" && model.hasDraft(at: 3))
            model.undo()
            #expect(model.selection == 3 && !model.isDirty)
            model.undo()
            #expect(model.undoTitle == nil && !model.hasUnsavedInput)
            for _ in 0..<3 { model.redo() }
            #expect(model.redoTitle == nil && model.selection == 0 && model.draft.title == "다")
            #expect(model.draftEntries.map { $0.index } == [0, 3])
            #expect(try Data(contentsOf: url) == original)

            model.undo()
            edit(model, 5, "새 입력")
            #expect(model.redoTitle == nil)
        }
    }

    @Test func revertClearsOnlyItsKeyAndCanBeUndone() throws {
        try using { model, _, _ in
            edit(model, 1, "가")
            edit(model, 2, "나")
            model.revertDraft()
            #expect(!model.isDirty && model.hasDraft(at: 1))
            model.undo()
            #expect(model.selection == 2 && model.draft.title == "나")
        }
    }

    @Test func onlyTheLastFiftyStepsAreKept() throws {
        try using { model, _, _ in
            for number in 1...55 { model.draft.title = "\(number)" }
            var count = 0
            while model.undoTitle != nil, count < 100 {
                model.undo()
                count += 1
            }
            #expect(count == 50 && model.draft.title == "5")
            while model.redoTitle != nil, count < 200 {
                model.redo()
                count += 1
            }
            #expect(count == 100 && model.draft.title == "55")
        }
    }

    // MARK: Saving

    @Test func saveAllLeavesOneStepPerKeyByLastEdit() throws {
        try using { (model, store, _) throws in
            edit(model, 1, "가")
            edit(model, 2, "나")
            edit(model, 1, "다")
            #expect(model.saveAll())
            #expect(!model.hasUnsavedInput && model.unsavedLocations.isEmpty)
            #expect(try store.load() == model.layout)

            model.undo()
            #expect(title(model, 1) == nil && title(model, 2) == "나" && !model.hasUnsavedInput)
            #expect(try store.load() == model.layout)
            model.undo()
            #expect(title(model, 2) == nil && model.undoTitle == nil)
            model.redo()
            #expect(title(model, 1) == nil && title(model, 2) == "나")
            model.redo()
            #expect(title(model, 1) == "다" && model.redoTitle == nil)
            #expect(try store.load() == model.layout)
        }
    }

    @Test func savingOneKeyKeepsTheInputOfOthers() throws {
        try using { model, _, _ in
            edit(model, 1, "가")
            edit(model, 2, "나")
            save(model, 1, "다")
            #expect(model.hasDraft(at: 2))
            model.undo() // Unsaved input comes first.
            #expect(!model.hasUnsavedInput && title(model, 1) == "다")
            model.undo()
            #expect(title(model, 1) == nil && !model.hasUnsavedInput && model.undoTitle == nil)
        }
    }

    @Test func saveAllCoversFoldersAndSavesAllOrNothing() throws {
        try using { model, store, url in
            let root = model.page
            let folder = try #require(model.createFolder(name: "안"))
            edit(model, 1, "바깥")
            model.navigate(to: folder)
            edit(model, 3, String(repeating: "가", count: DeckSpec.maxTitleLength + 1))
            model.navigate(to: root)
            #expect(model.unsavedLocations == ["페이지 1 · 2번", "폴더 ‘안’ · 4번"])

            let original = try Data(contentsOf: url)
            #expect(!model.saveAll())
            #expect(model.status.text.contains("폴더 ‘안’ · 4번"))
            #expect(model.page == folder && model.selection == 3) // Where it has to be corrected.
            #expect(try Data(contentsOf: url) == original)
            #expect(model.draftEntries.map { $0.page } == [root, folder])

            model.draft.title = "안쪽"
            #expect(model.saveAll())
            let saved = try store.load()
            #expect(saved.slots(root)[1]?.tile.title == "바깥" && saved.slots(folder)[3]?.tile.title == "안쪽")
        }
    }

    @Test func failedSaveAllKeepsInputAndSteps() throws {
        try using { model, store, url in
            edit(model, 1, "가")
            edit(model, 2, "나")
            let before = model.layout
            let dir = url.deletingLastPathComponent().path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir) }
            #expect(!model.saveAll())
            #expect(model.layout == before && model.unsavedLocations.count == 2)
            #expect(try store.load() == before)
            model.undo()
            #expect(model.hasDraft(at: 1) && !model.hasDraft(at: 2))
        }
    }

    @Test func saveAllWaitsForConsentToCommonTiming() throws {
        var board = Board(first: [])
        board.usesCommonTiming = false
        try using(board) { model, store, url in
            let original = try Data(contentsOf: url)
            edit(model, 1, "보통")
            edit(model, 2, "이동")
            model.draft.longAction = .nextPage
            #expect(!model.saveAll())
            let text = try #require(model.timingComparison)
            #expect(text.contains("‘이동’") && text.contains("함께 저장할 키 1개") && text.contains("‘보통’"))
            #expect(!model.saveAll() && model.undoTitle == nil)
            #expect(try Data(contentsOf: url) == original)

            model.cancelTimingChange()
            #expect(model.unsavedLocations.count == 2)
            #expect(!model.saveAll())
            model.confirmTimingChange()
            #expect(!model.hasUnsavedInput && model.layout.usesCommonTiming)
            #expect(try store.load() == model.layout && model.occupiedCount == 2)
            model.undo()
            model.undo()
            #expect(!model.layout.usesCommonTiming && model.occupiedCount == 0)
        }
    }

    @Test func unfinishedChoiceBlocksSavingUntilTheKeyIsLeft() throws {
        try using { model, _, _ in
            edit(model, 1, "가")
            model.setIncomplete(true)
            model.saveDraft()
            #expect(model.isDirty && !model.saveAll())
            #expect(model.unsavedLocations == ["페이지 1 · 2번"])
            model.select(2)
            model.setIncomplete(true)
            #expect(model.unsavedLocations == ["페이지 1 · 2번", "페이지 1 · 3번"])
            model.select(1)
            #expect(model.unsavedLocations == ["페이지 1 · 2번"] && model.draft.title == "가")
            #expect(model.saveAll())
        }
    }

    @Test func previewSavesNothing() throws {
        try using { model, _, _ in
            edit(model, 1, "가")
            model.activeProfile = .locked
            #expect(!model.saveAll() && model.undoTitle == nil)
            model.undo()
            model.activeProfile = .normal
            #expect(model.hasDraft(at: 1) && model.undoTitle != nil)
        }
    }

    // MARK: Board edits

    @Test func occupiedKeysTradePlacesWithTheirInput() throws {
        try using { (model, store, _) throws in
            save(model, 1, "하나")
            save(model, 2, "둘")
            edit(model, 1, "초안 하나")
            edit(model, 2, "초안 둘")
            #expect(model.acceptDrop([model.dragPayload(for: 1)], at: 2))
            #expect(title(model, 1) == "둘" && title(model, 2) == "하나")
            #expect(model.selection == 2 && model.draft.title == "초안 하나")
            #expect(model.draftEntries.map { $0.draft.title } == ["초안 둘", "초안 하나"])

            // The earlier input now belongs to the new places.
            model.undo()
            #expect(!model.hasDraft(at: 1) && model.hasDraft(at: 2))
            model.undo()
            #expect(!model.hasUnsavedInput && title(model, 1) == "둘")
            model.undo()
            #expect(title(model, 1) == "하나" && title(model, 2) == "둘")
            for _ in 0..<3 { model.redo() }
            #expect(title(model, 2) == "하나")
            #expect(model.draftEntries.map { $0.draft.title } == ["초안 둘", "초안 하나"])
            #expect(try store.load() == model.layout)

            edit(model, 4, "빈 칸 입력")
            #expect(!model.acceptDrop([model.dragPayload(for: 1)], at: 4))
            #expect(model.draft.title == "빈 칸 입력")
        }
    }

    @Test func clearedKeyComesBackWithItsInput() throws {
        try using { model, _, _ in
            save(model, 1, "저장")
            edit(model, 1, "입력")
            model.clearSelection()
            #expect(title(model, 1) == nil && !model.isDirty)
            model.undo()
            #expect(title(model, 1) == "저장" && model.draft.title == "입력")
            model.redo()
            #expect(title(model, 1) == nil && !model.hasUnsavedInput)
        }
    }

    @Test func importIsOneStep() throws {
        try using { (model, store, _) throws in
            let before = model.layout
            let isImported = model.applyElgatoImport(expected: before) { board in
                var next = board
                _ = try next.addPage()
                _ = try next.addPage()
                return next
            }
            #expect(isImported && model.layout.pages.count == 3)
            let after = model.layout
            model.undo()
            #expect(model.layout == before && model.undoTitle == nil && model.page == before.normalStart)
            model.redo()
            #expect(try store.load() == after && model.layout == after)
        }
    }

    @Test func pressTimingIsNoStep() throws {
        try using { (model, store, _) throws in
            save(model, 1, "가")
            let settings = LongPressSettings(recognition: 80)
            #expect(model.applyTiming(settings, expected: model.layout))
            model.undo()
            #expect(title(model, 1) == nil && model.undoTitle == nil)
            #expect(try store.load().timing == settings)
            model.redo()
            #expect(title(model, 1) == "가" && model.layout.timing == settings)
        }
    }

    @Test func outsideChangesAreNeverOverwritten() throws {
        try using { (model, store, _) throws in
            save(model, 1, "가")
            var other = model.layout
            _ = try other.addPage()
            try store.save(other)
            model.undo()
            #expect(model.isProtected && model.undoTitle == nil && title(model, 1) == "가")
            #expect(!model.hasUnsavedInput)
            #expect(try store.load() == other)
            model.reload()
            #expect(!model.isProtected && model.layout == other && model.undoTitle == nil)
        }
    }

    // MARK: Lock screen

    @Test func returningToAShownKeyNeedsConsent() throws {
        // Hiding the last visible key also switches its page off, which undo has to bring back.
        for hasOtherKey in [true, false] {
            try using(allowingExposure: true) { (model, store, _) throws in
                let page = model.page
                if hasOtherKey {
                    edit(model, 5, "나")
                    model.draft.visible = true
                    model.saveDraft()
                }
                edit(model, 1, "가")
                model.draft.visible = true
                model.saveDraft()
                #expect(model.setPageLocked(page, enabled: true))
                let shown = model.layout
                #expect(shown.slots(page, locked: true)[1] != nil)
                model.draft.visible = false
                model.saveDraft()
                let hidden = model.layout
                #expect(hidden.lockedPages == (hasOtherKey ? [page] : []))
                #expect(hidden.slots(page, locked: true)[1] == nil)

                model.undo()
                #expect(model.historyWarning != nil && model.layout == hidden && model.undoTitle == nil)
                #expect(!model.saveAll())
                model.cancelHistory()
                #expect(model.historyWarning == nil && model.undoTitle != nil)
                #expect(try store.load() == hidden)

                model.undo()
                model.confirmHistory()
                #expect(model.historyWarning == nil && model.selectedEntry?.visible == true)
                #expect(model.layout == shown)
                #expect(try store.load() == shown)
                model.redo() // Hiding it again adds nothing.
                #expect(model.historyWarning == nil && model.layout == hidden)
            }
        }
    }

    @Test func unsavedPermissionNeedsConsentToo() throws {
        try using { model, _, _ in
            let light = HABinding(serverID: UUID(), entityID: "light.a", controlLocked: true)
            edit(model, 1, "조명")
            model.draft.visible = true
            model.draft.ha = light
            model.saveDraft()
            model.draft.ha?.controlLocked = false
            model.undo() // Back to what is saved.
            #expect(model.historyWarning == nil && model.draft.ha == light && !model.isDirty)

            edit(model, 2, "새 키")
            model.draft.visible = true
            model.undo()
            #expect(model.historyWarning == nil && !model.draft.visible)
            model.redo()
            #expect(model.historyWarning != nil && !model.draft.visible)
            model.draft.title = "바뀜" // Consent was asked for another state.
            #expect(model.historyWarning == nil)
            model.confirmHistory()
            #expect(!model.draft.visible && model.draft.title == "바뀜")
        }
    }

    @Test func movingAShownKeyAddsNothing() throws {
        try using(allowingExposure: true) { model, _, _ in
            edit(model, 1, "가")
            model.draft.visible = true
            model.saveDraft()
            #expect(model.setPageLocked(model.page, enabled: true))
            #expect(model.acceptDrop([model.dragPayload(for: 1)], at: 6))
            #expect(model.layout.slots(model.page, locked: true)[6] != nil)
            model.undo()
            #expect(model.historyWarning == nil && title(model, 1) == "가" && title(model, 6) == nil)
            #expect(model.layout.slots(model.page, locked: true)[1] != nil)
        }
    }

    // MARK: Folders

    @Test func folderWithUnsavedInputIsNotDeleted() throws {
        try using { model, _, _ in
            let folder = try #require(model.createFolder(name: "안"))
            model.navigate(to: folder)
            edit(model, 3, "입력")
            model.deleteFolder(folder)
            #expect(model.layout.contains(folder) && model.draft.title == "입력")
            model.revertDraft()

            model.goBack()
            edit(model, 1, "열기")
            model.draft.action = .folder(folder)
            model.deleteFolder(folder)
            #expect(model.layout.contains(folder) && model.draft.action == .folder(folder))
            model.revertDraft()
            model.deleteFolder(folder)
            #expect(!model.layout.contains(folder))
        }
    }
}
