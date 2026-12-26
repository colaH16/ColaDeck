import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-044

/// Saving while the file has become unusable. Uses real stores in temporary folders only.
@MainActor
struct PreservedInputTests {
    private static let damaged = Data("broken".utf8)

    /// Answers without alerts, and can interfere while the timing is being confirmed.
    @MainActor private final class Answers {
        var choice = QuitGuard.Choice.saveAll
        var acceptsTiming = true
        var duringTiming: @MainActor () -> Void = {}
        private(set) var questions: [QuitGuard.Question] = []
        private(set) var timings: [String] = []
        private(set) var reports: [String] = []

        var quitGuard: QuitGuard {
            QuitGuard(ask: { self.questions.append($0); return self.choice },
                      confirmTiming: {
                          self.timings.append($0)
                          self.duringTiming()
                          return self.acceptsTiming
                      },
                      report: { self.reports.append($0) })
        }
    }

    /// A board with the old delays, and a key at 0 that has to switch them once its setting changes.
    private func legacyBoard() throws -> Board {
        var board = Board(first: [])
        board.usesCommonTiming = false
        var key = Entry(tile: Tile(title: "녹화", symbol: "star", colorIndex: 1))
        key.action = .obs(.record)
        try board.set(key, at: 0, on: board.normalStart)
        return board
    }

