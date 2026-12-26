import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-047

/// Where the inspector starts for each key, and the consent it needs before a key loses its inputs.
@MainActor
struct InputChangeTests {
    private let server = UUID()

    /// Follows the model as the inspector does, without a window.
    @MainActor private final class Inspector {
        let model: EditorModel
        let session: EditorSession
        var tab = InspectorTab.display
        private var seen: InputState

        init(_ model: EditorModel, session: EditorSession = EditorSession()) {
            self.model = model
            self.session = session
            seen = model.inputState(with: session.modeSwitch)
            follow(from: seen, to: seen)
            update()
        }

        var choice: InputChoice { session.modeSwitch.choice(for: model.draft) }

        func update() {
            for _ in 0..<5 {
                let old = seen
                seen = model.inputState(with: session.modeSwitch)
                if seen == old { return }
                follow(from: old, to: seen)
            }
            Issue.record("The inspector never settles")
        }

        private func follow(from old: InputState, to new: InputState) {
            model.followInput(from: old, to: new, with: &session.modeSwitch, showing: &tab)
            model.setIncomplete(session.isUnfinished(in: model))
        }

        func request(_ choice: InputChoice) -> InputChange? {
            let change = model.requestInput(choice, with: &session.modeSwitch, showing: &tab)
            update()
            return change
        }

        func confirm(_ change: InputChange) {
            model.confirmInput(change, with: &session.modeSwitch, showing: &tab)
            update()
        }
    }

    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    private func save(_ action: KeyAction?, long: KeyAction? = nil, at index: Int, in model: EditorModel) {
        model.select(index)
        var draft = model.draft
        draft.title = "키"
        draft.bind(action, longPress: false)
        if let long { draft.bind(long, longPress: true) }
        model.draft = draft
        model.saveDraft()
        #expect(model.isSelectionOccupied && !model.isDirty)
    }

    // MARK: New keys

    // AC-047
    @Test func newKeyStartsWithBothClicks() throws {
        try usingStore { model, _ in
            let inspector = Inspector(model)
            for index in [0, 7] {
                model.select(index)
                inspector.update()
                #expect(inspector.tab == .input && inspector.choice == .press)
                for longPress in [false, true] {
                    #expect(model.shownService(longPress: longPress, with: inspector.session.modeSwitch) == .unassigned)
                }
                // Looking at a free slot is no unsaved input.
                #expect(!model.isDirty && !model.needsReview && !inspector.session.isUnfinished(in: model))
            }
        }
    }

    // AC-047
    @Test func newKeyInAClimateFolderHasNoServiceYet() throws {
        try usingStore { model, _ in
            let climate = HABinding(serverID: server, entityID: "climate.a")
            let folder = try #require(model.createFolder(name: "에어컨", climate: climate))
            let inspector = Inspector(model)
            model.navigate(to: folder)
            model.select(1)
            inspector.update()
            #expect(inspector.tab == .input && inspector.choice == .press)
            #expect(model.shownService(longPress: false, with: inspector.session.modeSwitch) == .unassigned)

            // The presets are still there once Home Assistant is chosen.
            model.chooseService(.ha, longPress: false, with: &inspector.session.modeSwitch)
            #expect(model.shownService(longPress: false, with: inspector.session.modeSwitch) == .ha)
            model.chooseService(.unassigned, longPress: false, with: &inspector.session.modeSwitch)
            #expect(model.shownService(longPress: false, with: inspector.session.modeSwitch) == .unassigned)
            #expect(!inspector.session.isUnfinished(in: model) && !model.isDirty)
        }
    }

    // AC-047
    @Test func readOnlyLeadsANewKeyToItsDisplay() throws {
        try usingStore { (model, store) throws in
            let inspector = Inspector(model)
            #expect(inspector.request(.readOnly) == nil)
            #expect(inspector.tab == .display && inspector.choice == .readOnly && !model.isDirty)

            model.draft.title = "메모"
            inspector.update()
            model.saveDraft()
            inspector.update()
            #expect(inspector.tab == .display && inspector.choice == .readOnly)
            #expect(try store.load().slots(model.page)[0]?.action == nil)
        }
    }

