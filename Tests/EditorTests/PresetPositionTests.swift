import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-019, AC-006, AC-002
@MainActor
struct HAPresetPositionTests {
    private static let defaults = [1, 2, 3, 6, 7, 8]

    /// Slots 0 and 1 are runnable while locked, slot 2 is visible only, slot 3 is hidden.
    private func makeBinding() -> HABinding {
        var binding = HABinding(serverID: UUID(), entityID: "climate.test_room", controlLocked: true)
        binding.presets[0] = HAPreset(entityID: "scene.test_alpha", title: "Alpha", visible: true, controlLocked: true)
        binding.presets[1] = HAPreset(entityID: "script.test_beta", title: "Beta", visible: true, controlLocked: true)
        binding.presets[2] = HAPreset(entityID: "scene.test_gamma", title: "Gamma", visible: true)
        binding.presets[3] = HAPreset(entityID: "scene.test_delta", title: "Delta")
        return binding
    }

    private func inject(_ positions: [Int], into binding: HABinding) throws -> HABinding {
        let encoded = try JSONEncoder().encode(binding)
        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["presetPositions"] = positions
        return try JSONDecoder().decode(HABinding.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func press(_ key: Int, in binding: HABinding, locked: Bool) throws -> HAKeys.Action {
        var entry = Entry(tile: Tile(title: "Test Room", symbol: "snowflake", colorIndex: 1), visible: true)
        entry.ha = binding
        var keys = HAKeys()
        let began = keys.input(down: [0], held: [0], entries: [entry], locked: locked, generation: 1, now: 1)
        #expect(began == .none)
        let opened = keys.elapsed(now: 2, generation: 1)
        #expect(opened == .changed)
        _ = try #require(keys.folder)
        return keys.input(down: [key], held: [key], entries: [entry], locked: locked, generation: 1, now: 3)
    }

    @Test func oldJSONWithoutPositionsUsesDefaults() throws {
        let json = """
        {"serverID":"00000000-0000-0000-0000-000000000001","entityID":"climate.test_room","controlLocked":false,
         "presets":[{"entityID":"scene.test_alpha","title":"Alpha","visible":true,"controlLocked":false},
                    null,null,null,null,null]}
        """
        let binding = try JSONDecoder().decode(HABinding.self, from: Data(json.utf8))
        #expect(binding.presetPositions == nil)
        #expect(binding.presetCells == Self.defaults)
        #expect(binding.presets[0]?.title == "Alpha")
        try binding.validate(visible: true)
    }

    @Test func movedPositionsSurviveSerialization() throws {
        var binding = makeBinding()
        let moved = binding.movePreset(from: 1, to: 14)
        #expect(moved)
        let decoded = try JSONDecoder().decode(HABinding.self, from: JSONEncoder().encode(binding))
        #expect(decoded == binding)
        #expect(decoded.presetPositions == [14, 2, 3, 6, 7, 8])
        try decoded.validate(visible: true)
    }

    @Test(arguments: [[], [1, 2, 3, 6, 7], [1, 2, 3, 6, 7, 8, 9], [1, 1, 3, 6, 7, 8],
                      [0, 2, 3, 6, 7, 8], [-1, 2, 3, 6, 7, 8], [15, 2, 3, 6, 7, 8]] as [[Int]])
    func invalidJSONPositionsAreRejected(positions: [Int]) throws {
        var binding = try inject(positions, into: makeBinding())
        #expect(throws: HABindingError.invalidPresetPositions) { try binding.validate(visible: true) }
        #expect(binding.target(preset: 0, locked: false, visible: true) == nil)
        let before = binding
        let moved = binding.movePreset(from: 2, to: 14)
        #expect(!moved)
        #expect(binding == before)
    }

    @Test func positionsRequireClimate() throws {
        let fan = HABinding(serverID: UUID(), entityID: "fan.test_room")
        let binding = try inject(Self.defaults, into: fan)
        #expect(throws: HABindingError.invalidPresetPositions) { try binding.validate(visible: true) }
    }

    @Test func movesIntoEmptyPositionAndSwaps() throws {
        var binding = makeBinding()
        let presets = binding.presets
        let toUnassigned = binding.movePreset(from: 1, to: 7) // Slot 4 is unassigned at cell 7.
        #expect(toUnassigned)
        #expect(binding.presetCells == [7, 2, 3, 6, 1, 8])
        let swapped = binding.movePreset(from: 7, to: 2)
        #expect(swapped)
        #expect(binding.presetCells == [2, 7, 3, 6, 1, 8])
        #expect(binding.presets == presets)
        try binding.validate(visible: true)
    }

    @Test func unassignmentClearsOnlyItsSlot() throws {
        var binding = makeBinding()
        let moved = binding.movePreset(from: 1, to: 14)
        #expect(moved)
        let before = binding
        let slot = try #require(binding.presetCells.firstIndex(of: 14))
        binding.presets[slot] = nil
        #expect(slot == 0)
        #expect(binding.presets[0] == nil)
        #expect(binding.presets.count == 6)
        #expect(Array(binding.presets.dropFirst()) == Array(before.presets.dropFirst()))
        #expect(binding.presetPositions == before.presetPositions)
        try binding.validate(visible: true)
    }

    @Test(arguments: [false, true])
    func movedPresetTileAndInputAgree(locked: Bool) throws {
        var binding = makeBinding()
        let moved = binding.movePreset(from: 1, to: 14)
        #expect(moved)
        let folder = HAKeys.Folder(binding: binding, visible: true)
        let tiles = folder.tiles(locked: locked)
        #expect(tiles[14]?.title == "Alpha")
        #expect(tiles[14]?.symbol == "sparkles")
        #expect(tiles[1] == nil)
        #expect(try press(14, in: binding, locked: locked) == .preset(folder, 0))
        #expect(try press(1, in: binding, locked: locked) == .none)
    }

    @Test func lockedHiddenAndDeniedPresetsDoNotRun() throws {
        var binding = makeBinding()
        let movedDenied = binding.movePreset(from: 3, to: 12)
        let movedHidden = binding.movePreset(from: 6, to: 13)
        #expect(movedDenied && movedHidden)
        let folder = HAKeys.Folder(binding: binding, visible: true)
        let tiles = folder.tiles(locked: true)
        #expect(tiles[12]?.title == "Gamma")
        #expect(tiles[12]?.symbol == "lock.fill")
        #expect(tiles[13] == nil)
        #expect(try press(12, in: binding, locked: true) == .none)
        #expect(try press(13, in: binding, locked: true) == .none)
        #expect(try press(12, in: binding, locked: false) == .preset(folder, 2))
        #expect(try press(13, in: binding, locked: false) == .preset(folder, 3))
    }
}
