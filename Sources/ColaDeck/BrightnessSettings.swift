import Foundation

/// Backlight levels in percent. A preference of this Mac, not of the board.
struct BrightnessSettings: Equatable, Sendable, Codable {
    static let range = 1...100

    var enabled: Bool = false
    var normal: Int = 50
    var locked: Int = 10

    var isValid: Bool { Self.range.contains(normal) && Self.range.contains(locked) }
}

extension BrightnessSettings {
    static let key = "deckBrightness"

    /// Anything but a complete, valid value saved by this app means disabled. A value forced by
    /// device management is ignored, too.
    static func load(from defaults: UserDefaults) -> BrightnessSettings {
        guard !defaults.objectIsForced(forKey: key),
              let stored = defaults.object(forKey: key) as? [String: Any],
              let enabled = flag(stored["enabled"]),
              let normal = integer(stored["normal"]),
              let locked = integer(stored["locked"]) else { return BrightnessSettings() }
        let settings = BrightnessSettings(enabled: enabled, normal: normal, locked: locked)
        return settings.isValid ? settings : BrightnessSettings()
    }

    /// Returns whether the settings will really be used from now on.
    func save(to defaults: UserDefaults) -> Bool {
        guard isValid, !defaults.objectIsForced(forKey: Self.key) else { return false }
        let value: [String: Any] = ["enabled": enabled, "normal": normal, "locked": locked]
        defaults.set(value, forKey: Self.key)
        return Self.load(from: defaults) == self
    }

    // Swift casts between Bool, Int and Double as long as the value fits, so check the stored type.
    private static func flag(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number as CFNumber) else { return nil }
        return Int(exactly: number)
    }
}
