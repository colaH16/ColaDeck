import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-047
/// New keys are named after their first input, saved keys only on request. Uses temporary boards only.
@MainActor
struct SuggestedFaceTests {
    private let server = UUID()
    private let mute = KeyAction.discord(DiscordBinding(.mute))

    private func usingStore(_ entry: Entry? = nil, _ check: (EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        var board = Board(first: [])
        board.usesCommonTiming = true
        if let entry { try board.set(entry, at: 0, on: board.normalStart) }
        try store.save(board)
        try check(EditorModel(store: store), store)
    }

    private func key(_ action: KeyAction?, long: KeyAction? = nil, title: String = "내 키",
                     symbol: String = "star.fill") -> Entry {
        var tile = Tile(title: title, symbol: symbol, colorIndex: 3)
        tile.subtitle = "둘째"
        var entry = Entry(tile: tile, visible: true)
        entry.action = action
        entry.longAction = long
        return entry
    }

    private func chooseOBS(_ action: OBSAction, longPress: Bool = false, in model: EditorModel) {
        var draft = model.draft
        let accepted = draft.chooseOBS(action, longPress: longPress)
        #expect(accepted)
        model.draft = draft
    }

    private func chooseDiscord(_ action: DiscordAction, longPress: Bool = false, in model: EditorModel) {
        var draft = model.draft
        let accepted = draft.chooseDiscord(action, mode: .press, longPress: longPress)
        #expect(accepted)
        model.draft = draft
    }

    private func setLocal(_ action: LocalAction, longPress: Bool = false, in model: EditorModel) {
        var draft = model.draft
        draft.setLocal(action, longPress: longPress)
        model.draft = draft
    }

    private func has(_ model: EditorModel, _ title: String, _ symbol: String) -> Bool {
        model.draft.title == title && model.draft.symbol == symbol
    }

    // MARK: New keys

    @Test(arguments: [false, true])
    func firstInputNamesANewKey(longPress: Bool) throws {
        try usingStore { model, _ in
            let folder = try #require(model.createFolder(name: "작업"))
            let steps = [MultiStep(command: .local(.media(.mute), wait: false)), MultiStep(command: .delay(5))]
            let list = MultiAction(name: "회의", steps: steps)
            #expect(model.saveMulti(list, replacing: nil))
            @MainActor func choosePage(_ service: ActionService) {
                var modeSwitch = InputModeSwitch()
                model.chooseService(service, longPress: longPress, with: &modeSwitch)
            }
            let cases: [(String, String, () -> Void)] = [
                (OBSAction.record.title, OBSAction.record.symbol,
                 { chooseOBS(.record, longPress: longPress, in: model) }),
                (DiscordAction.mute.title, DiscordAction.mute.symbol,
                 { chooseDiscord(.mute, longPress: longPress, in: model) }),
                (MediaAction.next.title, MediaAction.next.symbol,
                 { setLocal(.media(.next), longPress: longPress, in: model) }),
                (QuotaTarget.codex.suggestedTitle, QuotaTarget.symbol,
                 { model.chooseQuota(.codex, longPress: longPress) }),
                ("작업", "folder.fill", { model.linkFolder(folder, longPress: longPress) }),
                ("회의", MultiAction.symbol,
                 { model.linkMulti(list.id, at: MultiSlotLink(longPress: longPress, in: model)) }),
                ("이전", "chevron.left", { choosePage(.previousPage) }),
                ("다음", "chevron.right", { choosePage(.nextPage) })
            ]
            for (index, (title, symbol, choose)) in cases.enumerated() {
                model.select(index)
                choose()
                #expect(has(model, title, symbol), "\(title)")
                #expect(model.draft.boundAction(longPress: longPress) != nil)
                #expect(model.faceChange(longPress: longPress) == nil) // Looks as suggested already.
            }
        }
    }

    @Test func secondGestureDoesNotRenameAndReplacingTheFirstDoes() throws {
        try usingStore { model, _ in
            chooseOBS(.record, longPress: true, in: model)
            chooseDiscord(.mute, in: model)
            #expect(has(model, OBSAction.record.title, OBSAction.record.symbol))
            chooseDiscord(.deafen, in: model)
            #expect(has(model, OBSAction.record.title, OBSAction.record.symbol))

            model.select(1)
            model.chooseQuota(.claudeMax, longPress: true)
            model.chooseQuota(.codex, longPress: true)
            #expect(model.draft.title == QuotaTarget.codex.suggestedTitle)
            setLocal(.media(.next), longPress: true, in: model) // Another service does not keep a wrong name.
            #expect(has(model, MediaAction.next.title, MediaAction.next.symbol))
        }
    }

    @Test func typedNamesAndPickedIconsStayEvenIfTheyEqualTheSuggestion() throws {
        try usingStore { model, _ in
            model.typeCaption(OBSAction.record.title, into: \.title, session: nil)
            model.draft.chooseIcon(OBSAction.record.symbol, isNew: true)
            chooseOBS(.record, in: model)
            chooseOBS(.buffer, in: model)
            #expect(has(model, OBSAction.record.title, OBSAction.record.symbol))

            // The default icon was picked, so it is no blank to fill in. The title still is.
            model.select(1)
            model.draft.chooseIcon(TileDraft.blank.symbol, isNew: true)
            chooseOBS(.launch, in: model)
            #expect(has(model, OBSAction.launch.title, TileDraft.blank.symbol))

            // Picks the icon that was only suggested.
            model.select(2)
            chooseOBS(.record, in: model)
            model.draft.chooseIcon(OBSAction.record.symbol, isNew: true)
            chooseOBS(.buffer, in: model)
            #expect(has(model, OBSAction.buffer.title, OBSAction.record.symbol))

            model.select(3)
            model.chooseQuota(.claudeMax, longPress: false)
            model.draft.title = "임시"
            model.draft.title = QuotaTarget.claudeMax.suggestedTitle
            model.chooseQuota(.codex, longPress: false)
            #expect(model.draft.title == QuotaTarget.claudeMax.suggestedTitle)
        }
    }

    @Test func clearedNamesAndIconsStayCleared() throws {
        try usingStore { (model, store) throws in
            chooseOBS(.launch, in: model)
            model.draft.title = ""
            chooseOBS(.record, in: model)
            chooseDiscord(.mute, longPress: true, in: model)
            #expect(model.draft.title.isEmpty)
            model.saveDraft()
            #expect(try store.load().slots(model.page)[0]?.tile.title.isEmpty == true)

            model.select(1)
            model.draft.chooseIcon("", isNew: true)
            setLocal(.media(.next), in: model)
            #expect(has(model, MediaAction.next.title, ""))
        }
    }

    // AC-047
    @Test func blankNameOnAnIconAndExplicitlyRetypedSuggestionSurvive() throws {
        try usingStore { model, _ in
            model.draft.chooseIcon("heart.fill", isNew: true)
            model.draft.title = "이름"
            model.draft.title = ""
            chooseOBS(.launch, in: model)
            #expect(has(model, "", "heart.fill"))

            model.select(1)
            chooseOBS(.launch, in: model)
            model.typeCaption(OBSAction.launch.title, into: \.title, session: nil)
            chooseOBS(.record, in: model)
            #expect(has(model, OBSAction.launch.title, OBSAction.record.symbol))
        }
    }

    @Test func otherCaptionsAndColorsStay() throws {
        try usingStore { model, _ in
            model.draft.subtitle = "둘째"
            model.draft.colorIndex = 4
            chooseOBS(.launch, in: model)
            #expect(has(model, OBSAction.launch.title, OBSAction.launch.symbol))
            #expect(model.draft.subtitle == "둘째" && model.draft.colorIndex == 4)
        }
    }

    @Test func undoAndRedoKeepWhoChoseTheIcon() throws {
        try usingStore { model, _ in
            chooseOBS(.record, in: model)
            model.draft.chooseIcon(OBSAction.record.symbol, isNew: true)
            model.undo()
            model.redo()
            chooseOBS(.buffer, in: model)
            #expect(model.draft.symbol == OBSAction.record.symbol)
            model.undo()
            model.undo()
            chooseOBS(.buffer, in: model) // The pick was taken back.
            #expect(model.draft.symbol == OBSAction.buffer.symbol)
        }
    }

    // MARK: Saved keys

    @Test func savedKeysNeverChangeTheirFace() throws {
        // Blank, default and suggested faces are no exception.
        for (title, symbol) in [("내 키", "heart.fill"), ("", "star.fill"), (OBSAction.record.title, OBSAction.record.symbol)] {
            let entry = key(.obs(.record), title: title, symbol: symbol)
            try usingStore(entry) { model, store in
                let edits: [() -> Void] = [
                    { chooseOBS(.buffer, in: model) }, { chooseDiscord(.deafen, in: model) },
                    { setLocal(.media(.next), in: model) }, { model.chooseQuota(.codex, longPress: false) },
                    { model.chooseQuota(.claudePro, longPress: true) }, { model.chooseKind(.next) }
                ]
                for edit in edits {
                    edit()
                    #expect(has(model, title, symbol))
                    #expect(model.draft.subtitle == "둘째" && model.draft.colorIndex == 3)
                    #expect(model.draft.effectiveService == .recording && !model.draft.serviceLocked)
                }
                model.revertDraft()
                chooseDiscord(.mute, in: model)
                model.saveDraft()
                let saved = try #require(try store.load().slots(model.page)[0])
                #expect(saved.tile == entry.tile && saved.action == mute)
                #expect(saved.effectiveService == .recording && saved.serviceLocked != true)
            }
        }
    }

    @Test func savedStaticKeysStayStatic() throws {
        for longPress in [false, true] {
            let entry = key(longPress ? nil : .nextPage, long: longPress ? .nextPage : nil)
            try usingStore(entry) { model, store in
                chooseDiscord(.mute, longPress: longPress, in: model)
                #expect(model.draft.effectiveService == nil)
                model.saveDraft()
                let saved = try #require(try store.load().slots(model.page)[0])
                #expect(saved.tile == entry.tile && saved.effectiveService == nil && saved.serviceLocked != true)
            }
        }
    }

    @Test func savedValueStaysWithItsPermission() throws {
        var entry = key(.nextPage)
        entry.display = KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.room", showLocked: true)
        try usingStore(entry) { model, _ in
            chooseDiscord(.mute, in: model)
            #expect(model.draft.display == entry.display && model.draft.serviceDisplay == nil)
        }
    }

    // MARK: Preview and apply

    @Test func applyingChangesExactlyWhatThePreviewShows() throws {
        var entry = key(.quota(QuotaBinding(.codex, allowLocked: true)), long: mute)
        entry.serviceDisplay = .codex
        entry.serviceLocked = true
        try usingStore(entry) { model, _ in
            #expect(!model.isDirty)
            let before = model.draft
            let change = try #require(model.faceChange(longPress: true))
            #expect(change.currentTitle == "내 키" && change.currentSymbol == "star.fill")
            #expect(change.title == DiscordAction.mute.title && change.symbol == DiscordAction.mute.symbol)
            #expect(model.draft == before && !model.isDirty) // A preview changes nothing.

            #expect(model.applyFace(change))
            var expected = before
            expected.title = DiscordAction.mute.title
            expected.symbol = DiscordAction.mute.symbol
            #expect(model.draft == expected && model.selectedEntry == entry)
            #expect(model.faceChange(longPress: true) == nil)
            #expect(model.faceChange(longPress: false)?.title == QuotaTarget.codex.suggestedTitle)

            model.undo() // One step.
            #expect(!model.isDirty && model.undoTitle == nil)
            model.redo()
            #expect(model.draft == expected)
        }
    }

    @Test func previewListsOnlyWhatDiffers() throws {
        try usingStore(key(.nextPage, title: "다음")) { model, _ in
            let change = try #require(model.faceChange(longPress: false))
            #expect(change.title == nil && change.symbol == "chevron.right" && change.buttonTitle == "아이콘 적용")
            #expect(model.faceChange(longPress: true) == nil) // Does nothing.
            #expect(model.applyFace(change) && model.draft.title == "다음")
        }
    }

    @Test func staleOrLockedPreviewsAreNotApplied() throws {
        try usingStore(key(.nextPage)) { model, _ in
            let change = try #require(model.faceChange(longPress: false))
            model.draft.title = "새 이름"
            #expect(!model.applyFace(change) && model.draft.title == "새 이름")
            model.revertDraft()
            model.select(1)
            #expect(!model.applyFace(change) && !model.isDirty)
            model.select(0)
            model.activeProfile = .locked
            #expect(model.faceChange(longPress: false) == nil && !model.applyFace(change))
        }
    }

    @Test func deviceNamesAreSuggestedOnceTheyAreKnown() throws {
        let light = KeyAction.ha(HABinding(serverID: server, entityID: "light.a", controlLocked: true))
        try usingStore(key(light)) { model, _ in
            let unnamed = try #require(model.faceChange(longPress: false))
            #expect(unnamed.title == nil && unnamed.symbol == "lightbulb.fill")
            model.rememberTitle("다른 서버", of: "light.a", on: UUID())
            #expect(model.faceChange(longPress: false) == unnamed)
            model.rememberTitle("거실 조명", of: "light.a", on: server)
            let named = try #require(model.faceChange(longPress: false))
            #expect(named.title == "거실 조명" && !model.isDirty)
            #expect(model.applyFace(named) && model.draft.action == light)
        }
    }

    @Test func appliedFaceOfANewKeyIsAChoice() throws {
        try usingStore { model, _ in
            chooseOBS(.record, in: model)
            chooseDiscord(.mute, longPress: true, in: model)
            let change = try #require(model.faceChange(longPress: true))
            #expect(model.applyFace(change))
            chooseDiscord(.deafen, longPress: true, in: model)
            #expect(has(model, DiscordAction.mute.title, DiscordAction.mute.symbol))
        }
    }
}