    // AC-047
    @Test func keyAddedWithoutActionsBecomesReadOnly() throws {
        try usingStore { model, _ in
            let inspector = Inspector(model)
            model.draft.title = "메모"
            inspector.update()
            #expect(inspector.choice == .press)
            model.saveDraft()
            inspector.update()
            #expect(model.isSelectionOccupied && inspector.choice == .readOnly)
        }
    }

    // AC-047
    @Test func cancelledHoldReturnsANewKeyToClicks() throws {
        try usingStore { model, _ in
            let inspector = Inspector(model)
            #expect(inspector.request(.hold) == nil)
            #expect(inspector.session.isUnfinished(in: model) && !model.saveAll())
            #expect(inspector.session.perform(.undo, in: model))
            inspector.update()
            #expect(inspector.choice == .press && inspector.tab == .input && !model.needsReview)
        }
    }

    // AC-047
    @Test func cancellingOrUndoingAfterNamingKeepsBothClickEditors() throws {
        try usingStore { model, _ in
            let inspector = Inspector(model)
            model.draft.title = "조명"
            inspector.update()
            for undo in [true, false] {
                model.chooseService(.ha, longPress: false, with: &inspector.session.modeSwitch)
                inspector.update()
                if undo {
                    #expect(inspector.session.perform(.undo, in: model))
                } else {
                    inspector.session.modeSwitch = model.openingSwitch
                    model.setIncomplete(false)
                }
                inspector.update()
                #expect(inspector.choice == .press && inspector.tab == .input && model.draft.title == "조명")
            }
            let picked = model.chooseAction(.obs(.record), longPress: false, mode: .press,
                                            with: &inspector.session.modeSwitch)
            #expect(picked && model.draft.obs == .record)
            inspector.update()
            model.undo()
            inspector.update()
            #expect(inspector.choice == .press && inspector.tab == .input && model.draft.title == "조명")
            #expect(model.draft.action == nil && !inspector.session.isUnfinished(in: model))
        }
    }

    // AC-047
    @Test func undoingAnUnfinishedTargetFromDisplayRestoresBothClicks() throws {
        try usingStore { model, _ in
            let inspector = Inspector(model)
            model.draft.title = "조명"
            model.chooseService(.ha, longPress: true, with: &inspector.session.modeSwitch)
            inspector.update()
            inspector.tab = .display
            #expect(inspector.session.perform(.undo, in: model))
            inspector.update()
            #expect(inspector.tab == .display && model.draft.title == "조명")
            inspector.tab = .input
            #expect(inspector.choice == .press && !inspector.session.isUnfinished(in: model))
            #expect(model.shownService(longPress: true, with: inspector.session.modeSwitch) == .unassigned)
        }
    }

    // MARK: Existing keys

    // AC-047
    @Test func savedKeysStartWithTheModeTheyHave() throws {
        try usingStore { model, _ in
            save(.nextPage, at: 0, in: model)
            save(.discord(DiscordBinding(.talk)), at: 1, in: model)
            save(nil, at: 2, in: model)
            let inspector = Inspector(model)
            let expected: [(InputChoice, InspectorTab)] = [(.press, .input), (.hold, .input), (.readOnly, .display)]
            for (index, state) in expected.enumerated() {
                model.select(9)
                inspector.update()
                model.select(index)
                inspector.update()
                #expect(inspector.choice == state.0 && inspector.tab == state.1)
                #expect(!model.isDirty && !model.needsReview)
            }
        }
    }

    // AC-047
    @Test func clearedKeyStartsLikeANewOne() throws {
        try usingStore { model, _ in
            save(nil, at: 0, in: model)
            let inspector = Inspector(model)
            #expect(inspector.tab == .display && inspector.choice == .readOnly)
            model.clearSelection()
            inspector.update()
            #expect(inspector.tab == .input && inspector.choice == .press && !model.isDirty)
        }
    }

