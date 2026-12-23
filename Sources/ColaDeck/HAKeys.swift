import Foundation
import DeckCore

struct HAKeys {
    static let cells = [1, 2, 3, 6, 7, 8]
    static let threshold = 0.65
    struct Folder: Equatable {
        let binding: HABinding
        let visible: Bool

        func tiles(locked: Bool) -> [Tile?] {
            var keys = [Tile?](repeating: nil, count: 15)
            guard !locked || (visible && binding.controlLocked) else { return keys }
            keys[0] = Tile(title: "뒤로", symbol: "chevron.left", colorIndex: 0)
            for (slot, position) in HAKeys.cells.enumerated() {
                guard binding.presets.indices.contains(slot), let preset = binding.presets[slot],
                      !locked || preset.visible else { continue }
                let canRun = !locked || preset.controlLocked
                let icon = preset.entityID.hasPrefix("scene.") ? "sparkles" : "play.fill"
                keys[position] = Tile(title: preset.title, symbol: canRun ? icon : "lock.fill",
                                      colorIndex: canRun ? 2 : 0)
            }
            return keys
        }
    }

    struct Hold {
        let key: Int
        let started: TimeInterval
        let folder: Folder
        let generation: UInt64
    }
    enum Action: Equatable {
        case none, changed, power(Folder), preset(Folder, Int)
    }
    private(set) var folder: Folder?
    private(set) var hold: Hold?

    mutating func cancelHold() { hold = nil }

    mutating func elapsed(now: TimeInterval, generation: UInt64) -> Action {
        guard let hold, hold.generation == generation, now >= hold.started + Self.threshold else { return .none }
        self.hold = nil
        folder = hold.folder
        return .changed
    }

    mutating func input(down: Set<Int>, held: Set<Int>, entries: [Entry?], locked: Bool,
                        generation: UInt64, now: TimeInterval) -> Action {
        if let current = hold {
            guard generation == current.generation, now > current.started, down.isEmpty, held.isSubset(of: [current.key]) else {
                hold = nil
                return .none
            }
            if now >= current.started + Self.threshold { return elapsed(now: now, generation: generation) }
            guard held.isEmpty else { return .none }
            hold = nil
            return .power(current.folder)
        }
        guard down.count == 1, let key = down.first, held == down else { return .none }
        if let folder {
            if key == 0 { self.folder = nil; return .changed }
            guard let slot = Self.cells.firstIndex(of: key),
                  folder.binding.target(preset: slot, locked: locked, visible: folder.visible) != nil
            else { return .none }
            return .preset(folder, slot)
        }
        guard entries.indices.contains(key), let entry = entries[key], let binding = entry.ha,
              binding.target(preset: nil, locked: locked, visible: entry.visible) != nil else { return .none }
        let parent = Folder(binding: binding, visible: entry.visible)
        if binding.entityID.hasPrefix("climate.") {
            hold = Hold(key: key, started: now, folder: parent, generation: generation)
            return .none
        }
        return .power(parent)
    }
}
