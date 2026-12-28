import DeckCore

extension Entry {
    func shownBattery(locked: Bool) -> BatteryRule? {
        guard let battery, !locked || (visible && battery.showLocked) else { return nil }
        return battery
    }
}

extension DeviceScreen {
    func battery(at index: Int, board: Board) -> BatteryRule? {
        guard entries.indices.contains(index), let entry = entries[index],
              let rule = entry.shownBattery(locked: session != .unlocked),
              stillShows(entry, at: index, board: board) else { return nil }
        return rule
    }
}

/// The preview and the device use the same presentation, after checking permissions.
/// No appearance changes are written back to the tile in the board.
struct BatteryFace {
    let rule: BatteryRule
    let percent: Int?

    init(_ rule: BatteryRule, percent: Int?) {
        self.rule = rule
        self.percent = BatteryLevel(percent) == nil ? nil : percent
    }

    var reading: String { percent.map { "\($0)%" } ?? "미확인" }

    func decorate(_ tile: inout Tile, value: inout String?, background: inout Int?, warning: Bool) {
        if let palette = rule.background { background = palette.color(percent) }
        guard rule.icon, !warning else { return }
        value = reading
        switch percent ?? -1 {
        case 76...100: tile.symbol = "battery.100"
        case 51...75: tile.symbol = "battery.75"
        case 26...50: tile.symbol = "battery.50"
        case 1...25: tile.symbol = "battery.25"
        case 0: tile.symbol = "battery.0"
        default: tile.symbol = "questionmark.circle"
        }
        switch BatteryLevel(percent) {
        case .critical: tile.colorIndex = 4
        case .low: tile.colorIndex = 3
        case .normal: tile.colorIndex = 1
        case nil: tile.colorIndex = 2
        }
    }
}

extension DeviceFace {
    mutating func applyBattery(_ appearance: BatteryFace) {
        appearance.decorate(&tile, value: &value, background: &backgroundRGB, warning: state != nil)
    }
}
