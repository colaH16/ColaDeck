import Foundation

/// Strict parser: lowercase ASCII snake `domain.object`, 1...255 bytes.
/// Every executable path must pass through this parser.
private enum HAEntityID {
    static func domain(of id: String) -> String? {
        guard (1...255).contains(id.utf8.count) else { return nil }
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy(isSnake), parts[1] != "all" else { return nil }
        return String(parts[0])
    }

    static func canTogglePower(_ id: String) -> Bool {
        switch domain(of: id) {
        case "fan", "climate", "switch", "light": return true
        default: return false
        }
    }

    static func canRunAsPreset(_ id: String) -> Bool {
        switch domain(of: id) {
        case "scene", "script": return true
        default: return false
        }
    }

    private static func isSnake(_ part: Substring) -> Bool {
        let underscore = UInt8(ascii: "_")
        var previous = underscore // Rejects a leading underscore.
        for byte in part.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                break
            case underscore where previous != underscore:
                break
            default:
                return false
            }
            previous = byte
        }
        return previous != underscore // Rejects empty and trailing underscore.
    }
}

public extension HAEntity {
    /// Whether the ID alone permits power control; the current state is not considered.
    var canTogglePower: Bool { HAEntityID.canTogglePower(id) }

    /// Whether the ID alone permits use as a climate preset; the current state is not considered.
    var canRunAsPreset: Bool { HAEntityID.canRunAsPreset(id) }

    /// Case-insensitive search over name and ID. A blank query matches everything.
    func matches(_ query: String) -> Bool {
        // NFC keeps decomposed Hangul input comparable with composed names.
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
        guard !needle.isEmpty else { return true }
        return name.precomposedStringWithCanonicalMapping.range(of: needle, options: .caseInsensitive) != nil
            || id.range(of: needle, options: .caseInsensitive) != nil
    }

    /// Single-line state text for display only; never use it for control decisions.
    var displayState: String {
        let value = Self.singleLine(state)
        switch value {
        case "on": return "켜짐"
        case "off": return "꺼짐"
        case "", "unknown": return "알 수 없음"
        case "unavailable": return "사용할 수 없음"
        default:
            let suffix = Self.singleLine(unit ?? "")
            return suffix.isEmpty ? value : "\(value) \(suffix)"
        }
    }

