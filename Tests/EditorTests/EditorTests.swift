import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-004: exercise editor transitions without launching AppKit or connecting a device.
@MainActor
struct EditorTests {
    private var sample: Board { Board(first: Layout.sample.tiles(.normal)) }

    private func usingStore(_ check: (EditorModel, BoardStore, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        try check(EditorModel(store: store), store, url)
    }

    @Test func dragRejectsReplayAndCrossProfileMoves() throws {
        try usingStore { model, store, _ in
            let original = model.layout
            let first = model.dragPayload(for: 0)
            #expect(!model.acceptDrop(["external"], at: 4))
            #expect(!model.acceptDrop([first], at: 1))
            model.activeProfile = .locked
            #expect(!model.acceptDrop([first], at: 4))
            model.activeProfile = .normal
            #expect(!model.acceptDrop([first], at: 4))
            #expect(model.layout == original)
            let fresh = model.dragPayload(for: 0)
            #expect(model.acceptDrop([fresh], at: 4))
            #expect(!model.acceptDrop([fresh], at: 3))
            let reopened = EditorModel(store: store)
            #expect(reopened.tile(at: 4) == original.slots(original.normalStart)[0]?.tile)
            #expect(reopened.tile(at: 0) == nil)
            #expect(reopened.layout.slots(original.lockedStart, locked: true) == original.slots(original.lockedStart, locked: true))
        }
    }

    @Test func draftsStayWithTheirKeys() throws {
        try usingStore { model, store, _ in
            model.draft.title = "테스트"
            model.activeProfile = .locked
            #expect(!model.isDirty)
            model.activeProfile = .normal
            model.select(4)
            model.draft.title = "새 키"
            let source = model.dragPayload(for: 0)
            #expect(!model.acceptDrop([source], at: 4))
            model.revertDraft()
            #expect(model.acceptDrop([source], at: 4))
            #expect(model.draft.title == "테스트")
            model.saveDraft()
            let saved = try store.load()
            #expect(saved.slots(saved.normalStart)[4]?.tile.title == "테스트")
            model.clearSelection()
            let cleared = try store.load()
            #expect(cleared.slots(cleared.normalStart)[4] == nil)
        }
    }

    @Test func rejectsExcessiveCombiningMarks() throws {
        try usingStore { model, _, _ in
            model.draft.title = "a" + String(repeating: "\u{301}", count: 600)
            #expect(!model.canSave)
        }
    }

    @Test func rejectsSymbolicLink() throws {
        try usingStore { _, store, url in
            let other = url.deletingLastPathComponent().appending(path: "other.json")
            try BoardStore(url: other).save(sample)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
            #expect(EditorModel(store: store).isProtected)
        }
    }

    @Test func rejectsOversizedButValidJSON() throws {
        try usingStore { _, store, url in
            try store.save(sample)
            let initial = try store.load()
            #expect(initial == sample)
            var data = try Data(contentsOf: url)
            data.append(Data(repeating: 32, count: 512 * 1024))
            try data.write(to: url, options: .atomic)
            #expect(EditorModel(store: store).isProtected)
        }
    }

    // AC-022. Migrate a mixed board through the editor, then reopen it.
    @Test func firstOBSControlPreservesOtherActions() throws {
        try usingStore { model, store, url in
            let page = model.page
            var board = model.layout
            let tile = Tile(title: "Example", symbol: "star", colorIndex: 1)
            var key = Entry(tile: tile, visible: true)
            var ac = HABinding(serverID: UUID(), entityID: "climate.example", controlLocked: true)
            ac.presets[0] = HAPreset(entityID: "scene.example", title: "One", visible: true, controlLocked: true)
            let moved = ac.movePreset(from: 1, to: 14)
            #expect(moved)
            key.action = .ha(ac)
            try board.set(key, at: 0, on: page)
            key.action = .discord(DiscordBinding(.mute, muteWhileLocked: true))
            try board.set(key, at: 1, on: page)
            key.action = .obs(.launch)
            try board.set(key, at: 2, on: page)
            let second = try board.addPage()
            try board.setStart(second, locked: true)
            try store.save(board)
            model.reload()
            let original = try Data(contentsOf: url)
            model.select(8)
            model.draft.title = "OBS"
            model.draft.action = .obs(.record)
            #expect(!model.usesV3)
            #expect(try Data(contentsOf: url) == original)
            model.saveDraft()
            let reopened = EditorModel(store: store)
            #expect(reopened.usesV3)
            #expect(!reopened.isProtected)
            #expect(reopened.layout.slots(page)[8]?.obs == .record)
            var restored = reopened.layout
            try restored.set(board.slots(page)[8], at: 8, on: page)
            #expect(restored == board)
        }
    }

    // AC-022, AC-023. Only the picker and runtime unify the two stored actions.
    @Test func replayChoicesPreserveBothV3Slots() throws {
        try usingStore { model, store, url in
            let page = model.page
            var board = model.layout
            for (index, action) in [(7, OBSAction.buffer), (8, OBSAction.saveReplay)] {
                let tile = Tile(title: "Custom \(index)", symbol: action.symbol, colorIndex: 1)
                var key = Entry(tile: tile, visible: index == 7)
                key.obs = action
                try board.set(key, at: index, on: page)
            }
            try store.save(board)
            let original = try Data(contentsOf: url)
            model.reload()
            #expect(model.usesV3)
            #expect(OBSAction.choices == [.launch, .buffer, .record])
            for index in [7, 8] {
                model.select(index)
                #expect(model.draft.obs?.unified == .buffer)
            }
            #expect(try Data(contentsOf: url) == original)
            model.draft.title = "Edited"
            model.saveDraft()
            var expected = try #require(board.slots(page)[8])
            expected.tile.title = "Edited"
            try board.set(expected, at: 8, on: page)
            let reopened = EditorModel(store: store)
            #expect(reopened.layout == board)
        }
    }

    @Test func corruptOrChangedFileIsNotOverwritten() throws {
        try usingStore { model, store, url in
            let damaged = Data("broken".utf8)
            try damaged.write(to: url)
            #expect(EditorModel(store: store).isProtected)
            model.draft.title = "예시"
            model.saveDraft()
            #expect(model.isProtected)
            let preserved = try Data(contentsOf: url)
            #expect(preserved == damaged)
            #expect(throws: (any Error).self) { try store.save(sample) }
            #expect(try Data(contentsOf: url) == damaged)
            // Simulate explicit external recovery. Normal saves may no longer replace corrupt files.
            try FileManager.default.removeItem(at: url)
            try store.save(sample)
            model.reload()
            #expect(!model.isProtected)
            var changed = sample
            try changed.set(nil, at: 0, on: sample.normalStart)
            try store.save(changed)
            model.clearSelection()
            #expect(model.isProtected)
            #expect(model.layout == sample)
            let reread = try store.load()
            #expect(reread == changed)
        }
    }

    @Test func migratesOnlyNormalWithoutChangingOriginal() throws {
        try usingStore { _, store, url in
            let original = url.deletingLastPathComponent().appending(path: "layout.json")
            try LayoutStore(url: original).save(.sample)
            let bytes = try Data(contentsOf: original)
            let board = try store.load()
            #expect(board.slots(board.lockedStart, locked: true).allSatisfy { $0 == nil })
            #expect(board.slots(board.normalStart).map { $0?.tile } == Layout.sample.tiles(.normal))
            try store.save(board)
            let after = try Data(contentsOf: original)
            #expect(after == bytes)
        }
    }

    // AC-002 / AC-004: preview is derived, cannot be edited or move hidden keys.
    @Test func singleBoardPreviewAndDefaults() throws {
        try usingStore { model, store, _ in
            let first = model.page
            model.draft.visible = true
            model.saveDraft()
            model.addPage()
            let second = model.page
            model.setStart(second, locked: false)
            model.setStart(first, locked: true)
            model.activeProfile = .locked
            #expect(model.page == first)
            #expect(model.tile(at: 0) != nil)
            #expect(model.tile(at: 1) == nil)
            model.clearSelection()
            #expect(!model.acceptDrop([model.dragPayload(for: 0)], at: 10))
            model.activeProfile = .normal
            #expect(model.page == second)
            let loaded = try store.load()
            #expect(loaded.normalStart == second)
            #expect(loaded.slots(first, locked: true)[0] != nil)
        }
    }
}

// AC-004, AC-006, AC-015: persist bindings independently of credentials.
extension EditorTests {
    @Test func bindingRoundTripAndDisablingVisibilityRevokesControl() throws {
        try usingStore { model, store, url in
            var ac = HABinding(serverID: UUID(), entityID: "climate.room", controlLocked: true)
            ac.presets[0] = HAPreset(entityID: "scene.cool", title: "냉방", visible: true, controlLocked: true)
            model.draft.visible = true
            model.draft.ha = ac
            model.saveDraft()
            let restored = EditorModel(store: store)
            #expect(restored.draft.ha == ac)
            restored.draft.visible = false
            restored.saveDraft()
            let hidden = EditorModel(store: store)
            #expect(hidden.draft.ha?.controlLocked == false)
            #expect(hidden.draft.ha?.presets[0]?.controlLocked == false)
            let json = try String(contentsOf: url, encoding: .utf8)
            #expect(!json.contains("token") && !json.contains("endpoint"))
        }
    }
}

// AC-004, AC-006: a normal switch and a state-only key survive board reload.
extension EditorTests {
    @Test func mixedCatalogBoard() throws {
        try usingStore { model, store, _ in
            let server = UUID()
            for (slot, id) in ["switch.office", "sensor.office", "light.lamp", "script.hello"].enumerated() {
                model.select(slot)
                model.draft.title = "테스트"
                model.draft.ha = HABinding(serverID: server, entityID: id)
                model.draft.visible = slot != 3
                model.saveDraft()
            }
            let restored = EditorModel(store: store)
            let rows = restored.layout.slots(restored.page, locked: true)
            #expect(rows[0]?.ha?.entityID == "switch.office")
            #expect(rows[1]?.ha?.entityID == "sensor.office")
            #expect(rows[2]?.ha?.entityID == "light.lamp")
            #expect(rows[3] == nil)
            #expect(restored.slots[3]?.ha?.entityID == "script.hello")
            for row in rows.compactMap({ $0?.ha }) {
                #expect(row.target(preset: nil, locked: true, visible: true) == nil)
            }
        }
    }
}

extension EditorTests {
    // AC-019: assigning and moving a preset edits the parent draft only.
    @Test func presetBoardUsesParentDraft() throws {
        try usingStore { model, store, _ in
            var ac = HABinding(serverID: UUID(), entityID: "climate.test", controlLocked: true)
            for slot in 0..<6 {
                ac.presets[slot] = HAPreset(entityID: "script.test_\(slot)", title: "P\(slot)",
                                            visible: true, controlLocked: true)
            }
            model.draft.title = "AC"
            model.draft.visible = true
            model.draft.ha = ac
            model.saveDraft()
            let main = model.dragPayload(for: 0)
            model.beginPresets()
            #expect(model.editingPresets && !model.canClear)
            #expect(!model.acceptDrop([main], at: 4))
            #expect(!model.dropPreset([main], at: 2))
            #expect(!model.dropPreset([model.presetPayload(1)], at: 0))
            #expect(!model.dropPreset([model.presetPayload(0)], at: 12))
            let original = model.presetPayload(1)
            #expect(model.dropPreset([original], at: 14))
            #expect(!model.dropPreset([original], at: 3))
            #expect(model.dropPreset([model.presetPayload(14)], at: 2))
            #expect(model.presetTiles[2]?.title == "P0")
            #expect(model.presetTiles[14]?.title == "P1")
            let stale = model.presetPayload(2)
            model.draft.ha?.presets[2] = nil
            #expect(model.presetTiles[3] == nil)
            #expect(model.presetTiles.dropFirst().compactMap { $0 }.count == 5)
            #expect(!model.dropPreset([stale], at: 4))
            model.endPresets()
            #expect(model.isDirty && !model.editingPresets)
            let persisted0 = try store.load().slots(model.page)[0]?.ha
            #expect(persisted0 == ac)
            model.saveDraft()
            let again = EditorModel(store: store)
            again.beginPresets()
            #expect(again.presetTiles[2]?.title == "P0")
            #expect(again.presetTiles[3] == nil)
            #expect(again.presetTiles[14]?.title == "P1")
            #expect(again.draft.ha?.presets[0]?.controlLocked == true)
            #expect(again.dropPreset([again.presetPayload(14)], at: 4))
            again.revertDraft()
            #expect(again.presetTiles[14]?.title == "P1")
        }
    }

