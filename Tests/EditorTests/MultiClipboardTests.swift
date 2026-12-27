import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-065. All targets and session states are synthetic. No commands are executed.
struct MultiClipboardTests {
    private let chord = ShortcutChord(keyCode: 40, modifiers: .command)

    private func sourceList() -> MultiAction {
        let app = AppTarget(path: "/Example/Portal.app",
                            bundleID: "com.apple.Safari.WebApp.00000000-0000-4000-8000-000000000001",
                            identity: "fixture", isWebApp: true)
        let open = MultiStep(command: .local(.openApp(app), wait: true), continueOnFailure: true)
        let shortcut = MultiStep(command: .shortcut(chord, openedBy: open.id), continueOnFailure: true)
        return MultiAction(name: "원본", steps: [open, MultiStep(command: .delay(5)), shortcut])
    }

    @Test(arguments: [false, true])
    func shortcutBringsAFreshLauncherEvenWhenIDsAlreadyExist(move: Bool) throws {
        var board = Board(first: [])
        let source = sourceList()
        let destination = MultiAction(name: "대상", steps: [source.steps[0], MultiStep(command: .page(board.normalStart))])
        try board.saveMulti(source)
        try board.saveMulti(destination)
        let before = board
        var edit = MultiListEdit(editing: destination)
        let id = try edit.pasteStep(source, id: source.steps[2].id, move: move, in: board)
        let open = edit.steps[1]
        let shortcut = edit.steps[2]
        #expect(edit.steps.count == 4 && edit.steps.first == destination.steps.first)
        #expect(edit.steps.last == destination.steps.last && edit.problem(in: board) == nil)
        #expect(open.id != source.steps[0].id && open.command == source.steps[0].command)
        #expect(shortcut.id == id && id != source.steps[2].id)
        #expect(shortcut.command == .shortcut(chord, openedBy: open.id))
        #expect(open.continueOnFailure && shortcut.continueOnFailure)
        #expect((edit.moving != nil) == move)
        #expect(board == before)
    }

