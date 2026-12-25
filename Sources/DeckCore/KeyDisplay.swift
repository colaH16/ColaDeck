import Foundation

public enum DisplayKind: String, Codable, Hashable, Sendable, CaseIterable {
    /// Any Home Assistant sensor or binary sensor, shown as it is.
    case sensor
    /// Checked for a fitting unit and range. The first two may also come from a climate.
    case temperature, humidity, filterHours, filterAlert
}

/// A live value shown on a key. Holds only where the value comes from, never the value itself.
/// Independent of what the key does, and never a permission to control anything.
public struct KeyDisplay: Codable, Hashable, Sendable {
    // Permission to show one source while locked must not carry over to another.
    public var kind: DisplayKind { didSet { if kind != oldValue { showLocked = false } } }
    public var serverID: UUID { didSet { if serverID != oldValue { showLocked = false } } }
    public var entityID: String { didSet { if entityID != oldValue { showLocked = false } } }
    /// `current_temperature` or `current_humidity` of a climate; nil reads the entity's state.
    public var attribute: String? { didSet { if attribute != oldValue { showLocked = false } } }
    /// For `.filterAlert` only: replacement is due once the hours sensor reaches this limit.
    /// Nil uses a binary sensor's own signal, and leaves an hours sensor without a limit.
    public var thresholdHours: Int? { didSet { if thresholdHours != oldValue { showLocked = false } } }
    /// Whether the value may appear while locked. The key itself must be visible as well.
    public var showLocked: Bool

    public init(
        kind: DisplayKind, serverID: UUID, entityID: String, attribute: String? = nil,
        thresholdHours: Int? = nil, showLocked: Bool = false
    ) {
        self.kind = kind
        self.serverID = serverID
        self.entityID = entityID
        self.attribute = attribute
        self.thresholdHours = thresholdHours
        self.showLocked = showLocked
    }

    /// Whether this entity is the configured one and measures what `kind` shows.
    /// Its current value and availability are not considered.
    public func accepts(_ entity: HAEntity) -> Bool {
        guard isValid, entity.id == entityID else { return false }
        switch kind {
        case .sensor:
            return true
        case .temperature:
            return temperatureUnit(of: entity) != nil
        case .humidity:
            // The unit alone would also match batteries and processor load.
            return attribute != nil || (entity.deviceClass == "humidity" && entity.unit == "%")
        case .filterHours:
            return Self.unitsPerHour(of: entity) != nil
        case .filterAlert:
            return isBinarySensor
                ? [nil, "problem"].contains(entity.deviceClass)
                : Self.unitsPerHour(of: entity) != nil
        }
    }

    /// A short value with its unit, or a status. The caller must pass an entity of `serverID`.
    /// An outdated state is no evidence of the current one, so it reads like an unavailable one.
    public func text(entity: HAEntity?, connected: Bool, now: Date) -> String {
        guard connected else { return "미연결" }
        guard let entity, accepts(entity), !["", "unknown", "unavailable"].contains(entity.state),
              Self.isRecent(entity, now: now), let value = value(of: entity) else { return "확인 불가" }
        return value
    }

    // MARK: - Validation

    /// Whether the fields fit together, regardless of the key they are on.
    var isValid: Bool {
        guard isEntityID(entityID) else { return false }
        switch kind {
        case .sensor:
            return attribute == nil && thresholdHours == nil && (isSensor || isBinarySensor)
        case .temperature, .humidity:
            let name = kind == .temperature ? "current_temperature" : "current_humidity"
            return thresholdHours == nil
                && (attribute == nil ? isSensor : attribute == name && entityID.hasPrefix("climate."))
        case .filterHours:
            return attribute == nil && thresholdHours == nil && isSensor
        case .filterAlert:
            guard attribute == nil else { return false }
            guard let thresholdHours else { return isSensor || isBinarySensor }
            return thresholdHours > 0 && isSensor
        }
    }

    private var isSensor: Bool { entityID.hasPrefix("sensor.") }
    private var isBinarySensor: Bool { entityID.hasPrefix("binary_sensor.") }

