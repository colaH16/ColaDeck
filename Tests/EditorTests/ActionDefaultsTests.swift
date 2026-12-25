import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Choosing, clearing and keeping the default long press of climate and OBS keys.
@MainActor
struct ActionDefaultsTests {
    private let server = UUID()
    private var climate: HABinding { HABinding(serverID: server, entityID: "climate.a") }
    private var light: KeyAction { .ha(HABinding(serverID: server, entityID: "light.a")) }

    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    private func edit(_ model: EditorModel, _ change: (inout TileDraft) -> Void) {
        var draft = model.draft
        change(&draft)
        if draft.trimmedTitle.isEmpty { draft.title = "키" }
        model.draft = draft
    }

    private func save(_ model: EditorModel, _ change: (inout TileDraft) -> Void) {
        edit(model, change)
        model.saveDraft()
        #expect(!model.isDirty)
    }

    /// What the "기본 동작" choice does to the draft.
    private func useDefault(_ draft: inout TileDraft) {
        draft.longAction = nil
        draft.suppressDefaultLong = false
    }

    private func folderID(_ action: KeyAction?) -> UUID? {
        if case .folder(let id)? = action { id } else { nil }
    }

    // MARK: Choosing the default

    @Test func defaultKeepsTheSavedPresetFolder() throws {
        try usingStore { model, store in
            save(model) { $0.bind(.ha(climate), longPress: false) }
            let folder = try #require(folderID(model.selectedEntry?.longAction))
            save(model) { useDefault(&$0); $0.title = "거실" }
            let saved = try #require(try store.load().slots(model.page)[0])
            #expect(saved.tile.title == "거실")
            #expect(folderID(saved.longAction) == folder)
            #expect(model.layout.folderIDs == [folder])
        }
    }

    @Test func defaultReplacesNoneAndCustomActionsWithAPresetFolder() throws {
        for custom in [nil, KeyAction.nextPage] {
            try usingStore { model, store in
                save(model) {
                    $0.bind(.ha(climate), longPress: false)
                    $0.bind(custom, longPress: true)
                }
                #expect(model.selectedEntry?.longAction == custom)
                #expect(model.selectedEntry?.suppressDefaultLong == (custom == nil))
                #expect(model.layout.folderIDs.isEmpty)

                save(model) { useDefault(&$0) }
                let saved = try store.load()
                let folder = try #require(folderID(saved.slots(model.page)[0]?.longAction))
                #expect(saved.folderIDs == [folder])
                #expect(saved.climateSource(folder) == climate)
            }
        }
    }

    @Test func climateSavedWithoutLongPressGetsNoFolder() throws {
        try usingStore { model, store in
            var board = model.layout
            var entry = Entry(tile: Tile(title: "에어컨", symbol: "star", colorIndex: 1))
            entry.action = .ha(climate)
            try board.set(entry, at: 0, on: model.page)
            try store.save(board)
            model.reload()

            save(model) { $0.title = "침실" }
            #expect(model.selectedEntry?.longAction == nil)
            #expect(model.layout.folderIDs.isEmpty)
        }
    }

    // MARK: Clearing a long press

    @Test func clearingALongDeviceNeverRestoresTheDefault() throws {
        for tap in [KeyAction.obs(.record), .obs(.buffer), .ha(climate)] {
            try usingStore { model, store in
                save(model) {
                    $0.bind(tap, longPress: false)
                    $0.bind(light, longPress: true)
                }
                #expect(model.selectedEntry?.longAction == light)

                save(model) { $0.bind(nil, longPress: true) }
                let saved = try store.load()
                let entry = try #require(saved.slots(model.page)[0])
                #expect(entry.action == tap && entry.longAction == nil && entry.suppressDefaultLong)
                #expect(saved.folderIDs.isEmpty)
            }
        }
    }

    // MARK: Passing through a hold key

    @Test func holdKeyKeepsTheDefaultTurnedOff() throws {
        for long in [nil, KeyAction.nextPage] {
            for hold in [DiscordAction.talk, .silence] {
                try usingStore { model, store in
                    save(model) {
                        $0.bind(.obs(.record), longPress: false)
                        $0.bind(long, longPress: true)
                    }
                    // The hold key itself can be saved with the choice.
                    save(model) { $0.bind(.discord(DiscordBinding(hold)), longPress: false) }
                    #expect(model.selectedEntry?.longAction == nil)
                    save(model) { $0.bind(.obs(.record), longPress: false) }
                    let entry = try #require(try store.load().slots(model.page)[0])
                    #expect(entry.obs == .record && entry.longAction == nil && entry.suppressDefaultLong)
                }
            }
        }
    }

    @Test func holdKeyKeepsAnUntouchedDefault() throws {
        try usingStore { model, _ in
            save(model) { $0.bind(.obs(.record), longPress: false) }
            edit(model) { $0.bind(.discord(DiscordBinding(.talk)), longPress: false) }
            edit(model) { $0.bind(.obs(.record), longPress: false) }
            #expect(!model.isDirty && !model.draft.suppressDefaultLong)

            // The preset folder is the default of its climate, so it comes back as well.
            model.select(1)
            save(model) { $0.bind(.ha(climate), longPress: false) }
            let folder = model.selectedEntry?.longAction
            #expect(folderID(folder) != nil)
            edit(model) { $0.bind(.discord(DiscordBinding(.talk)), longPress: false) }
            #expect(model.draft.longAction == nil && !model.draft.suppressDefaultLong)
            edit(model) { $0.bind(.ha(climate), longPress: false) }
            #expect(model.draft.longAction == folder && !model.isDirty)
        }
    }
}
