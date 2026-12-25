import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// Click/long-click and hold are exclusive, and only an explicit choice moves a key between them.
@MainActor
struct HoldEditorTests {
    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    private func draft(_ action: KeyAction?, long: KeyAction? = nil, title: String = "내 키") -> TileDraft {
        var draft = TileDraft(title: title, symbol: "heart.fill", colorIndex: 2)
        draft.action = action
        draft.longAction = long
        return draft
    }

    @Test func modesSplitDiscordActions() {
        #expect(DiscordAction.allCases.filter(KeyInputMode.press.allows) == [.mute, .deafen])
        #expect(DiscordAction.allCases.filter(KeyInputMode.hold.allows) == [.talk, .silence])
    }

    @Test(arguments: [DiscordAction.mute, .talk])
    func switchWaitsForAnActionOrReturn(action: DiscordAction) {
        let current = draft(.discord(DiscordBinding(action)))
        let other: InputChoice = current.inputChoice == .press ? .hold : .press
        var modeSwitch = InputModeSwitch()
        #expect(!modeSwitch.isPending(for: current))

        modeSwitch.request(other, for: current)
        #expect(modeSwitch.choice(for: current) == other)
        #expect(InputChoice(modeSwitch.mode(for: current)) == other)
        #expect(modeSwitch.isPending(for: current))
        modeSwitch.settle(from: current.inputChoice, to: current.inputChoice, isEdited: true)
        #expect(modeSwitch.isPending(for: current))

        modeSwitch.request(current.inputChoice, for: current)
        #expect(modeSwitch == InputModeSwitch())
    }

    @Test func settledSwitchDoesNotOutliveRevert() {
        let saved = draft(.discord(DiscordBinding(.mute)))
        var edited = saved
        var modeSwitch = InputModeSwitch()
        modeSwitch.request(.hold, for: saved)
        let accepted = edited.chooseDiscord(.talk, mode: .hold, longPress: false)
        #expect(accepted)
        #expect(!modeSwitch.isPending(for: edited))
        modeSwitch.settle(from: saved.inputChoice, to: edited.inputChoice, isEdited: true)
        #expect(modeSwitch.choice(for: saved) == .press)
        #expect(!modeSwitch.isPending(for: saved))
    }

    @Test func clearingTheHoldActionCompletesTheSwitchToPress() {
        var current = draft(.discord(DiscordBinding(.talk)))
        var modeSwitch = InputModeSwitch()
        modeSwitch.request(.press, for: current)
        current.bind(nil, longPress: false)
        #expect(!modeSwitch.isPending(for: current))
        // The click editor stays open for the next choice.
        modeSwitch.settle(from: .hold, to: current.inputChoice, isEdited: true)
        #expect(modeSwitch.choice(for: current) == .press)
    }

    /// They stay what they are until a hold action is picked, so the hold has to wait like any other.
    @Test func navigationKeysWaitForAHoldAction() {
        for kind in [KeyKind.folder, .previous, .next] {
            var key = draft(nil)
            key.kind = kind
            var modeSwitch = InputModeSwitch()
            #expect(!modeSwitch.isPending(for: key))
            modeSwitch.request(.hold, for: key)
            #expect(modeSwitch.isPending(for: key))
            modeSwitch.request(.press, for: key)
            #expect(modeSwitch == InputModeSwitch())
        }
        var back = draft(nil)
        back.kind = .back
        var modeSwitch = InputModeSwitch()
        modeSwitch.request(.hold, for: back)
        #expect(!modeSwitch.isPending(for: back))
    }

    @Test func incompatibleChoicesLeaveTheDraftAlone() {
        let original = draft(.obs(.launch), long: .nextPage)
        let rejected: [(DiscordAction, KeyInputMode, Bool)] = [
            (.talk, .press, false), (.silence, .press, false), (.talk, .press, true), (.silence, .press, true),
            (.mute, .hold, false), (.deafen, .hold, false), (.talk, .hold, true)
        ]
        for (action, mode, longPress) in rejected {
            var current = original
            let accepted = current.chooseDiscord(action, mode: mode, longPress: longPress)
            #expect(!accepted)
            #expect(current == original)
        }
        // A long press cannot be added while the tap is still a hold.
        let hold = draft(.discord(DiscordBinding(.talk)))
        var current = hold
        let accepted = current.chooseDiscord(.mute, mode: .press, longPress: true)
        #expect(!accepted)
        #expect(current == hold)
    }

    @Test func choosingKeepsCustomNamesOnly() {
        var custom = draft(.discord(DiscordBinding(.mute)))
        let customAccepted = custom.chooseDiscord(.talk, mode: .hold, longPress: false)
        #expect(customAccepted)
        #expect(custom.title == "내 키")
        #expect(custom.symbol == "heart.fill")

        var automatic = TileDraft.blank
        let first = automatic.chooseDiscord(.mute, mode: .press, longPress: false)
        let second = automatic.chooseDiscord(.silence, mode: .hold, longPress: false)
        #expect(first && second)
        #expect(automatic.title == DiscordAction.silence.title)
        #expect(automatic.symbol == DiscordAction.silence.symbol)
    }

    @Test(arguments: [DiscordAction.talk, .silence])
    func holdIsStoredAloneAndCanBeReverted(action: DiscordAction) throws {
        try usingStore { model, store in
            model.draft = draft(.discord(DiscordBinding(.mute)), long: .nextPage)
            model.saveDraft()
            let saved = try #require(model.selectedEntry)
            #expect(saved.longAction == .nextPage)

            var next = model.draft
            let accepted = next.chooseDiscord(action, mode: .hold, longPress: false)
            #expect(accepted)
            model.draft = next
            #expect(model.draft.action == .discord(DiscordBinding(action)))
            #expect(model.draft.longAction == nil)
            #expect(model.selectedEntry == saved)

            model.revertDraft()
            #expect(model.draft == TileDraft(entry: saved))

            model.draft = next
            model.saveDraft()
            let board = try store.load()
            let stored = try #require(board.slots(model.page)[model.selection])
            #expect(stored.action == .discord(DiscordBinding(action)))
            #expect(stored.longAction == nil)
            #expect(stored.tile.title == "내 키")
        }
    }
}
