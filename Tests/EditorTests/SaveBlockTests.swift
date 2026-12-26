import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// The footer explains why saving is off, and is silent exactly when saving is possible.
@MainActor
struct SaveBlockTests {
    private struct LoadFailure: Error {}

    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    /// The reason without a pending mode, checked against the real save predicate.
    private func block(_ model: EditorModel) -> SaveBlock? {
        let block = model.saveBlock(awaitsAction: false)
        #expect((block == nil) == model.canSave)
        return block
    }

    private func saveKey(_ model: EditorModel) {
        model.draft.title = "내 키"
        model.saveDraft()
        #expect(model.isSelectionOccupied && !model.isDirty)
    }

    @Test func explicitlySelectingTheDefaultIconAlsoWorks() throws {
        try usingStore { model, store in
            model.draft.chooseIcon(TileDraft.blank.symbol, isNew: true)
            #expect(block(model) == nil)
            model.saveDraft()
            let reopened = EditorModel(store: store)
            #expect(reopened.isSelectionOccupied && reopened.draft.symbol == TileDraft.blank.symbol)
            #expect(reopened.draft.title.isEmpty && !model.isDirty)
        }
    }

    // MARK: Title

    @Test func untouchedBlankGetsANeutralHint() throws {
        try usingStore { model, _ in
            let hint = SaveBlock.missingTitle(isNew: true)
            #expect(block(model) == hint)
            #expect(hint.isNeutral && hint.place == .display)

            model.draft.colorIndex = 1 // Only the default icon would be on the key.
            #expect(model.isDirty && block(model) == hint)
            model.draft.symbol = "heart.fill"
            #expect(block(model) == nil)
            model.draft.symbol = TileDraft.blank.symbol
            model.draft.title = "내 키"
            #expect(block(model) == nil)
        }
    }

    @Test func savedKeyWithoutNameAndIconNeedsAttention() throws {
        try usingStore { model, _ in
            saveKey(model)
            model.draft.title = ""
            #expect(block(model) == nil) // Its icon is left.
            model.draft.symbol = ""
            let reason = SaveBlock.missingTitle(isNew: false)
            #expect(block(model) == reason && !reason.isNeutral)
        }
    }

    @Test(arguments: [" ", "   ", "\t", " \n "])
    func whitespaceIsNoTitle(title: String) throws {
        try usingStore { model, _ in
            model.draft.title = title
            #expect(block(model) == .whitespaceTitle)
            #expect(!SaveBlock.whitespaceTitle.isNeutral)
        }
    }

    @Test func titleLimitsMatchTheSaveRules() throws {
        try usingStore { model, _ in
            let longest = String(repeating: "가", count: DeckSpec.maxTitleLength)
            model.draft.title = "  \(longest)  " // Surrounding spaces do not count.
            #expect(block(model) == nil)
            model.draft.title = " \(longest)나다 "
            #expect(block(model) == .titleTooLong(excess: 2))
            #expect(SaveBlock.titleTooLong(excess: 2).text.contains("2자"))

            model.draft.title = "e" + String(repeating: "\u{301}", count: Tile.maxTitleBytes)
            #expect(model.draft.trimmedTitle.count == 1)
            #expect(block(model) == .titleTooLarge)
        }
    }

    // MARK: Display

    @Test func sensorHasToBeChosen() throws {
        try usingStore { model, _ in
            saveKey(model)
            model.chooseSensorDisplay(server: UUID())
            #expect(block(model) == .missingSensor)
            #expect(SaveBlock.missingSensor.place == .display)
            model.draft.display?.entityID = "sensor.room"
            #expect(block(model) == nil)
        }
    }

    @Test func alertNeedsASensorAndThenAThreshold() throws {
        try usingStore { model, _ in
            let climate = HABinding(serverID: UUID(), entityID: "climate.a")
            let folder = try #require(model.createFolder(name: "에어컨", climate: climate))
            model.navigate(to: folder)
            model.select(1)
            model.chooseClimateReadout(.filterAlert)
            model.setAlertUsesHours(true)
            #expect(block(model) == .missingSensor)
            model.draft.display?.entityID = "sensor.filter_hours"
            #expect(block(model) == .invalidThreshold)
            model.setAlertHours(KeyDisplay.alertHourRange.upperBound + 1)
            #expect(block(model) == .invalidThreshold)
            #expect(SaveBlock.invalidThreshold.text.contains("1~99999"))
            model.setAlertHours(2_000)
            #expect(block(model) == nil)
        }
    }

    @Test func iconAndColorAreChecked() throws {
        try usingStore { model, _ in
            model.draft.title = "내 키"
            model.draft.symbol = ""
            #expect(block(model) == nil)
            model.draft.symbol = String(repeating: "a", count: DeckSpec.maxSymbolLength + 1)
            #expect(block(model) == .invalidIcon)
            model.draft.symbol = "star.fill"
            model.draft.colorIndex = DeckSpec.colorCount
            #expect(block(model) == .invalidIcon)
        }
    }

