import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-065. Synthetic boards only. No command runs and no system clipboard is used.
@MainActor
struct StepOptionTests {
    private let tile = Tile(title: "Sample", symbol: "", colorIndex: 0)

    private func key(_ tap: KeyAction?, _ hold: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: tile)
        entry.action = tap
        entry.longAction = hold
        return entry
    }

    private func using(_ board: Board, _ check: (EditorModel) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        try store.save(board)
        let model = EditorModel(store: store, clipboardSession: { .unlocked })
        let original = model.layout
        try check(model)
        #expect(try store.load() == original)
        #expect(model.layout == original)
    }

    private func clip(_ board: Board, _ index: Int, on panel: UUID? = nil) throws -> EditorClip {
        let page = panel ?? board.normalStart
        let saved = try #require(board.slots(page)[index])
        return .key(EditorSlot(page: page, index: index), saved, cut: true)
    }

    @Test func localActionsKeepTheirExactTargetsAndOfferBothGestures() throws {
        var board = Board(first: [])
        let path = "/Synthetic/Example.app"
        let target = AppTarget(path: path, bundleID: "test.example", identity: "synthetic")
        let shortcut = ShortcutBinding(chord: ShortcutChord(keyCode: 0, modifiers: .command),
                                       target: .application(bundleID: target.bundleID, path: path))
        let actions: [LocalAction] = [.app(path), .openApp(target), .quit(target), .folder("/Synthetic"),
                                      .file("/Synthetic/Test.txt"), .url("https://example.test/"),
                                      .media(.playPause), .shortcut(shortcut)]
        for (index, action) in actions.enumerated() {
            try board.set(key(.local(action), .local(action)), at: index, on: board.normalStart)
        }
        try using(board) { model in
            for (index, action) in actions.enumerated() {
                let options = model.pasteOptions(for: try clip(board, index))
                let command = MultiCommand.local(action, wait: false)
                #expect(options.map(\.command) == [command, command])
                #expect(Set(options.map(\.id)).count == 2)
                #expect(options.first?.title.contains("짧게") == true)
                #expect(options.last?.title.contains("길게") == true)
                #expect(options.allSatisfy { $0.title.contains(command.multiTitle) })
            }
        }
    }

    @Test func directFolderPowerAndPresetUseTheOriginalIDs() throws {
        var board = Board(first: [])
        let server = UUID(), climate = HABinding(serverID: server, entityID: "climate.room")
        let folder = try board.createFolder(name: "Presets", climate: climate)
        var legacy = Entry(tile: tile, kind: .folder)
        legacy.child = try board.createFolder(name: "Shared")
        try board.set(legacy, at: 0, on: board.normalStart)
        try board.set(key(.ha(climate), .folder(folder)), at: 1, on: board.normalStart)
        let preset = ClimatePreset(serverID: server, climateID: climate.entityID,
                                   item: HAPreset(entityID: "scene.evening", title: tile.title))
        try board.set(key(.preset(preset)), at: 1, on: folder)
        try using(board) { model in
            let shared = try #require(legacy.child)
            let direct = model.pasteOptions(for: try clip(board, 0))
            #expect(direct.map(\.command) == [.folder(shared)])
            #expect(direct.first?.title.contains("Shared") == true)
            let choices = model.pasteOptions(for: try clip(board, 1))
            #expect(choices.map(\.command) == [.ha(server, climate.entityID, .toggle), .folder(folder)])
            let scene = model.pasteOptions(for: try clip(board, 1, on: folder))
            #expect(scene.map(\.command) == [.ha(server, "scene.evening", .run)])
        }
    }

    @Test func neverGuessAStateOrNestAList() throws {
        var board = Board(first: [])
        let list = MultiAction(name: "List", steps: [MultiStep(command: .delay(1)), MultiStep(command: .delay(2))])
        try board.saveMulti(list)
        var obs = key(.obs(.record))
        obs.suppressDefaultLong = true
        let unsupported = [key(.discord(DiscordBinding(.talk))), key(.discord(DiscordBinding(.silence))),
                           key(.discord(DiscordBinding(.mute)), .discord(DiscordBinding(.deafen))),
                           key(.multi(list.id), .quota(QuotaBinding(.all))), key(.previousPage, .nextPage),
                           key(.ha(HABinding(serverID: UUID(), entityID: "sensor.room"))),
                           key(.obs(.launch)), obs, key(nil)]
        for (index, entry) in unsupported.enumerated() {
            try board.set(entry, at: index, on: board.normalStart)
        }
        try board.set(key(.multi(list.id), .local(.media(.mute))), at: 10, on: board.normalStart)
        try board.set(key(.obs(.record)), at: 11, on: board.normalStart)
        try board.set(key(.obs(.buffer)), at: 12, on: board.normalStart)
        try using(board) { model in
            for index in unsupported.indices {
                let source = try clip(board, index)
                #expect(model.pasteOptions(for: source).isEmpty)
            }
            let onlyLong = model.pasteOptions(for: try clip(board, 10))
            #expect(onlyLong.map(\.command) == [.local(.media(.mute), wait: false)])
            #expect(onlyLong.first?.title.contains("길게") == true)
            let record = model.pasteOptions(for: try clip(board, 11))
            let buffer = model.pasteOptions(for: try clip(board, 12))
            #expect(record.map(\.command) == [.obs(.stopRecord)])
            #expect(buffer.map(\.command) == [.obs(.stopBuffer)])
            #expect(model.pasteOptions(for: .step(list, list.steps[0].id, cut: false)).isEmpty)
        }
    }

    @Test func staleSourcePreviewAndLockedSessionOfferNothing() throws {
        var board = Board(first: [])
        try board.set(key(.local(.media(.next))), at: 0, on: board.normalStart)
        let source = try clip(board, 0)
        try using(board) { model in
            let place = EditorSlot(page: board.normalStart, index: 0)
            let stale = EditorClip.key(place, key(.local(.media(.previous))), cut: false)
            #expect(model.pasteOptions(for: stale).isEmpty)
            #expect(model.pasteOptions(for: source).count == 1)
            model.activeProfile = .locked
            #expect(model.pasteOptions(for: source).isEmpty)
            for state in [ConsoleSession.locked, .unknown] {
                let unavailable = EditorModel(store: model.store, clipboardSession: { state })
                #expect(unavailable.pasteOptions(for: source).isEmpty)
            }
        }
    }
}