    private func using(_ board: Board, _ check: (EditorModel, BoardStore, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        try store.save(board)
        try check(EditorModel(store: store), store, url)
    }

    /// Leaves a key that needs the new timing at 0, and an ordinary one at 3.
    private func editTwoKeys(_ model: EditorModel, second title: String = "둘") {
        model.select(0)
        model.draft.cancelOverride = false
        model.select(3)
        model.draft.title = title
    }

    /// Everything a blocked model may show about input that was set aside.
    private func expectBlocked(_ model: EditorModel, preserving count: Int) {
        #expect(model.diagnostic != nil && model.isProtected)
        #expect(!model.saveAll())
        #expect(model.layout == Board(first: []))
        #expect(model.draftEntries.isEmpty && model.unsavedLocations.isEmpty && !model.isDirty)
        #expect(model.timingComparison == nil && model.undoTitle == nil)
        #expect(model.preservedInputCount == count && model.needsReview == (count > 0))
    }

    // MARK: Quitting

    @Test func corruptionDuringTimingConfirmationCancelsQuitting() throws {
        let board = try legacyBoard()
        try using(board) { (model, store, url) throws in
            let original = try Data(contentsOf: url)
            editTwoKeys(model)
            let answers = Answers()
            answers.duringTiming = { try? Self.damaged.write(to: url) }
            #expect(!answers.quitGuard.allowsQuit(model))
            #expect(answers.timings.count == 1 && answers.reports.count == 1)
            expectBlocked(model, preserving: 2)
            #expect(try Data(contentsOf: url) == Self.damaged)

            // Asked again, only the number of keys is told, and saving is no way out.
            #expect(!answers.quitGuard.allowsQuit(model))
            let question = try #require(answers.questions.last)
            #expect(question.locations.isEmpty && question.preserved == 2 && question.block != nil)
            #expect(QuitGuard.title(question).contains("2곳"))
            guard case .failed = model.saveEverything() else {
                Issue.record("보관 중인 입력은 저장된 것이 아닙니다.")
                return
            }
            answers.choice = .discard
            #expect(answers.quitGuard.allowsQuit(model))

            try original.write(to: url)
            model.retryLoad()
            #expect(model.diagnostic == nil && !model.isProtected && model.layout == board)
            #expect(model.preservedInputCount == 0 && model.draftEntries.count == 2)
            #expect(model.draftEntries.first?.draft.cancelOverride == false)

            answers.choice = .saveAll
            answers.duringTiming = {}
            #expect(answers.quitGuard.allowsQuit(model))
            let saved = try store.load()
            #expect(saved.usesCommonTiming && saved.slots(board.normalStart)[3]?.tile.title == "둘")
        }
    }

    @Test func singleKeyWithoutOtherInputAlsoCancelsQuitting() throws {
        try using(legacyBoard()) { (model, _, url) throws in
            model.draft.cancelOverride = false
            let answers = Answers()
            answers.duringTiming = { try? Self.damaged.write(to: url) }
            #expect(!answers.quitGuard.allowsQuit(model))
            #expect(answers.reports.count == 1)
            expectBlocked(model, preserving: 1)
        }
    }

    @Test func pendingSingleKeyIsNotSavedBeforeTheOthers() throws {
        let board = try legacyBoard()
        try using(board) { (model, store, url) throws in
            let original = try Data(contentsOf: url)
            let tooLong = String(repeating: "가", count: DeckSpec.maxTitleLength + 1)
            editTwoKeys(model, second: tooLong)
            model.select(0)
            model.saveDraft()
            #expect(model.timingComparison != nil)

            let answers = Answers()
            #expect(!answers.quitGuard.allowsQuit(model))
            #expect(answers.reports.count == 1)
            #expect(try Data(contentsOf: url) == original)
            #expect(model.draftEntries.count == 2 && model.timingComparison == nil)

            model.select(3)
            model.draft.title = "둘"
            model.select(0)
            model.saveDraft()
            let single = try #require(model.timingComparison)
            #expect(answers.quitGuard.allowsQuit(model))
            #expect(answers.timings.count == 1 && answers.timings.first != single) // Lists both keys.
            let saved = try store.load().slots(board.normalStart)
            #expect(saved[0]?.cancelOverride == false && saved[3]?.tile.title == "둘")
        }
    }

    // MARK: Session

    @Test func failedTimingInTheEditorLeavesNoSheetBehind() throws {
        try using(legacyBoard()) { (model, _, url) throws in
            let original = try Data(contentsOf: url)
            let session = EditorSession()
            editTwoKeys(model)
            session.startReview()
            session.saveAll(in: model)
            #expect(model.timingComparison != nil)
            try Self.damaged.write(to: url)
            session.confirmTiming(in: model)
            expectBlocked(model, preserving: 2)
            #expect(session.review == nil && session.sheet(for: model) == nil)

            session.requestReload(of: model) // Still damaged.
            expectBlocked(model, preserving: 2)
            try original.write(to: url)
            session.requestReload(of: model)
            #expect(model.diagnostic == nil && model.draftEntries.count == 2)
            #expect(session.sheet(for: model) == nil)
        }
    }

    // MARK: Reloading

    @Test func retryKeepsInputAndExplicitReloadDropsIt() throws {
        let board = Board(first: [])
        try using(board) { (model, _, url) throws in
            let original = try Data(contentsOf: url)
            model.draft.title = "입력"
            try Self.damaged.write(to: url)
            model.addPage() // Any save finds the damage, not only one of the draft.
            expectBlocked(model, preserving: 1)
            let first = try #require(model.diagnostic)

            model.retryLoad()
            expectBlocked(model, preserving: 1)
            #expect(model.diagnostic?.id != first.id)

            model.reload()
            expectBlocked(model, preserving: 0)
            try original.write(to: url)
            model.retryLoad()
            #expect(model.diagnostic == nil && model.layout == board && !model.needsReview)
        }
    }

    @Test func anotherBoardAfterRecoveryIsAConflict() throws {
        let board = Board(first: [])
        try using(board) { (model, store, url) throws in
            let original = try Data(contentsOf: url)
            model.draft.title = "입력"
            try Self.damaged.write(to: url)
            model.saveDraft()
            expectBlocked(model, preserving: 1)

            try original.write(to: url)
            var other = board
            _ = try other.addPage()
            try store.save(other)
            model.retryLoad()
            #expect(model.diagnostic == nil && model.isProtected && model.draft.title == "입력")
            model.saveDraft()
            #expect(!model.saveAll())
            #expect(try store.load() == other)

            let session = EditorSession()
            session.requestReload(of: model)
            #expect(session.review == .reload && model.draft.title == "입력")
            session.discardAndReload(model)
            #expect(model.layout == other && !model.isProtected && !model.needsReview)
        }
    }
}