    // MARK: Input

    @Test(arguments: [false, true])
    func invalidTargetNamesItsSlotButNotItself(longPress: Bool) throws {
        let targets: [LocalAction] = [.url(""), .url("example.com/Secret"), .app("/Secret"), .file("Secret"),
                                      .folder("Secret")]
        for target in targets {
            try usingStore { model, _ in
                saveKey(model)
                model.draft.bind(.local(target), longPress: longPress)
                let reason = try #require(block(model))
                #expect(reason == .invalidTarget(target.kind, longPress: longPress))
                #expect(reason.place == .input && !reason.isNeutral)
                #expect(reason.text.contains(longPress ? "길게 누르기" : "짧게 누르기"))
                #expect(!reason.text.contains("Secret"))
            }
        }
    }

    @Test func pendingModeBlocksEvenAValidOrUnchangedKey() throws {
        try usingStore { model, _ in
            #expect(model.saveBlock(awaitsAction: true) == .awaitsAction)
            saveKey(model)
            #expect(model.saveBlock(awaitsAction: true) == .awaitsAction)
            model.draft.title = "새 이름"
            #expect(model.canSave && model.saveBlock(awaitsAction: true) == .awaitsAction)
            #expect(model.saveBlock(awaitsAction: false) == nil)
            #expect(SaveBlock.awaitsAction.place == .input)
        }
    }

    @Test func missingTargetIsExplainedButBlocksNothingElse() throws {
        try usingStore { model, _ in
            #expect(model.saveBlock(awaitsAction: false, awaitsTarget: true) == .missingTitle(isNew: true))
            saveKey(model)
            #expect(model.saveBlock(awaitsAction: false, awaitsTarget: true) == .awaitsTarget)
            #expect(model.saveBlock(awaitsAction: true, awaitsTarget: true) == .awaitsAction)
            #expect(SaveBlock.awaitsTarget.isNeutral && SaveBlock.awaitsTarget.place == .input)
            model.draft.title = "새 이름"
            #expect(model.canSave && model.saveBlock(awaitsAction: false, awaitsTarget: true) == nil)
        }
    }

    // MARK: Whole key

    @Test func reasonsFollowOneAnotherUntilTheKeyIsValid() throws {
        try usingStore { model, _ in
            model.draft.action = .local(.url("example"))
            #expect(block(model) == .missingTitle(isNew: true))
            model.draft.display = KeyDisplay(kind: .sensor, serverID: UUID(), entityID: "")
            #expect(block(model) == .missingSensor) // A value needs no name.
            model.draft.title = "내 키"
            model.draft.display = nil
            #expect(block(model) == .invalidTarget(.url, longPress: false))
            model.draft.action = .local(.url("https://example.com"))
            #expect(block(model) == nil)
        }
    }

    @Test func unchangedKeyHasNothingToSave() throws {
        try usingStore { model, _ in
            saveKey(model)
            #expect(block(model) == .unchanged && SaveBlock.unchanged.isNeutral)
            model.draft.title = "새 이름"
            #expect(block(model) == nil)
            model.revertDraft()
            #expect(block(model) == .unchanged)
        }
    }

    @Test func previewComesBeforeProblemsOfTheDraft() throws {
        try usingStore { model, _ in
            model.draft.title = " "
            model.activeProfile = .locked
            #expect(block(model) == .preview && SaveBlock.preview.isNeutral)
            #expect(model.saveBlock(awaitsAction: true) == .preview)
            model.activeProfile = .normal
            #expect(block(model) == .whitespaceTitle)
        }
    }

    @Test func protectedBoardExplainsHowToContinue() throws {
        try usingStore { model, store in
            var other = model.layout
            _ = try other.addPage()
            try store.save(other)
            saveConflict(model)
            #expect(model.isProtected && model.diagnostic == nil)
            #expect(block(model) == .conflict)
            #expect(model.saveBlock(awaitsAction: true) == .conflict)

            let failed = EditorModel(store: store, load: { throw LoadFailure() })
            #expect(failed.diagnostic != nil)
            #expect(block(failed) == .unavailable)
        }
    }

    private func saveConflict(_ model: EditorModel) {
        model.draft.title = "내 키"
        model.saveDraft()
        #expect(model.isDirty)
    }

    @Test func textStartsWithThePlaceToCorrect() {
        #expect(SaveBlock.whitespaceTitle.text.hasPrefix("‘표시’ 탭 · "))
        #expect(SaveBlock.awaitsAction.text.hasPrefix("‘입력’ 탭 · "))
        #expect(SaveBlock.unchanged.text == "저장할 변경 사항이 없습니다.")
    }
}