    internal static func singleLine(_ text: String) -> String {
        text.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

public enum HABindingError: Error, Equatable, Sendable {
    /// Malformed ID, or locked control or a power direction requested for a read-only entity.
    case invalidEntity
    case invalidPresetCount
    case invalidPresetPositions
    case lockedControlRequiresVisibility
    case presetsRequireClimate
    case invalidPresetEntity(slot: Int)
    case invalidPresetTitle(slot: Int)
    case presetLockedControlRequiresVisibility(slot: Int)
}

public struct HAPreset: Codable, Equatable, Sendable {
    public var entityID: String
    public var title: String
    public var visible: Bool
    public var controlLocked: Bool

    public init(entityID: String, title: String, visible: Bool = false, controlLocked: Bool = false) {
        self.entityID = entityID
        self.title = title
        self.visible = visible
        self.controlLocked = controlLocked
    }
}

/// What a key does to a device with power. The raw values are stored in files.
public enum HAPower: String, Codable, CaseIterable, Hashable, Sendable {
    case on, off, toggle
}

public struct HABinding: Codable, Equatable, Sendable {
    private static let presetCount = 6

    public var serverID: UUID
    public var entityID: String
    public var controlLocked: Bool
    /// Applies to the device itself, never to its presets.
    public var power: HAPower
    /// Always six slots; `nil` is an empty slot.
    public var presets: [HAPreset?]
    public private(set) var presetPositions: [Int]?

    /// `false` means the binding is read-only.
    public var canTogglePower: Bool { HAEntityID.canTogglePower(entityID) }

    public init(serverID: UUID, entityID: String, controlLocked: Bool = false, power: HAPower = .toggle) {
        self.serverID = serverID
        self.entityID = entityID
        self.controlLocked = controlLocked
        self.power = power
        self.presets = Array(repeating: nil, count: Self.presetCount)
    }

    /// Accepts any Home Assistant entity; those that cannot toggle power are read-only.
    /// `visible` is the binding's visibility while locked.
    public func validate(visible: Bool) throws {
        guard isEntityID(entityID) else { throw HABindingError.invalidEntity }
        try validatePositions()
        guard presets.count == Self.presetCount else { throw HABindingError.invalidPresetCount }
        guard canTogglePower || (!controlLocked && power == .toggle) else { throw HABindingError.invalidEntity }
        guard visible || !controlLocked else { throw HABindingError.lockedControlRequiresVisibility }

        let isClimate = HAEntityID.domain(of: entityID) == "climate"
        for (slot, entry) in presets.enumerated() {
            guard let preset = entry else { continue }
            guard isClimate else { throw HABindingError.presetsRequireClimate }
            guard HAEntityID.canRunAsPreset(preset.entityID) else {
                throw HABindingError.invalidPresetEntity(slot: slot)
            }
            guard preset.title.utf8.count <= Tile.maxTitleBytes, preset.title.count <= 16,
                  !preset.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw HABindingError.invalidPresetTitle(slot: slot)
            }
            // A hidden binding also hides its presets.
            guard !preset.controlLocked || (visible && preset.visible) else {
                throw HABindingError.presetLockedControlRequiresVisibility(slot: slot)
            }
        }
    }

    /// Returns the only entity this action may control, or `nil` if denied.
    /// Visibility and locked-control flags gate access only while locked;
    /// a read-only or malformed configuration is denied in either state.
    public func target(preset: Int?, locked: Bool, visible: Bool) -> String? {
        guard canTogglePower, (try? validate(visible: visible)) != nil else { return nil }
        guard !locked || (visible && controlLocked) else { return nil }
        guard let slot = preset else { return entityID }
        guard presets.indices.contains(slot), let entry = presets[slot] else { return nil }
        guard !locked || (entry.visible && entry.controlLocked) else { return nil }
        return entry.entityID
    }
}

extension HABinding {
    private enum CodingKeys: String, CodingKey {
        case serverID, entityID, controlLocked, presets, presetPositions, target
    }

    /// Replaces the plain `entityID` when the direction is fixed. Older versions require that field,
    /// so they refuse such a binding instead of toggling the device.
    private struct DirectedTarget: Codable {
        let entityID: String
        let power: HAPower
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        serverID = try fields.decode(UUID.self, forKey: .serverID)
        if fields.contains(.target) {
            let target = try fields.decode(DirectedTarget.self, forKey: .target)
            guard target.power != .toggle, !fields.contains(.entityID) else {
                throw DecodingError.dataCorruptedError(forKey: .target, in: fields, debugDescription: "Invalid target")
            }
            entityID = target.entityID
            power = target.power
        } else {
            entityID = try fields.decode(String.self, forKey: .entityID)
            power = .toggle
        }
        controlLocked = try fields.decode(Bool.self, forKey: .controlLocked)
        presets = try fields.decode([HAPreset?].self, forKey: .presets)
        presetPositions = try fields.decodeIfPresent([Int].self, forKey: .presetPositions)
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(serverID, forKey: .serverID)
        if power == .toggle {
            try fields.encode(entityID, forKey: .entityID)
        } else {
            try fields.encode(DirectedTarget(entityID: entityID, power: power), forKey: .target)
        }
        try fields.encode(controlLocked, forKey: .controlLocked)
        try fields.encode(presets, forKey: .presets)
        try fields.encodeIfPresent(presetPositions, forKey: .presetPositions)
    }

