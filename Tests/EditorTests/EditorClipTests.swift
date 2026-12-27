import AppKit
import DeckCore
import Testing
@testable import ColaDeck

@MainActor
struct EditorClipTests {
    private func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags,
                     _ type: NSEvent.EventType = .keyDown) throws -> ClipCommand? {
        let event = try #require(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        return ClipCommand(event)
    }

    @Test func commandAndControlShortcuts() throws {
        for flags in [NSEvent.ModifierFlags.command, .control] {
            #expect(try key("c", 8, flags) == .copy)
            #expect(try key("x", 7, flags) == .cut)
            #expect(try key("v", 9, flags) == .paste)
            #expect(try key("ㅊ", 8, flags) == .copy)
            #expect(try key("ㅌ", 7, flags) == .cut)
            #expect(try key("ㅍ", 9, flags) == .paste)
        }
        #expect(try key("\u{16}", 9, .control) == .paste)
        #expect(try key("v", 9, [.command, .option]) == .move)
        #expect(try key("ㅍ", 9, [.command, .option]) == .move)
        #expect(try key("V", 9, [.command, .capsLock]) == .paste)
    }

    @Test func doesNotTakeOtherShortcutsOrText() throws {
        #expect(try key("v", 9, []) == nil)
        #expect(try key("v", 9, .command, .keyUp) == nil)
        #expect(try key("v", 9, [.control, .option]) == nil)
        #expect(try key("x", 7, [.command, .shift]) == nil)
        #expect(try key("c", 8, [.command, .option]) == nil)
        #expect(try key("q", 8, .command) == nil)
        #expect(try key("z", 6, .command) == nil)
        #expect(HistoryKeysView.yields(to: NSTextView()))
        #expect(HistoryKeysView.yields(to: ShortcutFieldView(session: ShortcutSession(isUnlocked: { true }))))
    }

    @Test func savingAMoveRechecksBothListsAndClipboard() throws {
        let selected = MultiStep(command: .delay(8))
        let pair = [MultiStep(command: .delay(1)), MultiStep(command: .delay(2))]
        let source = MultiAction(name: "원본", steps: pair + [selected])
        let destination = MultiAction(name: "대상", steps: pair)
        var board = Board(first: [])
        try board.saveMulti(source)
        try board.saveMulti(destination)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        try store.save(board)
        var screen = ConsoleSession.unlocked
        let model = EditorModel(store: store, clipboardSession: { screen })
        var edit = MultiListEdit(editing: destination)
        try edit.pasteStep(source, id: selected.id, move: true, in: board)
        let move = try #require(edit.moving)
        func save() -> Bool { model.saveMulti(edit.result, replacing: destination, moving: move) }
        model.clipboard = .step(source, pair[0].id, cut: true)
        #expect(!save())
        model.clipboard = .step(source, selected.id, cut: true)
        screen = .locked
        #expect(!save())
        screen = .unlocked
        try #expect(store.load() == board)
        var newer = destination
        newer.name = "다른 편집"
        #expect(model.saveMulti(newer, replacing: destination))
        #expect(!save())
        try #expect(store.load().multi(source.id) == source)
        try #expect(store.load().multi(destination.id) == newer)
    }
}
