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

    /// Builds a preset folder from the binding and returns its keys, reached by the climate key's long press.
    private func folderSlots(_ binding: HABinding, locked: Bool) throws -> [Entry?] {
        let entry = Entry(tile: Tile(title: "Test Room", symbol: "snowflake", colorIndex: 1), visible: true)
        var board = Board(first: [])
        try board.setClimateKey(entry, binding: binding, at: 0, on: board.normalStart)
        // No permission of a key opens anything until its page is switched on for the lock screen.
        #expect(board.destination(from: board.normalStart, index: 0, locked: true, longPress: true) == nil)
        try board.setPageLocked(board.normalStart, enabled: true)
        let folder = try #require(board.destination(from: board.normalStart, index: 0, locked: locked, longPress: true))
        #expect(board.climateSource(folder)?.entityID == binding.entityID)
        return board.slots(folder, locked: locked)
    }

    private func preset(_ entry: Entry?) -> HAPreset? {
        entry.flatMap { TileDraft(entry: $0).preset?.item }
    }

    /// The preset that pressing a key asks for. Permissions are checked separately.
    private func press(_ key: Int, in slots: [Entry?]) -> HAPreset? {
        var keys = HAKeys()
        let outcome = keys.input(down: [key], held: [key], physical: [key], entries: slots, commonTiming: true,
                                 generation: 1, outputs: OBSKeys.Targets(), now: 1)
        guard case .run(let press, longPress: false) = outcome else { return nil }
        return preset(press.entry)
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
        let slots = try folderSlots(binding, locked: locked)
        #expect(slots[0]?.kind == .back)
        #expect(slots[14]?.tile.title == "Alpha")
        #expect(slots[14]?.tile.symbol == "sparkles")
        #expect(slots[1] == nil)
        #expect(press(14, in: slots) == binding.presets[0])
        #expect(press(1, in: slots) == nil)
    }

    @Test func lockedHiddenAndDeniedPresetsDoNotRun() throws {
        var binding = makeBinding()
        let movedDenied = binding.movePreset(from: 3, to: 12)
        let movedHidden = binding.movePreset(from: 6, to: 13)
        #expect(movedDenied && movedHidden)
        let locked = try folderSlots(binding, locked: true)
        #expect(locked[12]?.tile.title == "Gamma")
        #expect(preset(locked[12])?.controlLocked == false) // Shown, but not allowed to run.
        #expect(locked[13] == nil)
        #expect(press(13, in: locked) == nil)
        #expect(binding.target(preset: 2, locked: true, visible: true) == nil)
        #expect(binding.target(preset: 3, locked: true, visible: true) == nil)
        let unlocked = try folderSlots(binding, locked: false)
        #expect(press(12, in: unlocked) == binding.presets[2])
        #expect(press(13, in: unlocked) == binding.presets[3])
    }
}