    // AC-002, AC-004, AC-015: changing visibility permanently removes locked mute permission.
    @Test func discordBindingSurvivesButPermissionIsRevoked() throws {
        try usingStore { model, store, _ in
            model.draft.title = "Mute"
            model.draft.visible = true
            model.draft.discord = DiscordBinding(.mute, muteWhileLocked: true)
            model.saveDraft()
            let persisted1 = try store.load().slots(model.page, locked: true)[0]?.discord?.muteWhileLocked
            #expect(persisted1 == true)
            model.draft.visible = false
            model.draft.visible = true
            model.saveDraft()
            let persisted2 = try store.load().slots(model.page)[0]?.discord
            #expect(persisted2 == DiscordBinding(.mute))
            model.chooseKind(.next)
            #expect(model.draft.discord == nil)
            var board = try store.load()
            var invalid = try #require(board.slots(model.page)[0])
            invalid.discord = DiscordBinding(.talk, muteWhileLocked: true)
            #expect(throws: BoardError.invalidStructure) { try board.set(invalid, at: 0, on: model.page) }
            invalid.discord = DiscordBinding(.mute)
            let encoder = JSONEncoder()
            var fields = try #require(JSONSerialization.jsonObject(with: encoder.encode(invalid)) as? [String: Any])
            let ha = HABinding(serverID: UUID(), entityID: "fan.test")
            fields["ha"] = try JSONSerialization.jsonObject(with: encoder.encode(ha))
            let mixed = try JSONSerialization.data(withJSONObject: fields)
            #expect(throws: BoardError.invalidStructure) { try JSONDecoder().decode(Entry.self, from: mixed) }
        }
    }
}
