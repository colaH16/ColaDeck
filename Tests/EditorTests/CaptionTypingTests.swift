import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-045

/// Typing as the caption fields report it: one session per field and focus, one call per keystroke.
@MainActor
struct CaptionTypingTests {
    private func using(_ check: (EditorModel) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store))
    }

    /// Adds the text to the caption, one character at a time.
    private func type(_ text: String, into caption: WritableKeyPath<TileDraft, String> = \.title,
                      _ session: UUID?, in model: EditorModel) {
        for character in text {
            model.typeCaption(model.draft[keyPath: caption] + String(character), into: caption, session: session)
        }
    }

    private func undoCount(_ model: EditorModel) -> Int {
        var count = 0
        while model.undoTitle != nil, count < 100 {
            model.undo()
            count += 1
        }
        return count
    }

    @Test func longTypingIsOneStepAndKeepsEarlierOnes() throws {
        try using { model in
            model.draft.colorIndex = 2
            let text = String(repeating: "가", count: 60)
            type(text, UUID(), in: model)
            #expect(model.draft.title == text)
            model.undo()
            #expect(model.draft.title.isEmpty && model.draft.colorIndex == 2)
            model.redo()
            #expect(model.draft.title == text && model.redoTitle == nil)
            #expect(undoCount(model) == 2 && !model.hasUnsavedInput)
        }
    }

    @Test func fieldsAndFocusSessionsAreSeparateSteps() throws {
        try using { model in
            type("이름", UUID(), in: model)
            type("둘째", into: \.subtitle, UUID(), in: model)
            type("표", UUID(), in: model) // Back in the first field.
            model.undo()
            #expect(model.draft.title == "이름" && model.draft.subtitle == "둘째")
            model.undo()
            #expect(model.draft.title == "이름" && model.draft.subtitle.isEmpty)
            model.undo()
            #expect(!model.isDirty && model.undoTitle == nil)
        }
    }

    @Test func textSetWithoutFocusIsNeverGrouped() throws {
        try using { model in
            type("가나다", nil, in: model)
            #expect(undoCount(model) == 3)
        }
    }

    @Test func anotherEditEndsTheGroup() throws {
        try using { model in
            let session = UUID()
            type("가나", session, in: model)
            model.draft.colorIndex = 3
            type("다라", session, in: model)
            model.undo()
            #expect(model.draft.title == "가나" && model.draft.colorIndex == 3)
            model.undo()
            #expect(model.draft.title == "가나" && model.draft.colorIndex == 0)
            model.undo()
            #expect(!model.isDirty && model.undoTitle == nil)
        }
    }

    @Test func anotherKeyEndsTheGroup() throws {
        try using { model in
            let session = UUID()
            type("가나", session, in: model)
            model.select(1)
            type("다라", session, in: model)
            model.undo()
            #expect(model.selection == 1 && !model.isDirty && model.hasDraft(at: 0))
            model.undo()
            #expect(!model.hasUnsavedInput && model.undoTitle == nil)
        }
    }

    @Test func savingEndsTheGroup() throws {
        try using { model in
            let session = UUID()
            type("가나", session, in: model)
            model.saveDraft()
            type("다라", session, in: model)
            #expect(model.draft.title == "가나다라")
            model.undo()
            #expect(!model.isDirty && model.selectedEntry?.tile.title == "가나")
            model.undo()
            #expect(model.selectedEntry == nil && model.undoTitle == nil)
        }
    }

    /// Saving another edit keeps this input, but typing on is a new step.
    @Test func boardEditEndsTheGroup() throws {
        try using { model in
            let session = UUID()
            type("가나", session, in: model)
            _ = try #require(model.createFolder(name: "안"))
            type("다라", session, in: model)
            model.undo()
            #expect(model.draft.title == "가나")
            model.undo()
            #expect(!model.isDirty && model.undoTitle != nil)
        }
    }

    @Test func undoAndRedoEndTheGroup() throws {
        try using { model in
            let session = UUID()
            model.draft.colorIndex = 2
            type("가나", session, in: model)
            model.undo()
            type("다라", session, in: model)
            #expect(model.draft.title == "다라" && model.redoTitle == nil)
            model.undo()
            model.redo()
            type("마", session, in: model)
            model.undo()
            #expect(model.draft.title == "다라")
            model.undo()
            #expect(model.draft.title.isEmpty && model.draft.colorIndex == 2)
        }
    }

    /// The undo of the text field arrives as more typing.
    @Test func nativeUndoLeavesNoPhantomSteps() throws {
        try using { model in
            let session = UUID()
            model.draft.colorIndex = 2
            type("가나다", session, in: model)
            model.typeCaption("가", into: \.title, session: session)
            model.undo()
            #expect(model.draft.title.isEmpty && model.draft.colorIndex == 2)
            model.redo()
            #expect(model.draft.title == "가")
            model.undo()

            // Undone all the way, the typing is no step at all.
            type("라마", session, in: model)
            model.typeCaption("", into: \.title, session: session)
            model.undo()
            #expect(!model.isDirty && model.undoTitle == nil)

            // The same focus can still start a new one.
            type("바사", session, in: model)
            model.typeCaption("", into: \.title, session: session)
            type("아자", session, in: model)
            #expect(undoCount(model) == 1 && !model.isDirty)
        }
    }

    @Test func separateGroupsStillKeepFiftySteps() throws {
        try using { model in
            for number in 1...55 {
                let session = UUID()
                model.typeCaption("", into: \.title, session: session)
                type("\(number)", session, in: model)
            }
            #expect(undoCount(model) == 50)
        }
    }

    @Test func previewIgnoresTyping() throws {
        try using { model in
            model.activeProfile = .locked
            type("가", UUID(), in: model)
            model.activeProfile = .normal
            #expect(!model.hasUnsavedInput && model.undoTitle == nil)
        }
    }
}
