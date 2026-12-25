import Foundation

public struct HAEntity: Equatable, Sendable {
    public let id: String
    public let name: String
    public let state: String
    public let unit: String?
    public let modes: [String]
    public internal(set) var updated: Date?
    /// What a sensor or binary sensor measures; nil for other entities.
    public let deviceClass: String?
    /// Measured values of a climate, never its targets; nil for other entities.
    public let currentTemperature: Double?
    public let currentHumidity: Double?
    /// The unit of `currentTemperature`, if the climate states one.
    public let temperatureUnit: String?
    /// The unit in the server's settings. `HAIndex` sets it only where the entity itself states none.
    public internal(set) var serverTemperatureUnit: String?
    /// When the state was last written, even if unchanged; nil if the server does not say.
    /// Tells how fresh the state is. `updated` alone decides which of two states is newer.
    public internal(set) var reported: Date?
    /// Only for the entities named by `HAQuotaRecord.entityID(for:)`; nil if theirs is not valid.
    public var quota: HAQuotaRecord?

    public init(
        id: String, name: String, state: String, modes: [String] = [], updated: Date? = nil, unit: String? = nil,
        deviceClass: String? = nil, currentTemperature: Double? = nil, currentHumidity: Double? = nil,
        temperatureUnit: String? = nil, reported: Date? = nil, quota: HAQuotaRecord? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.unit = unit
        self.modes = modes
        self.updated = updated
        self.deviceClass = deviceClass
        self.currentTemperature = currentTemperature
        self.currentHumidity = currentHumidity
        self.temperatureUnit = temperatureUnit
        self.reported = reported
        self.quota = quota
    }

    /// Measures a temperature whose unit only the server's settings can tell.
    public var lacksTemperatureUnit: Bool {
        currentTemperature != nil && temperatureUnit == nil && unit == nil
    }

    /// Compares everything except the dates.
    public func hasSameContent(as other: HAEntity) -> Bool {
        var copy = self
        copy.updated = other.updated
        copy.reported = other.reported
        return copy == other
    }
}

/// Deliberately payload-free, so errors never carry frame contents.
public enum HAWireError: Error, Equatable, Sendable {
    case frameTooLarge
    case malformedFrame
}

public enum HAIncoming: Sendable, Equatable {
    case challenge
    case authorized
    case denied
    case result(Int, Bool)
    case snapshot(Int, [HAEntity])
    /// The answer to `get_config`, reduced to the unit: always "°C" or "°F".
    case temperatureUnit(Int, String)
    case changed(Int, String, HAEntity?)
    case pong(Int)
    case ignored

    public static let maxFrameBytes = 32 * 1024 * 1024

    public static func parse(_ data: Data) throws -> HAIncoming {
        guard data.count <= maxFrameBytes else { throw HAWireError.frameTooLarge }
        do {
            return try JSONDecoder().decode(Frame.self, from: data).message
        } catch {
            throw HAWireError.malformedFrame // Drop DecodingError: it may quote input.
        }
    }
}

private enum Key: String, CodingKey {
    case type, id, success, result, event, data, state, attributes
    case eventType = "event_type"
    case entityID = "entity_id"
    case newState = "new_state"
    case friendlyName = "friendly_name"
    case mode
    case unit = "unit_of_measurement"
    case hvacModes = "hvac_modes"
    case lastUpdated = "last_updated"
    case lastReported = "last_reported"
    case deviceClass = "device_class"
    case currentTemperature = "current_temperature"
    case currentHumidity = "current_humidity"
    case temperatureUnit = "temperature_unit"
}

private struct Frame: Decodable {
    let message: HAIncoming

    init(from decoder: any Decoder) throws {
        let root = try decoder.container(keyedBy: Key.self)

        // Strict Int decoding rejects booleans, strings, fractions and overflow.
        func requestID() throws -> Int {
            let id = try root.decode(Int.self, forKey: .id)
            guard id > 0 else { throw HAWireError.malformedFrame }
            return id
        }

        switch try root.decode(String.self, forKey: .type) {
        case "auth_required": message = .challenge
        case "auth_ok": message = .authorized
        case "auth_invalid": message = .denied
        case "pong": message = .pong(try requestID())
        case "result":
            let id = try requestID()
            let success = try root.decode(Bool.self, forKey: .success)
            if success, let rows = try? root.decode([Lossy<Row>?].self, forKey: .result) {
                message = .snapshot(id, rows.compactMap { $0?.value?.entity })
            } else if success, let unit = (try? root.decode(ServerConfig.self, forKey: .result))?.units.temperature,
                      unit == "°C" || unit == "°F" {
                message = .temperatureUnit(id, unit)
            } else {
                message = .result(id, success)
            }
        case "event":
            guard let event = try? root.nestedContainer(keyedBy: Key.self, forKey: .event),
                  (try? event.decode(String.self, forKey: .eventType)) == "state_changed"
            else {
                message = .ignored
                return
            }
            let id = try requestID()
            let data = try event.nestedContainer(keyedBy: Key.self, forKey: .data)
            let entityID = try data.decode(String.self, forKey: .entityID)
            guard isEntityID(entityID), data.contains(.newState) else {
                throw HAWireError.malformedFrame
            }
            if try data.decodeNil(forKey: .newState) {
                message = .changed(id, entityID, nil)
            } else {
                let entity = try data.decode(Row.self, forKey: .newState).entity
                guard entity.id == entityID else { throw HAWireError.malformedFrame }
                message = .changed(id, entityID, entity)
            }
        default: message = .ignored
        }
    }
}