    /// The entity, with the direction unless it toggles. For previews.
    var directedLabel: String {
        switch power {
        case .on: "\(entityID) 켜기"
        case .off: "\(entityID) 끄기"
        case .toggle: entityID
        }
    }
}

public struct HAInvocation: Equatable, Sendable {
    public let entityID: String
    public let domain: String
    public let service: String
    /// `nil` for request-only actions, whose outcome cannot be confirmed.
    public let expectedOn: Bool?

    public init?(entity: HAEntity) {
        self.init(entity: entity, power: .toggle)
    }

    /// `nil` if the state is unknown or the device already is as requested.
    /// Scenes and scripts have no direction and accept only `.toggle`.
    public init?(entity: HAEntity, power: HAPower) {
        guard let domain = HAEntityID.domain(of: entity.id) else { return nil }
        switch domain {
        case "climate", "fan", "switch", "light":
            guard let isOn = Self.isOn(domain: domain, state: entity.state) else { return nil }
            let turnsOn = switch power {
            case .on: true
            case .off: false
            case .toggle: !isOn
            }
            guard turnsOn != isOn else { return nil }
            service = turnsOn ? "turn_on" : "turn_off"
            expectedOn = turnsOn
        case "scene":
            // A scene is "unknown" until first use.
            guard power == .toggle, !entity.state.isEmpty, entity.state != "unavailable" else { return nil }
            service = "turn_on"
            expectedOn = nil
        case "script":
            guard power == .toggle, entity.state == "off" else { return nil }
            service = "turn_on"
            expectedOn = nil
        default:
            return nil
        }
        entityID = entity.id
        self.domain = domain
    }

    public func confirmed(by entity: HAEntity) -> Bool {
        guard let expectedOn, entity.id == entityID,
              let isOn = Self.isOn(domain: domain, state: entity.state) else { return false }
        return isOn == expectedOn
    }

    private static func isOn(domain: String, state: String) -> Bool? {
        switch (domain, state) {
        case ("fan", "off"), ("climate", "off"), ("switch", "off"), ("light", "off"):
            return false
        case ("fan", "on"), ("switch", "on"), ("light", "on"),
             ("climate", "cool"), ("climate", "heat"), ("climate", "heat_cool"),
             ("climate", "auto"), ("climate", "dry"), ("climate", "fan_only"):
            return true
        default:
            return nil
        }
    }
}

extension HABinding {
    private static let defaultPresetCells = [1, 2, 3, 6, 7, 8]
    private static let placeableCells = 1...14 // Physical index 0 is reserved for Back.

    /// Physical key index for each of the six preset slots, assigned or not.
    public var presetCells: [Int] {
        presetPositions ?? Self.defaultPresetCells
    }

    internal func validatePositions() throws {
        guard let positions = presetPositions else { return }
        guard HAEntityID.domain(of: entityID) == "climate",
              positions.count == 6,
              Set(positions).count == 6,
              positions.allSatisfy({ Self.placeableCells.contains($0) })
        else { throw HABindingError.invalidPresetPositions }
    }

    /// Moves the assigned preset at `source` to `destination`, swapping with an assigned occupant.
    /// An unassigned slot remembered at `destination` is relocated to the first empty cell.
    /// Returns `false`, leaving the binding unchanged, if the move is not allowed.
    @discardableResult
    public mutating func movePreset(from source: Int, to destination: Int) -> Bool {
        guard source != destination,
              Self.placeableCells.contains(source),
              Self.placeableCells.contains(destination),
              HAEntityID.domain(of: entityID) == "climate",
              presets.count == 6,
              (try? validatePositions()) != nil
        else { return false }

        var cells = presetCells
        guard let moving = cells.firstIndex(of: source), presets[moving] != nil else { return false }
        let occupant = cells.firstIndex(of: destination)
        cells[moving] = destination

        if let occupant {
            if presets[occupant] != nil {
                cells[occupant] = source
            } else {
                guard let empty = Self.placeableCells.first(where: { !cells.contains($0) })
                else { return false }
                cells[occupant] = empty
            }
        }

        presetPositions = cells
        return true
    }
}