    private func temperatureUnit(of entity: HAEntity) -> String? {
        let unit: String?
        if attribute == nil {
            guard [nil, "temperature"].contains(entity.deviceClass) else { return nil }
            unit = entity.unit
        } else {
            // Never guessed: Home Assistant usually leaves the unit out of a climate's attributes,
            // and then the one in its settings applies.
            unit = entity.temperatureUnit ?? entity.unit ?? entity.serverTemperatureUnit
        }
        return unit == "°C" || unit == "°F" ? unit : nil
    }

    private static func unitsPerHour(of entity: HAEntity) -> Double? {
        guard [nil, "duration"].contains(entity.deviceClass) else { return nil }
        switch entity.unit {
        case "h": return 1
        case "min": return 60
        default: return nil
        }
    }

    // MARK: - Values

    private static let maxHours = 1_000_000.0
    /// Applies to every kind, and to dates in the future as well.
    private static let maxAge: TimeInterval = 24 * 60 * 60

    /// Nil if the accepted entity has no usable value.
    private func value(of entity: HAEntity) -> String? {
        switch kind {
        case .sensor:
            return isBinarySensor ? Self.signal(entity, on: "켜짐", off: "꺼짐") : Self.generic(entity)
        case .temperature:
            guard let unit = temperatureUnit(of: entity),
                  let value = attribute == nil ? Self.number(entity.state) : entity.currentTemperature,
                  (unit == "°C" ? -273.15...1000 : -459.67...1832).contains(value) else { return nil }
            return Self.rounded(value) + unit
        case .humidity:
            guard let value = attribute == nil ? Self.number(entity.state) : entity.currentHumidity,
                  (0...100).contains(value) else { return nil }
            return Self.rounded(value) + "%"
        case .filterHours:
            return Self.hours(entity).map { Self.rounded($0) + "시간" }
        case .filterAlert:
            if isBinarySensor { return Self.signal(entity, on: "교체 필요", off: "정상") }
            guard let hours = Self.hours(entity) else { return nil }
            guard let thresholdHours else { return "기준 미설정" }
            return hours >= Double(thresholdHours) ? "교체 필요" : "정상"
        }
    }

    /// Prefers the last report, because an unchanged state keeps its old `updated` date.
    /// An undated state counts as recent, since nothing shows that it is old.
    private static func isRecent(_ entity: HAEntity, now: Date) -> Bool {
        guard let date = entity.reported ?? entity.updated else { return true }
        return abs(now.timeIntervalSince(date)) <= maxAge
    }

    private static func signal(_ entity: HAEntity, on: String, off: String) -> String? {
        switch entity.state {
        case "on": return on
        case "off": return off
        default: return nil
        }
    }

    private static func hours(_ entity: HAEntity) -> Double? {
        guard let units = unitsPerHour(of: entity), let value = number(entity.state) else { return nil }
        let hours = value / units
        return (0...maxHours).contains(hours) ? hours : nil
    }

    private static func generic(_ entity: HAEntity) -> String? {
        let unit = bounded(entity.unit ?? "", to: 8)
        guard !unit.isEmpty else {
            let text = bounded(entity.state, to: 16)
            // Rejects "nan" and "inf", which some integrations report as a state.
            return text.isEmpty || Double(text)?.isFinite == false ? nil : text
        }
        guard let value = number(entity.state) else { return nil }
        // Significant digits keep a tiny value distinct from zero.
        let text = entity.state.utf8.count <= 10 ? entity.state : String(format: "%.6g", value)
        return unit.hasPrefix("°") || unit.hasPrefix("%") ? text + unit : "\(text) \(unit)"
    }

    /// Plain decimal numbers only. `Double` alone would also accept hexadecimal and "nan".
    private static func number(_ text: String) -> Double? {
        guard text.utf8.allSatisfy({ (48...57).contains($0) || "+-.eE".utf8.contains($0) }),
              let value = Double(text), value.isFinite else { return nil }
        return value
    }

    /// At most one decimal, without a trailing ".0" or a negative zero.
    private static func rounded(_ value: Double) -> String {
        let text = String(format: "%.1f", (value * 10).rounded() / 10 + 0)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    /// Counts scalars, because a single character can hold any number of combining marks.
    private static func bounded(_ text: String, to limit: Int) -> String {
        let line = HAEntity.singleLine(String(text.unicodeScalars.prefix(256)))
            .precomposedStringWithCanonicalMapping
        guard line.unicodeScalars.count > limit else { return line }
        return String(line.unicodeScalars.prefix(limit - 1)) + "…"
    }
}