/// Location and other private settings in the same answer are never read.
private struct ServerConfig: Decodable {
    struct Units: Decodable { let temperature: String }
    enum CodingKeys: String, CodingKey { case units = "unit_system" }
    let units: Units
}

private struct Row: Decodable {
    let entity: HAEntity

    init(from decoder: any Decoder) throws {
        let row = try decoder.container(keyedBy: Key.self)
        let id = try row.decode(String.self, forKey: .entityID)
        guard isEntityID(id) else { throw HAWireError.malformedFrame }
        let state = try row.decode(String.self, forKey: .state)
        let attributes = try? row.nestedContainer(keyedBy: Key.self, forKey: .attributes)
        let friendly = (try? attributes?.decode(String.self, forKey: .friendlyName)) ?? ""
        let isBlank = friendly.allSatisfy { $0.isWhitespace }
        // Do not retain protected text in either snapshots or live events.
        // A text input without a recognized plain-text mode is private by default.
        let mode = try? attributes?.decode(String.self, forKey: .mode).lowercased()
        let textInput = id.hasPrefix("text.") || id.hasPrefix("input_text.")
        let hide = mode == "password" || (textInput && mode != "text")
        let modes = (try? attributes?.decode([Lossy<String>?].self, forKey: .hvacModes)) ?? []
        let unit = try? attributes?.decode(String.self, forKey: .unit)
        let updated = try? row.decode(String.self, forKey: .lastUpdated)
        let reported = try? row.decode(String.self, forKey: .lastReported)
        // Attributes of the wrong type are dropped, and other domains keep none of these.
        let sensor = !hide && (id.hasPrefix("sensor.") || id.hasPrefix("binary_sensor.")) ? attributes : nil
        let climate = !hide && id.hasPrefix("climate.") ? attributes : nil
        // An invalid record is dropped as a whole; the entity and its siblings stay.
        var quota: HAQuotaRecord?
        if !hide, let target = HAQuotaRecord.target(of: id),
           let record = try? row.decode(HAQuotaAttributes.self, forKey: .attributes) {
            quota = HAQuotaRecord(record, target: target, state: state)
        }
        entity = HAEntity(id: id, name: isBlank ? id : friendly, state: hide ? "••••" : state,
                          modes: hide ? [] : modes.compactMap { $0?.value },
                          updated: updated.flatMap(parseTimestamp), unit: hide ? nil : unit,
                          deviceClass: try? sensor?.decode(String.self, forKey: .deviceClass),
                          currentTemperature: try? climate?.decode(Double.self, forKey: .currentTemperature),
                          currentHumidity: try? climate?.decode(Double.self, forKey: .currentHumidity),
                          temperatureUnit: try? climate?.decode(String.self, forKey: .temperatureUnit),
                          reported: reported.flatMap(parseTimestamp), quota: quota)
    }
}

/// Lets one bad array element be skipped without losing its siblings.
private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

func isEntityID(_ id: String) -> Bool {
    let parts = id.utf8.split(separator: 46, omittingEmptySubsequences: false)
    return id.utf8.count <= 255 && parts.count == 2 && parts.allSatisfy { part in
        !part.isEmpty && part.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
    }
}

/// Formatter-free ISO 8601 parsing. A timezone is required; fractions are optional.
func parseTimestamp(_ text: String) -> Date? {
    let b = Array(text.utf8)
    func number(_ start: Int, _ length: Int) -> Int? {
        guard start + length <= b.count else { return nil }
        var value = 0
        for byte in b[start..<(start + length)] {
            guard (48...57).contains(byte) else { return nil }
            value = value * 10 + Int(byte - 48)
        }
        return value
    }
    guard (20...40).contains(b.count), b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58,
          let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
          let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
          year > 0, (1...12).contains(month), hour < 24, minute < 60, second < 60
    else { return nil }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    let monthDays = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    guard (1...monthDays[month - 1]).contains(day) else { return nil }

    var i = 19, fraction = 0.0, scale = 0.1
    if b[i] == 46 {
        i += 1
        let start = i
        while let digit = number(i, 1) { fraction += Double(digit) * scale; scale /= 10; i += 1 }
        guard i > start, i < b.count else { return nil }
    }
    var offset = 0
    if b[i] == 90 {
        guard i + 1 == b.count else { return nil }
    } else {
        guard b[i] == 43 || b[i] == 45, i + 6 == b.count, b[i + 3] == 58,
              let h = number(i + 1, 2), let m = number(i + 4, 2), h < 24, m < 60 else { return nil }
        offset = (h * 3600 + m * 60) * (b[i] == 45 ? -1 : 1)
    }
    // Gregorian date to days since 1970, counting years from March.
    let y = month <= 2 ? year - 1 : year
    let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
    let days = y * 365 + y / 4 - y / 100 + y / 400 + dayOfYear - 719_468
    let seconds = days * 86_400 + hour * 3600 + minute * 60 + second - offset
    return Date(timeIntervalSince1970: Double(seconds) + fraction)
}