    @Test func sourceAndDestinationMustStillMatchAndTheSourceMustRemainUsable() throws {
        var board = Board(first: [])
        let source = sourceList()
        let short = MultiAction(name: "최소", steps: Array(source.steps.prefix(2)))
        try board.saveMulti(source)
        try board.saveMulti(short)
        var edit = MultiListEdit(editing: short)
        let initial = edit
        #expect(throws: MultiPasteProblem.source(.step(index: 1, .missingApp))) {
            try edit.pasteStep(source, id: source.steps[0].id, move: true, in: board)
        }
        #expect(throws: MultiPasteProblem.sameList) {
            try edit.pasteStep(short, id: short.steps[1].id, move: false, in: board)
        }
        var new = MultiListEdit(new: "")
        #expect(throws: MultiPasteProblem.source(.tooFewSteps)) {
            try new.pasteStep(short, id: short.steps[1].id, move: true, in: board)
        }
        try new.pasteStep(short, id: short.steps[1].id, move: false, in: board)
        #expect(new.steps.count == 1 && new.moving == nil)
        #expect(throws: MultiPasteProblem.saveFirst) {
            try new.stepClip(new.steps[0].id, cut: true, in: board)
        }
        var changed = short
        changed.name = "변경"
        try board.saveMulti(changed)
        #expect(throws: MultiPasteProblem.sourceChanged) {
            try new.pasteStep(short, id: short.steps[1].id, move: false, in: board)
        }
        #expect(throws: MultiPasteProblem.destinationChanged) {
            try edit.pasteStep(source, id: source.steps[2].id, move: true, in: board)
        }
        #expect(edit == initial)
    }

    @Test func noPartialInsertionAtCapacityOrWithInvalidNavigationOrDelay() throws {
        var board = Board(first: [])
        let source = sourceList()
        try board.saveMulti(source)
        var edit = MultiListEdit(new: "목록")
        for _ in 0..<8 { edit.apply(MultiStep(command: .delay(1))) }
        edit.apply(MultiStep(command: .page(board.normalStart)))
        let initial = edit
        #expect(throws: MultiPasteProblem.destination(.tooManySteps)) {
            try edit.pasteStep(source, id: source.steps[2].id, move: true, in: board)
        }
        #expect(throws: MultiPasteProblem.destination(.step(index: 8, .notLast))) {
            try edit.pasteSteps([MultiStep(command: .page(board.normalStart))], in: board)
        }
        #expect(edit == initial)
        var delays = MultiListEdit(new: "")
        for _ in 0..<5 { delays.apply(MultiStep(command: .delay(100))) }
        #expect(throws: MultiPasteProblem.destination(.delayLimit)) {
            try delays.pasteSteps([MultiStep(command: .delay(100))], in: board)
        }
        #expect(delays.steps.count == 5)
    }

    @Test func pendingMoveSurvivesNeitherClipboardLossNorDestructiveEdits() throws {
        var board = Board(first: [])
        let source = sourceList()
        let id = source.steps[2].id
        try board.saveMulti(source)
        var edit = MultiListEdit(new: "목록")
        let clip = try MultiListEdit(editing: source).stepClip(id, cut: true, in: board)
        let copied = try edit.pasteStep(source, id: id, move: true, in: board)
        let pending = edit
        #expect(edit.moveProblem(in: board, clipboard: clip) == nil)
        #expect(edit.moveProblem(in: board, clipboard: nil) == .clipboardCleared)
        #expect(throws: MultiPasteProblem.pendingMove) {
            try edit.pasteStep(source, id: source.steps[1].id, move: true, in: board)
        }
        #expect(edit == pending)
        edit.apply(MultiStep(id: copied, command: .delay(1)))
        #expect(edit.moveProblem(in: board, clipboard: clip) == .changedMove)
        edit = pending
        edit.shift(copied, by: -1)
        #expect(edit.moveProblem(in: board, clipboard: clip) == .changedMove)
        edit = pending
        edit.remove(copied)
        #expect(edit.moveProblem(in: board, clipboard: clip) == .changedMove)
        edit.moving = nil
        #expect(edit.moveProblem(in: board, clipboard: clip) == nil && board.multi(source.id) == source)
    }

    @MainActor @Test(arguments: [false, true])
    func cutAndOptionPasteMoveOnlyTheShortcutOnSave(cut: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        let source = sourceList()
        let id = source.steps[2].id
        var board = Board(first: [])
        try board.saveMulti(source)
        try store.save(board)
        let model = EditorModel(store: store, clipboardSession: { .unlocked })
        model.clipboard = try MultiListEdit(editing: source).stepClip(id, cut: cut, in: board)
        var edit = MultiListEdit(new: "대상")
        try edit.pasteStep(source, id: id, move: true, in: board)
        let move = try #require(edit.moving)
        try #expect(store.load() == board)
        for session in [ConsoleSession.locked, .unknown] {
            let blocked = EditorModel(store: store, clipboardSession: { session })
            blocked.clipboard = model.clipboard
            #expect(!blocked.saveMulti(edit.result, replacing: nil, moving: move))
            #expect(blocked.layout == board)
        }
        model.activeProfile = .locked
        #expect(!model.saveMulti(edit.result, replacing: nil, moving: move))
        model.activeProfile = .normal
        model.clipboard = try MultiListEdit(editing: source).stepClip(id, cut: cut, in: board)
        var modified = edit
        modified.remove(modified.steps[1].id)
        modified.apply(MultiStep(command: .delay(3)))
        #expect(!model.saveMulti(modified.result, replacing: nil, moving: move))
        try #expect(store.load() == board && model.clipboard != nil)
        #expect(model.saveMulti(edit.result, replacing: nil, moving: move))
        let after = try store.load()
        #expect(after.multi(source.id)?.steps == Array(source.steps.prefix(2)))
        #expect(after.multi(edit.list.id) == edit.result && model.clipboard == nil)
        model.undo()
        try #expect(store.load() == board)
        model.redo()
        try #expect(store.load() == after)
    }
}
