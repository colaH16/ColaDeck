import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// Keys without a name or an icon, as edited and saved through the model.
@MainActor
struct OptionalFaceEditorTests {
    private let server = UUID()

    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    private func save(_ model: EditorModel, _ title: String, _ symbol: String = "heart.fill", subtitle: String = "") {
        var draft = TileDraft(title: title, symbol: symbol, colorIndex: 1)
        draft.subtitle = subtitle
        model.draft = draft
        model.saveDraft()
        #expect(model.isSelectionOccupied && !model.isDirty)
    }

    private func stored(_ store: BoardStore, _ model: EditorModel) throws -> Entry {
        try #require(try store.load().slots(model.page)[model.selection])
    }

    // MARK: Saving

    @Test func aCaptionOrAnIconCanBeSavedAlone() throws {
        try usingStore { model, store in
            let faces = [("", "heart.fill", ""), ("이름", "", ""), ("", "", "둘째"), ("  ", "bolt.fill", "")]
            for (index, face) in faces.enumerated() {
                model.select(index)
                save(model, face.0, face.1, subtitle: face.2)
                let tile = try stored(store, model).tile
                #expect(tile.title == face.0.trimmingCharacters(in: .whitespaces) && tile.symbol == face.1)
                #expect(tile.subtitle == (face.2.isEmpty ? nil : face.2))
            }
        }
    }

    @Test func strayEditsDoNotAddAKeyWithTheDefaultIcon() throws {
        try usingStore { model, store in
            let before = try store.load()
            model.draft.colorIndex = 3
            model.draft.visible = true
            model.chooseStaticDisplay()
            #expect(model.isDirty && !model.canSave)
            model.saveDraft()
            #expect(try store.load() == before)

            model.draft.symbol = "" // Neither is a key without anything on it.
            #expect(model.saveBlock(awaitsAction: false) == .missingTitle(isNew: true))
        }
    }

    // MARK: Cleared titles

    @Test func aClearedTitleStaysClearedWhenTheActionChanges() throws {
        try usingStore { model, store in
            save(model, "내 키")
            for isSaved in [false, true] {
                model.draft.title = ""
                if isSaved { model.saveDraft() }
                var draft = model.draft
                let chosen = draft.chooseOBS(.launch, longPress: false)
                #expect(chosen)
                draft.setLocal(.url("https://example.com"), longPress: true)
                model.draft = draft
                #expect(model.draft.title.isEmpty && model.draft.symbol == "heart.fill")
                if !isSaved { model.revertDraft() }
            }
            model.saveDraft()
            let saved = try stored(store, model)
            #expect(saved.tile.title.isEmpty)

            model.chooseKind(.next)
            #expect(model.draft.title.isEmpty && model.draft.symbol == "heart.fill") // AC-047
            model.draft.title = "다시"
            #expect(model.draft.title == "다시")
        }
    }

    // AC-047
    @Test func suggestedTitlesStayOnceTheyAreSaved() throws {
        try usingStore { model, _ in
            var draft = model.draft
            draft.setLocal(.media(.playPause), longPress: false)
            model.draft = draft
            model.saveDraft()
            #expect(model.draft.title == MediaAction.playPause.title)
            draft = model.draft
            draft.setLocal(.media(.next), longPress: false)
            model.draft = draft
            #expect(model.draft.action == .local(.media(.next)))
            #expect(model.draft.title == MediaAction.playPause.title)
            #expect(model.draft.symbol == MediaAction.playPause.symbol)
        }
    }

    @Test func newKeysAreStillNamedAfterTheirAction() throws {
        try usingStore { model, _ in
            model.draft.title = "가"
            model.draft.title = ""
            var draft = model.draft
            let chosen = draft.chooseOBS(.launch, longPress: false)
            #expect(chosen)
            model.draft = draft
            #expect(model.draft.title == OBSAction.launch.title && model.draft.symbol == OBSAction.launch.symbol)
        }
    }

    @Test func presetsAndFoldersKeepTheirNames() throws {
        try usingStore { model, store in
            save(model, "", subtitle: "거실")
            model.draft.ha = HABinding(serverID: server, entityID: "climate.a")
            model.saveDraft()
            let folder = try #require(model.layout.folderIDs.first)
            #expect(model.label(for: folder) == "거실")

            model.navigate(to: folder)
            model.select(1)
            model.draft.preset = ClimatePreset(serverID: server, climateID: "climate.a",
                                               item: HAPreset(entityID: "scene.cool", title: "냉방"))
            #expect(model.draft.title == "냉방")
            model.saveDraft()
            model.draft.title = "냉"
            model.draft.title = ""
            #expect(model.canSave)
            model.saveDraft()
            let entry = try stored(store, model)
            #expect(entry.tile.title.isEmpty && TileDraft(entry: entry).preset?.item.title == "냉방")

            // Typing and clearing again changes nothing.
            model.draft.title = "제습"
            #expect(model.draft.preset?.item.title == "제습")
            model.draft.title = ""
            #expect(!model.isDirty)
        }
    }