    // AC-047
    @Test func undoKeepsTheTab() throws {
        try usingStore { model, _ in
            let inspector = Inspector(model)
            inspector.tab = .display
            model.draft.title = "이름"
            inspector.update()
            model.undo()
            inspector.update()
            #expect(model.draft.title.isEmpty && inspector.tab == .display && inspector.choice == .press)
        }
    }

    // AC-047
    @Test func unfinishedChoiceOutlivesTheWindow() throws {
        try usingStore { model, _ in
            save(nil, at: 0, in: model)
            let first = Inspector(model)
            #expect(first.request(.hold) == nil)
            let second = Inspector(model, session: first.session)
            #expect(second.tab == .input && second.choice == .hold && second.session.isUnfinished(in: model))
        }
    }

    // AC-047
    @Test func backKeyAndLockedPreviewStayAsTheyAre() throws {
        try usingStore { model, _ in
            save(.nextPage, at: 0, in: model)
            let folder = try #require(model.createFolder(name: "폴더"))
            let inspector = Inspector(model)
            model.navigate(to: folder)
            inspector.update()
            #expect(model.draft.kind == .back && inspector.tab == .display)
            let back = model.draft
            for choice in InputChoice.allCases {
                #expect(inspector.request(choice) == nil && model.inputLosses(for: choice).isEmpty)
            }
            #expect(model.draft == back && !model.isDirty && inspector.session.modeSwitch == InputModeSwitch())

            model.goBack()
            model.activeProfile = .locked
            inspector.update()
            for choice in InputChoice.allCases { #expect(inspector.request(choice) == nil) }
            #expect(inspector.session.modeSwitch == InputModeSwitch() && !model.needsReview)
        }
    }

    // MARK: Consent

    // AC-047
    @Test func readOnlyAsksAndDecliningKeepsEverything() throws {
        try usingStore { (model, store) throws in
            var draft = TileDraft(title: "조명", symbol: "bolt.fill", colorIndex: 4)
            draft.visible = true
            draft.action = .ha(HABinding(serverID: server, entityID: "light.a", controlLocked: true))
            draft.longAction = .discord(DiscordBinding(.mute, muteWhileLocked: true))
            model.draft = draft
            model.saveDraft()
            let inspector = Inspector(model), saved = model.draft, layout = model.layout
            #expect(saved.ha?.controlLocked == true)

            // A service being opened survives as well.
            model.chooseService(.obs, longPress: true, with: &inspector.session.modeSwitch)
            inspector.update()
            let modeSwitch = inspector.session.modeSwitch
            let change = try #require(inspector.request(.readOnly))
            #expect(change.losses == ["짧게 누르기: Home Assistant ‘light.a’",
                                      "길게 누르기: Discord \(DiscordAction.mute.title)"])
            #expect(change.losses.allSatisfy { change.message.contains($0) })
            #expect(model.draft == saved && !model.isDirty && inspector.tab == .input)
            #expect(inspector.session.modeSwitch == modeSwitch && inspector.choice == .press)

            inspector.confirm(change)
            #expect(model.draft.action == nil && model.draft.longAction == nil && model.draft.visible)
            #expect(model.draft.title == "조명" && model.draft.symbol == "bolt.fill")
            #expect(inspector.tab == .display && inspector.choice == .readOnly)
            #expect(!inspector.session.isUnfinished(in: model) && model.canSave)
            #expect(try store.load() == layout)

            // Nothing is left to lose on the way back.
            #expect(inspector.request(.press) == nil && model.draft == saved)
        }
    }

    /// The button in the Discord editor asks through the same request.
    // AC-047
    @Test func discordSwitchAsksInBothDirections() throws {
        try usingStore { model, _ in
            save(.discord(DiscordBinding(.mute)), long: .nextPage, at: 0, in: model)
            save(.discord(DiscordBinding(.talk)), at: 1, in: model)
            let expected: [(KeyInputMode, [String])] = [
                (.hold, ["짧게 누르기: Discord \(DiscordAction.mute.title)", "길게 누르기: 다음 페이지"]),
                (.press, ["누르는 동안: Discord \(DiscordAction.talk.title)"])
            ]
            for (index, (mode, losses)) in expected.enumerated() {
                model.select(index)
                let inspector = Inspector(model), saved = model.draft
                let change = try #require(inspector.request(InputChoice(mode)))
                #expect(change.losses == losses && inspector.session.modeSwitch == InputModeSwitch())

                // Even then the key keeps its action until another one is picked.
                inspector.confirm(change)
                #expect(inspector.choice == InputChoice(mode) && inspector.session.isUnfinished(in: model))
                #expect(model.draft == saved && !model.isDirty && !model.saveAll())
                #expect(inspector.request(saved.inputChoice) == nil)
                #expect(inspector.session.modeSwitch == InputModeSwitch() && model.draft == saved)
            }
        }
    }

    // AC-047
    @Test func builtInLongPressIsListedOnlyIfTheKeyHasIt() throws {
        let climate = KeyAction.ha(HABinding(serverID: server, entityID: "climate.a"))
        let defaults: [(KeyAction, String)] = [
            (.obs(.record), "길게 누르기: 기본 동작(녹화 종료)"),
            (.obs(.buffer), "길게 누르기: 기본 동작(리플레이 종료)"),
            (climate, "길게 누르기: 기본 동작(에어컨 프리셋 폴더 열기)")
        ]
        for (action, loss) in defaults {
            try usingStore { model, _ in
                model.draft.bind(action, longPress: false)
                for choice in [InputChoice.readOnly, .hold] {
                    #expect(model.inputLosses(for: choice).count == 2 && model.inputLosses(for: choice).last == loss)
                }
                model.draft.bind(nil, longPress: true)
                #expect(model.inputLosses(for: .readOnly).count == 1)
                model.draft.bind(.nextPage, longPress: true)
                #expect(model.inputLosses(for: .readOnly).last == "길게 누르기: 다음 페이지")
            }
        }
    }

    // AC-047
    @Test func navigationKeysListTheirBuiltInPress() throws {
        try usingStore { model, _ in
            model.chooseKind(.next)
            #expect(model.inputLosses(for: .readOnly) == ["짧게 누르기: 다음 페이지"])
            model.chooseKind(.folder)
            #expect(model.inputLosses(for: .hold) == ["짧게 누르기: 새 폴더 열기"])
            model.saveDraft()
            let child = try #require(model.selectedEntry?.child)
            let name = try #require(model.layout.folderName(child))
            #expect(model.inputLosses(for: .readOnly) == ["짧게 누르기: 폴더 ‘\(name)’"])
        }
    }

    // AC-047
    @Test func staleConsentChangesNothing() throws {
        let changes: [@MainActor (EditorModel) -> Void] = [
            { $0.draft.bind(.previousPage, longPress: false) },
            { $0.select(1) },
            { $0.activeProfile = .locked },
            { $0.reload() }
        ]
        for change in changes {
            try usingStore { model, _ in
                save(.nextPage, at: 1, in: model)
                save(.nextPage, at: 0, in: model)
                let inspector = Inspector(model)
                let question = try #require(inspector.request(.readOnly))
                #expect(model.canConfirm(question))
                change(model)
                inspector.update()
                let draft = model.draft, layout = model.layout, modeSwitch = inspector.session.modeSwitch
                #expect(!model.canConfirm(question))
                inspector.confirm(question)
                #expect(model.draft == draft && model.layout == layout && inspector.session.modeSwitch == modeSwitch)
                model.activeProfile = .normal
                #expect(model.draft.action != nil)
            }
        }
    }
}
