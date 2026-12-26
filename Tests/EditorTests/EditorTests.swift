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
        try check(EditorModel(store: store, confirmPageExposure: { _ in true }), store, url)
    }

    // AC-052. No self-drops, stale drags or moves across profiles.
    @Test func dragRejectsReplayAndCrossProfileMoves() throws {
        try usingStore { model, store, _ in
            let original = model.layout
            let first = model.dragPayload(for: 0)
            #expect(!model.acceptDrop(["external"], at: 4))
            #expect(!model.acceptDrop([first], at: 0))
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
            data.append(Data(repeating: 32, count: 16 * 1024 * 1024)) // The v6 limit, on top of the board.
            try data.write(to: url, options: .atomic)
            #expect(EditorModel(store: store).isProtected)
        }
    }

    // AC-022. Add an OBS control to a mixed board through the editor, then reopen it.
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
            try board.setClimateKey(key, binding: ac, at: 0, on: page)
            key.action = .discord(DiscordBinding(.mute, muteWhileLocked: true))
            try board.set(key, at: 1, on: page)
            key.action = .obs(.launch)
            try board.set(key, at: 2, on: page)
            let second = try board.addPage()
            try board.set(Entry(tile: tile, visible: true), at: 0, on: second)
            try board.setPageLocked(second, enabled: true)
            try board.setStart(second, locked: true)
            try store.save(board)
            model.reload()
            let original = try Data(contentsOf: url)
            model.select(8)
            model.draft.title = "OBS"
            model.draft.action = .obs(.record)
            #expect(try Data(contentsOf: url) == original)
            model.saveDraft()
            let reopened = EditorModel(store: store)
            #expect(!reopened.isProtected)
            #expect(reopened.layout.slots(page)[8]?.obs == .record)
            var restored = reopened.layout
            try restored.set(board.slots(page)[8], at: 8, on: page)
            #expect(restored == board)
        }
    }

    // AC-022, AC-023. Both v3 replay actions become buffer keys and keep their slots.
    @Test func replayChoicesPreserveBothStoredSlots() throws {
        try usingStore { model, store, url in
            let v3 = #"""
            {"version":3,"board":{"pages":["00000000-0000-0000-0000-000000000000"],
            "normalStart":"00000000-0000-0000-0000-000000000000","lockedStart":"00000000-0000-0000-0000-000000000000",
            "panels":[{"id":"00000000-0000-0000-0000-000000000000","slots":[null,null,null,null,null,null,null,
            {"tile":{"title":"Custom 7","symbol":"arrow.triangle.2.circlepath","colorIndex":1},"kind":"regular",
            "visible":true,"action":{"obs":{"_0":"buffer"}}},
            {"tile":{"title":"saveReplay","symbol":"square.and.arrow.down.fill","colorIndex":1},"kind":"regular",
            "visible":false,"action":{"obs":{"_0":"saveReplay"}}},
            null,null,null,null,null,null]}]}}
            """#
            var board = Board(first: [])
            let page = board.normalStart
            let stored = [(7, "Custom 7", "arrow.triangle.2.circlepath"), (8, "saveReplay", "square.and.arrow.down.fill")]
            for (index, title, symbol) in stored {
                var key = Entry(tile: Tile(title: title, symbol: symbol, colorIndex: 1), visible: index == 7)
                key.obs = .buffer
                try board.set(key, at: index, on: page)
            }
            // Before v6, the visible key was already shown while locked.
            try board.setPageLocked(page, enabled: true)
            board.usesCommonTiming = false // An existing installation keeps its press delays.
            try Data(v3.utf8).write(to: url)
            model.reload()
            #expect(!model.isProtected)
            // Includes the title, which only looks like the old action.
            #expect(model.layout == board)
            #expect(model.layout.activeLockedStart == page)
            let shown = model.layout.slots(page, locked: true)
            #expect(shown[7]?.obs == .buffer && shown[8] == nil)
            let original = try Data(contentsOf: url)
            #expect(OBSAction.choices == [.launch, .buffer, .record])
            for index in [7, 8] {
                model.select(index)
                #expect(model.draft.obs == .buffer)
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

    // AC-022. Only v3 had the separate replay action, so a v4 file using it is invalid.
    @Test func retiredReplayActionIsRejectedInCurrentVersion() throws {
        try usingStore { model, store, url in
            var board = Board(first: [])
            var key = Entry(tile: Tile(title: "OBS", symbol: "star", colorIndex: 1))
            key.obs = .buffer
            try board.set(key, at: 8, on: board.normalStart)
            try store.save(board)
            let valid = try String(contentsOf: url, encoding: .utf8)
            let invalid = Data(valid.replacingOccurrences(of: #""buffer""#, with: #""saveReplay""#).utf8)
            #expect(invalid != Data(valid.utf8))
            try invalid.write(to: url)
            model.reload()
            #expect(model.isProtected && model.diagnostic?.location == "panels[0].slots[8]")
            #expect(throws: (any Error).self) { try store.save(board) }
            #expect(try Data(contentsOf: url) == invalid)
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
            #expect(model.diagnostic != nil)
            #expect(model.slots.allSatisfy { $0 == nil })
            let preserved = try Data(contentsOf: url)
            #expect(preserved == damaged)
            #expect(throws: (any Error).self) { try store.save(sample) }
            #expect(try Data(contentsOf: url) == damaged)
            // Simulate explicit external recovery. Normal saves may no longer replace corrupt files.
            try FileManager.default.removeItem(at: url)
            try store.save(sample)
            model.reload()
            #expect(!model.isProtected)
            #expect(model.diagnostic == nil)
            var changed = sample
            try changed.set(nil, at: 0, on: sample.normalStart)
            try store.save(changed)
            model.clearSelection()
            // A valid external change is an edit conflict, not a load failure.
            #expect(model.isProtected)
            #expect(model.diagnostic == nil)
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
            _ = model.setPageLocked(first, enabled: true)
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
            let ac = HABinding(serverID: UUID(), entityID: "climate.room", controlLocked: true)
            model.draft.visible = true
            model.draft.ha = ac
            model.saveDraft()
            // Keeps the page open while locked after the climate key is hidden below.
            model.select(14)
            model.draft.title = "보임"
            model.draft.visible = true
            model.saveDraft()
            #expect(model.layout.slots(model.page, locked: true).allSatisfy { $0 == nil }) // The page is still off.
            #expect(model.setPageLocked(model.page, enabled: true))
            let restored = EditorModel(store: store)
            let root = restored.page
            #expect(restored.draft.ha == ac)
            restored.follow(0, longPress: true)
            let folder = restored.page
            #expect(folder != root)
            restored.select(1)
            restored.draft.visible = true
            let item = HAPreset(entityID: "scene.cool", title: "냉방", visible: true, controlLocked: true)
            restored.draft.preset = ClimatePreset(serverID: ac.serverID, climateID: ac.entityID, item: item)
            restored.saveDraft()
            #expect(restored.layout.destination(from: root, index: 0, locked: true, longPress: true) == folder)
            restored.goBack()
            restored.draft.visible = false
            restored.saveDraft()
            let hidden = EditorModel(store: store)
            #expect(hidden.draft.ha?.controlLocked == false)
            let shown = hidden.layout.slots(root, locked: true)
            #expect(hidden.layout.activeLockedStart == root && shown[0] == nil && shown[14] != nil)
            // The preset keeps its own permission, but no locked route leads to it anymore.
            #expect(hidden.layout.slots(folder)[1].flatMap { TileDraft(entry: $0).preset?.item } == item)
            #expect(hidden.layout.destination(from: root, index: 0, locked: true, longPress: true) == nil)
            #expect(hidden.layout.slots(folder, locked: true).allSatisfy { $0 == nil })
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
            #expect(model.layout.slots(model.page, locked: true).allSatisfy { $0 == nil }) // The page is still off.
            #expect(model.setPageLocked(model.page, enabled: true))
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
    // AC-019: presets are keys of the climate folder, and move or trade places by a normal drag.
    @Test func presetsMoveAndSwapInClimateFolder() throws {
        try usingStore { model, store, _ in
            var ac = HABinding(serverID: UUID(), entityID: "climate.test", controlLocked: true)
            for slot in 0..<6 {
                ac.presets[slot] = HAPreset(entityID: "script.test_\(slot)", title: "P\(slot)",
                                            visible: true, controlLocked: true)
            }
            var board = model.layout
            let key = Entry(tile: Tile(title: "AC", symbol: "star", colorIndex: 1), visible: true)
            try board.setClimateKey(key, binding: ac, at: 0, on: model.page)
            try store.save(board)
            model.reload()

            let main = model.dragPayload(for: 0)
            model.follow(0, longPress: true)
            let folder = model.page
            #expect(model.layout.climateSource(folder)?.entityID == "climate.test")
            #expect(!model.canClear) // Back is selected.
            #expect(!model.acceptDrop([main], at: 4))
            #expect(!model.acceptDrop([model.dragPayload(for: 1)], at: 0))
            #expect(!model.acceptDrop([model.dragPayload(for: 0)], at: 12))
            let original = model.dragPayload(for: 1)
            #expect(model.acceptDrop([original], at: 14))
            #expect(!model.acceptDrop([original], at: 3))
            // Unsaved input follows its key when two keys trade places.
            model.draft.colorIndex = 5
            #expect(model.acceptDrop([model.dragPayload(for: 14)], at: 2))
            #expect(model.tile(at: 2)?.title == "P0")
            #expect(model.tile(at: 14)?.title == "P1")
            #expect(model.hasDraft(at: 2) && !model.hasDraft(at: 14))
            model.revertDraft()
            let stale = model.dragPayload(for: 2)
            model.select(3)
            model.clearSelection()
            #expect(model.tile(at: 3) == nil)
            #expect(model.occupiedCount == 6) // Five presets and Back.
            #expect(!model.acceptDrop([stale], at: 4))

            let again = EditorModel(store: store)
            #expect(again.selectedEntry?.ha == HABinding(serverID: ac.serverID, entityID: ac.entityID, controlLocked: true))
            again.follow(0, longPress: true)
            #expect(again.page == folder)
            #expect(again.tile(at: 2)?.title == "P0")
            #expect(again.tile(at: 3) == nil)
            #expect(again.tile(at: 14)?.title == "P1")
            again.select(2)
            #expect(again.draft.preset?.item == ac.presets[0])
            #expect(again.acceptDrop([again.dragPayload(for: 14)], at: 4))
            let persisted = try store.load()
            #expect(persisted.slots(folder)[4]?.tile.title == "P1")
            #expect(persisted.slots(folder)[14] == nil)
        }
    }

    // AC-002, AC-004, AC-015: changing visibility permanently removes locked mute permission.
    @Test func discordBindingSurvivesButPermissionIsRevoked() throws {
        try usingStore { model, store, _ in
            model.draft.title = "Mute"
            model.draft.visible = true
            model.draft.discord = DiscordBinding(.mute, muteWhileLocked: true)
            model.saveDraft()
            let beforeOpening = try store.load().slots(model.page, locked: true)[0]
            #expect(beforeOpening == nil) // The permission alone does not open the page.
            #expect(model.setPageLocked(model.page, enabled: true))
            let persisted1 = try store.load().slots(model.page, locked: true)[0]?.discord?.muteWhileLocked
            #expect(persisted1 == true)
            model.draft.visible = false
            model.draft.visible = true
            model.saveDraft()
            // Still shown while locked, but without the permission.
            let persisted2 = try store.load().slots(model.page, locked: true)[0]?.discord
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