    // MARK: Icons

    @Test func usageNeedsNoNameAndKeepsItsIcon() throws {
        try usingStore { model, store in
            model.chooseServiceDisplay(.claudeMax)
            #expect(model.draft.title.isEmpty && model.canSave)
            model.draft.symbol = "" // Not offered, and not accepted either.
            #expect(model.draft.symbol == ServiceDisplay.claudeMax.editorSymbol)
            model.saveDraft()
            let entry = try stored(store, model)
            #expect(entry.serviceDisplay == .claudeMax && entry.tile.title.isEmpty && !entry.tile.symbol.isEmpty)
        }
    }

    @Test func iconlessKeyBorrowsAnIconOnlyWhileItIsDynamic() throws {
        try usingStore { model, _ in
            save(model, "이름", "")
            model.chooseSensorDisplay(server: server)
            #expect(model.draft.symbol == DisplayKind.sensor.readoutSymbol)
            model.chooseClimateReadout(.humidity)
            #expect(model.draft.symbol == DisplayKind.humidity.readoutSymbol)
            model.chooseStaticIcon()
            #expect(model.draft.symbol.isEmpty && !model.isDirty)

            // An icon picked in between is the user's.
            model.chooseServiceDisplay(.codex)
            model.draft.symbol = "bolt.fill"
            model.chooseStaticDisplay()
            #expect(model.draft.symbol == "bolt.fill")
        }
    }

    @Test func choosingTheBorrowedIconKeepsIt() throws {
        try usingStore { model, store in
            save(model, "이름", "")
            model.chooseServiceDisplay(.codex)
            let usage = ServiceDisplay.codex.editorSymbol
            #expect(model.draft.symbol == usage)
            model.draft.chooseIcon(usage, isNew: false)
            model.chooseStaticDisplay()
            #expect(model.draft.symbol == usage)
            model.revertDraft()

            model.chooseSensorDisplay(server: server)
            let sensor = DisplayKind.sensor.readoutSymbol
            #expect(model.draft.symbol == sensor)
            model.draft.chooseIcon(sensor, isNew: false)
            model.chooseClimateReadout(.humidity) // No longer follows the information either.
            #expect(model.draft.symbol == sensor)
            model.chooseStaticIcon()
            #expect(model.draft.symbol == sensor && model.isDirty)
            model.saveDraft()
            let savedIcon = try stored(store, model).tile.symbol
            #expect(savedIcon == sensor)
        }
    }

    @Test func iconlessKeyStaysIconlessWhenItsKindChangesWhileDynamic() throws {
        try usingStore { model, store in
            save(model, "이름", "")
            for kind in [KeyKind.folder, .previous, .next] {
                model.chooseServiceDisplay(.codex)
                model.chooseKind(kind)
                // AC-047. A saved key also keeps its name.
                #expect(model.draft.title == "이름" && model.draft.symbol == ServiceDisplay.codex.editorSymbol)
                model.chooseStaticDisplay()
                #expect(model.draft.title == "이름" && model.draft.symbol.isEmpty)
                model.revertDraft()
            }

            model.chooseSensorDisplay(server: server)
            model.chooseKind(.next)
            #expect(model.draft.symbol == DisplayKind.sensor.readoutSymbol)
            model.chooseClimateReadout(.humidity)
            #expect(model.draft.symbol == DisplayKind.humidity.readoutSymbol)
            model.chooseStaticIcon()
            #expect(model.draft.symbol.isEmpty)
            model.saveDraft()
            let entry = try stored(store, model)
            #expect(entry.kind == .next && entry.tile.title == "이름" && entry.tile.symbol.isEmpty)
        }
    }

    // AC-047
    @Test func savedIconsNeverFollowTheKind() throws {
        try usingStore { model, _ in
            save(model, "이름")
            model.chooseServiceDisplay(.codex)
            #expect(model.draft.symbol == "heart.fill")
            model.chooseKind(.next)
            #expect(model.draft.kind == .next && model.draft.symbol == "heart.fill")
            model.chooseStaticDisplay()
            #expect(model.draft.symbol == "heart.fill")
        }
    }

    @Test func iconlessKeyStaysIconlessWithAStaticAction() throws {
        try usingStore { model, store in
            save(model, "이름", "")
            var draft = model.draft
            let chosen = draft.chooseOBS(.launch, longPress: false)
            #expect(chosen)
            model.draft = draft
            model.saveDraft()
            let entry = try stored(store, model)
            #expect(entry.obs == .launch && entry.tile.title == "이름" && entry.tile.symbol.isEmpty)
        }
    }
}
