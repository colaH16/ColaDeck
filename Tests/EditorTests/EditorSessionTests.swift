import AppKit
import DeckCore
import Testing
@testable import ColaDeck

// AC-042, AC-044, AC-045, AC-052

/// Leaving, saving, undoing and moving as the editor's views do it. No window, alert or device is used.
@MainActor
struct EditorSessionTests {
    private func using(_ board: Board = Board(first: []),
                       _ check: (EditorModel, BoardStore, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        try store.save(board)
        try check(EditorModel(store: store), store, url)
    }

    private func save(_ title: String, at index: Int, in model: EditorModel) {
        model.select(index)
        model.draft.title = title
        model.saveDraft()
        #expect(model.tile(at: index)?.title == title)
    }

    /// Answers without alerts, and counts what was shown.
    @MainActor private final class Answers {
        var choice = QuitGuard.Choice.cancel
        var acceptsTiming = false
        private(set) var questions: [QuitGuard.Question] = []
        private(set) var timings: [String] = []
        private(set) var reports: [String] = []

        var quitGuard: QuitGuard {
            QuitGuard(ask: { self.questions.append($0); return self.choice },
                      confirmTiming: { self.timings.append($0); return self.acceptsTiming },
                      report: { self.reports.append($0) })
        }
    }

    // MARK: Quitting

    @Test func quittingAsksOnlyAboutUnsavedInput() throws {
        try using { model, _, url in
            let answers = Answers()
            #expect(answers.quitGuard.allowsQuit(model) && answers.questions.isEmpty)

            let original = try Data(contentsOf: url)
            model.draft.title = "입력 중"
            #expect(!answers.quitGuard.allowsQuit(model))
            #expect(answers.questions == [.init(locations: model.unsavedLocations, block: nil)])
            #expect(model.draft.title == "입력 중" && model.isDirty)

            answers.choice = .discard
            #expect(answers.quitGuard.allowsQuit(model))
            #expect(try Data(contentsOf: url) == original)
        }
    }

    @Test func savingEverythingAllowsQuitting() throws {
        try using { (model, store, _) throws in
            model.draft.title = "하나"
            model.select(3)
            model.draft.title = "둘"
            let answers = Answers()
            answers.choice = .saveAll
            #expect(answers.quitGuard.allowsQuit(model))
            #expect(!model.needsReview && answers.reports.isEmpty)
            let saved = try store.load().slots(model.page)
            #expect(saved[0]?.tile.title == "하나" && saved[3]?.tile.title == "둘")
        }
    }

    @Test func failedSaveKeepsTheAppAndTheInput() throws {
        try using { model, _, url in
            let original = try Data(contentsOf: url)
            let tooLong = String(repeating: "가", count: DeckSpec.maxTitleLength + 1)
            model.draft.title = tooLong
            let answers = Answers()
            answers.choice = .saveAll
            #expect(!answers.quitGuard.allowsQuit(model))
            #expect(answers.reports.count == 1 && model.draft.title == tooLong)
            #expect(try Data(contentsOf: url) == original)
        }
    }

    @Test func previewCannotSaveBeforeQuitting() throws {
        try using { model, _, _ in
            model.draft.title = "입력 중"
            model.activeProfile = .locked
            let answers = Answers()
            answers.choice = .saveAll
            #expect(!answers.quitGuard.allowsQuit(model))
            #expect(answers.questions.first?.block != nil && model.preview)
            model.activeProfile = .normal
            #expect(model.draft.title == "입력 중")
        }
    }

    @Test func timingHasToBeAcceptedBeforeQuitting() throws {
        var board = Board(first: [])
        board.usesCommonTiming = false
        var key = Entry(tile: Tile(title: "녹화", symbol: "star", colorIndex: 1))
        key.action = .obs(.record)
        try board.set(key, at: 0, on: board.normalStart)
        try using(board) { (model, store, _) throws in
            model.draft.cancelOverride = false
            let answers = Answers()
            answers.choice = .saveAll
            #expect(!answers.quitGuard.allowsQuit(model))
            #expect(answers.timings.count == 1 && model.timingComparison == nil)
            #expect(model.draft.cancelOverride == false)
            #expect(try store.load() == board)

            answers.acceptsTiming = true
            #expect(answers.quitGuard.allowsQuit(model) && !model.needsReview)
            #expect(try store.load().usesCommonTiming)
        }
    }

    @Test func longListsAreShortened() {
        let locations = (1...10).map { "페이지 1 · \($0)번" }
        let text = QuitGuard.details(.init(locations: locations, block: "이유"))
        #expect(text.contains("• 페이지 1 · 8번") && !text.contains("9번"))
        #expect(text.contains("외 2곳") && text.hasSuffix("이유"))
    }

    // MARK: Unfinished selection

    @Test func modeSwitchAloneBlocksSavingEverything() throws {
        try using { model, _, _ in
            save("키", at: 0, in: model)
            let session = EditorSession(), before = model.draft
            model.chooseInput(.hold, with: &session.modeSwitch)
            #expect(session.isUnfinished(in: model) && !model.isDirty)
            model.setIncomplete(true) // As the inspector does.
            #expect(model.unsavedLocations.count == 1 && model.needsReview)
            session.saveAll(in: model)
            #expect(session.review == .check && session.failure != nil)

            session.dismissSheet(in: model)
            #expect(session.review == nil && session.isUnfinished(in: model))
            session.cancelSelection(in: model)
            #expect(model.draft == before && !model.needsReview && session.modeSwitch == InputModeSwitch())
        }
    }

    @Test func undoFirstCancelsTheSelection() throws {
        try using { model, _, _ in
            save("키", at: 0, in: model)
            let session = EditorSession(), layout = model.layout
            model.chooseInput(.hold, with: &session.modeSwitch)
            model.setIncomplete(true)
            #expect(session.redoTarget(in: model) == nil)
            #expect(session.perform(.undo, in: model))
            #expect(!session.isUnfinished(in: model) && model.layout == layout)

            model.activeProfile = .locked
            #expect(session.undoTarget(in: model) == nil && !session.perform(.undo, in: model))
        }
    }

    @Test func undoAndRedoReachTheDraft() throws {
        try using { model, _, _ in
            let session = EditorSession()
            #expect(!session.perform(.undo, in: model) && !session.perform(.redo, in: model))
            model.draft.title = "새 이름"
            #expect(session.undoTarget(in: model) != nil && session.perform(.undo, in: model))
            #expect(model.draft.title.isEmpty)
            #expect(session.perform(.redo, in: model) && model.draft.title == "새 이름")
        }
    }

    // MARK: Reloading

    @Test func reloadWaitsForADecision() throws {
        try using { (model, store, _) throws in
            let session = EditorSession()
            session.requestReload(of: model)
            #expect(session.review == nil)

            model.draft.title = "입력 중"
            var other = model.layout
            _ = try other.addPage()
            try store.save(other)
            session.requestReload(of: model)
            #expect(session.sheet(for: model) == .review(.reload))
            session.dismissSheet(in: model)
            #expect(session.review == nil && model.draft.title == "입력 중" && model.layout != other)

            session.requestReload(of: model)
            session.saveAll(in: model)
            #expect(session.review == .reload && session.failure != nil && model.isProtected)
            #expect(model.draft.title == "입력 중" && model.saveAllBlock != nil)

            session.discardAndReload(model)
            #expect(session.review == nil && model.layout == other && !model.needsReview)
        }
    }

    @Test func reviewOpensTheUnsavedKey() throws {
        try using { model, _, _ in
            let first = model.page
            model.select(6)
            model.draft.title = "여기"
            model.addPage()
            let session = EditorSession()
            session.startReview()
            let location = try #require(model.unsavedLocations.first)
            session.open(location, in: model)
            #expect(session.review == nil && model.page == first && model.selection == 6)
            #expect(model.draft.title == "여기")
        }
    }

    // MARK: Moving

    @Test func keysMoveAndSwapWithoutDragging() throws {
        try using { (model, store, _) throws in
            save("가", at: 0, in: model)
            save("나", at: 1, in: model)
            #expect(model.keyMove(from: 0, to: 1) == .swap && model.keyMove(from: 0, to: 5) == .move)
            #expect(model.keyMove(from: 0, to: 0) == nil && model.keyMove(from: 5, to: 0) == nil)
            #expect(model.moveKey(from: 0, to: 1))
            let saved = try store.load().slots(model.page)
            #expect(saved[0]?.tile.title == "나" && saved[1]?.tile.title == "가" && model.selection == 1)

            model.select(5)
            model.draft.title = "숨은 입력"
            #expect(model.keyMove(from: 0, to: 5) == nil && !model.moveKey(from: 0, to: 5))
            #expect(model.moveTitle(from: 0, to: 5).contains("저장 안 된 입력"))

            model.activeProfile = .locked
            #expect(!model.canMoveKey(at: 0) && !model.acceptsKey(at: 9) && !model.moveKey(from: 0, to: 9))
        }
    }

    @Test func backStaysInEveryFolder() throws {
        try using { model, _, _ in
            let folder = try #require(model.createFolder(name: "폴더"))
            model.navigate(to: folder)
            save("키", at: 1, in: model)
            #expect(model.slots[0]?.kind == .back && !model.canMoveKey(at: 0))
            #expect(model.keyMove(from: 0, to: 4) == nil && model.keyMove(from: 1, to: 0) == nil)
            #expect(model.keyMove(from: 1, to: 4) == .move)
        }
    }

    @Test func neighborsEndAtTheEdges() {
        #expect(DeckSpec.neighbor(of: 0, toward: .left) == nil && DeckSpec.neighbor(of: 0, toward: .up) == nil)
        #expect(DeckSpec.neighbor(of: 0, toward: .right) == 1 && DeckSpec.neighbor(of: 0, toward: .down) == 5)
        #expect(DeckSpec.neighbor(of: 14, toward: .right) == nil && DeckSpec.neighbor(of: 14, toward: .down) == nil)
        #expect(DeckSpec.neighbor(of: 5, toward: .left) == nil && DeckSpec.neighbor(of: 9, toward: .up) == 4)
    }

    // MARK: Keyboard

    private func event(_ text: String, _ flags: NSEvent.ModifierFlags, keyCode: UInt16 = 6) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: keyCode))
    }

    @Test func onlyPlainUndoShortcutsCount() throws {
        #expect(try HistoryCommand(event("z", .command)) == .undo)
        #expect(try HistoryCommand(event("Z", [.command, .shift])) == .redo)
        #expect(try HistoryCommand(event("ㅋ", .command)) == .undo)
        #expect(try HistoryCommand(event("z", [])) == nil)
        #expect(try HistoryCommand(event("z", [.command, .option])) == nil)
        #expect(try HistoryCommand(event(";", .command)) == nil) // The same key on Dvorak.
    }

    @Test func textAndRecordersKeepTheirKeys() {
        #expect(HistoryKeysView.yields(to: NSTextView()))
        #expect(HistoryKeysView.yields(to: ShortcutFieldView(session: ShortcutSession(isUnlocked: { true }))))
        #expect(!HistoryKeysView.yields(to: NSView()) && !HistoryKeysView.yields(to: nil))
    }
}
