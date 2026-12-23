import Foundation

/// Strict parser: lowercase ASCII snake `domain.object`, 1...255 bytes.
private enum HAEntityID {
    static func domain(of id: String) -> String? {
        guard (1...255).contains(id.utf8.count) else { return nil }
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy(isSnake), parts[1] != "all" else { return nil }
        return String(parts[0])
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

public enum HABindingError: Error, Equatable, Sendable {
    case invalidEntity
    case invalidPresetCount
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

public struct HABinding: Codable, Equatable, Sendable {
    private static let presetCount = 6

    public var serverID: UUID
    public var entityID: String
    public var controlLocked: Bool
    /// Always six slots; `nil` is an empty slot.
    public var presets: [HAPreset?]

    public init(serverID: UUID, entityID: String, controlLocked: Bool = false) {
        self.serverID = serverID
        self.entityID = entityID
        self.controlLocked = controlLocked
        self.presets = Array(repeating: nil, count: Self.presetCount)
    }

    /// `visible` is the binding's visibility while locked.
    public func validate(visible: Bool) throws {
        guard let domain = HAEntityID.domain(of: entityID), domain == "climate" || domain == "fan" else {
            throw HABindingError.invalidEntity
        }
        guard presets.count == Self.presetCount else { throw HABindingError.invalidPresetCount }
        guard visible || !controlLocked else { throw HABindingError.lockedControlRequiresVisibility }

        for (slot, entry) in presets.enumerated() {
            guard let preset = entry else { continue }
            guard domain == "climate" else { throw HABindingError.presetsRequireClimate }
            guard let presetDomain = HAEntityID.domain(of: preset.entityID),
                  presetDomain == "scene" || presetDomain == "script" else {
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
    /// a malformed configuration is denied in either state.
    public func target(preset: Int?, locked: Bool, visible: Bool) -> String? {
        guard (try? validate(visible: visible)) != nil else { return nil }
        guard !locked || (visible && controlLocked) else { return nil }
        guard let slot = preset else { return entityID }
        guard presets.indices.contains(slot), let entry = presets[slot] else { return nil }
        guard !locked || (entry.visible && entry.controlLocked) else { return nil }
        return entry.entityID
    }
}

public struct HAInvocation: Equatable, Sendable {
    public let entityID: String
    public let domain: String
    public let service: String
    /// `nil` for request-only actions, whose outcome cannot be confirmed.
    public let expectedOn: Bool?

    public init?(entity: HAEntity) {
        guard let domain = HAEntityID.domain(of: entity.id) else { return nil }
        switch domain {
        case "climate", "fan":
            guard let isOn = Self.isOn(domain: domain, state: entity.state) else { return nil }
            service = isOn ? "turn_off" : "turn_on"
            expectedOn = !isOn
        case "scene":
            // A scene is "unknown" until first use.
            guard !entity.state.isEmpty, entity.state != "unavailable" else { return nil }
            service = "turn_on"
            expectedOn = nil
        case "script":
            guard entity.state == "off" else { return nil }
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
        case ("fan", "off"), ("climate", "off"):
            return false
        case ("fan", "on"),
             ("climate", "cool"), ("climate", "heat"), ("climate", "heat_cool"),
             ("climate", "auto"), ("climate", "dry"), ("climate", "fan_only"):
            return true
        default:
            return nil
        }
    }
}
