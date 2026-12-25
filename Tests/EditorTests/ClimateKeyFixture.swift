import DeckCore
import Foundation

extension Board {
    /// Stores `key` as a climate key whose long press opens a folder tagged with that climate.
    /// Each preset of `binding` becomes a key of the folder, at its cell in `presetCells`.
    mutating func setClimateKey(_ key: Entry, binding: HABinding, at index: Int, on page: UUID) throws {
        let folder = try createFolder(name: key.tile.title, climate: binding)
        for (slot, cell) in binding.presetCells.enumerated() {
            guard let item = binding.presets[slot] else { continue }
            let symbol = item.entityID.hasPrefix("scene.") ? "sparkles" : "play.fill"
            var preset = Entry(tile: Tile(title: item.title, symbol: symbol, colorIndex: 2), visible: item.visible)
            preset.action = .preset(ClimatePreset(serverID: binding.serverID, climateID: binding.entityID, item: item))
            try set(preset, at: cell, on: folder)
        }
        var climate = key
        climate.action = .ha(HABinding(serverID: binding.serverID, entityID: binding.entityID,
                                       controlLocked: binding.controlLocked))
        climate.longAction = .folder(folder)
        try set(climate, at: index, on: page)
    }
}
