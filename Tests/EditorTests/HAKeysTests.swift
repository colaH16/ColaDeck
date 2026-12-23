import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-002, AC-006: physical press/release, permissions and stale releases.
struct HAKeysTests {
    private func parent() -> HAKeys.Folder {
        var ac = HABinding(serverID: UUID(), entityID: "climate.room", controlLocked: true)
        ac.presets[0] = HAPreset(entityID: "scene.cool", title: "냉방", visible: true, controlLocked: true)
        ac.presets[1] = HAPreset(entityID: "script.air", title: "송풍", visible: true)
        ac.presets[2] = HAPreset(entityID: "scene.hot", title: "난방")
        return HAKeys.Folder(binding: ac, visible: true)
    }
    private func entries(_ folder: HAKeys.Folder) -> [Entry?] {
        var key = Entry(tile: Tile(title: "방", symbol: "star", colorIndex: 1), visible: folder.visible)
        key.ha = folder.binding
        return [key]
    }

    @Test func shortPressAndStaleRelease() {
        var keys = HAKeys()
        let ac = parent()
        let rows = entries(ac)
        func press(_ down: Bool, _ time: Double, _ generation: UInt64 = 1) -> HAKeys.Action {
            keys.input(down: down ? [0] : [], held: down ? [0] : [], entries: rows,
                       locked: true, generation: generation, now: time)
        }
        #expect(press(true, 1) == .none)
        #expect(press(false, 1.4) == .power(ac))
        #expect(press(false, 1.5) == .none)
        #expect(press(true, 2) == .none)
        #expect(press(false, 2.3, 2) == .none)
        #expect(press(true, 3) == .none)
        #expect(press(false, 4) == .changed)
        #expect(keys.folder == ac)
    }

    @Test func timedOpenDoesNotToggleAndRequiresSeparatePress() {
        var keys = HAKeys()
        let ac = parent()
        func input(_ down: Set<Int>, _ time: Double) -> HAKeys.Action {
            keys.input(down: down, held: down, entries: entries(ac), locked: true, generation: 1, now: time)
        }
        #expect(input([0], 1) == .none)
        #expect(keys.elapsed(now: 1.7, generation: 1) == .changed)
        #expect(input([], 2) == .none)
        let tiles = keys.folder?.tiles(locked: true)
        #expect(tiles?[1]?.title == "냉방")
        #expect(tiles?[2]?.symbol == "lock.fill")
        #expect(tiles?[3] == nil)
        #expect(input([2], 3) == .none)
        #expect(input([3], 4) == .none)
        #expect(input([1], 5) == .preset(ac, 0))
        #expect(input([0], 6) == .changed)
        #expect(keys.folder == nil)
    }
}

// AC-006: ambiguous timestamps must never produce a power request.
extension HAKeysTests {
    @Test func durationBoundaryAndDuplicateTime() {
        let ac = parent()
        for end in [1.0, 1.649, 1.65, 1.651] {
            var keys = HAKeys()
            _ = keys.input(down: [0], held: [0], entries: entries(ac), locked: false, generation: 1, now: 1)
            let action = keys.input(down: [], held: [], entries: entries(ac), locked: false, generation: 1, now: end)
            let expected: HAKeys.Action = end == 1 ? .none : end < 1.65 ? .power(ac) : .changed
            #expect(action == expected)
        }
    }
}

// AC-002, AC-006: a normal script or scene binding is never a preset trigger.
extension HAKeysTests {
    @Test func readOnlyPhysicalInput() throws {
        for id in ["lock.front", "scene.cool", "script.hello", "sensor.cpu", "switch.all", "climate._test"] {
            var keys = HAKeys()
            var binding = HABinding(serverID: UUID(), entityID: id)
            let face = HAKeys.Folder(binding: binding, visible: true)
            try binding.validate(visible: true)
            for locked in [true, false] {
                let action = keys.input(down: [0], held: [0], entries: entries(face),
                                        locked: locked, generation: 1, now: 1)
                #expect(action == .none)
                #expect(keys.hold == nil)
            }
            binding.controlLocked = true
            #expect(throws: HABindingError.self) { try binding.validate(visible: true) }
        }
    }
}
