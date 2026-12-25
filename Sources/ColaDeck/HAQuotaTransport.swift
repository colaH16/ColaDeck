import DeckCore
import Foundation

/// The usage records of the three quota sensors on one connection. Use a new value for each connection.
/// `HAIndex` decides which state of an entity is the latest. This only keeps a record from going back.
struct HAQuotaMirror {
    private struct Slot {
        /// The last accepted record. Kept while the sensor is unavailable, to recognize what it repeats later.
        var record: HAQuotaRecord?
        var isAvailable = false
        /// The latest measurement and its account. Outlives an empty record and a removed sensor.
        var measured: Measured?
    }

    /// How far the measurements of one account have come.
    private struct Measured {
        let account: String
        /// The latest one that was plausible when it arrived.
        var past: Date?
        /// The latest one that was ahead of the clock, until a plausible one follows.
        var ahead: Date?

        /// Returns false for a step back. A wrong date from the future never holds back a plausible one.
        mutating func advance(to date: Date, now: Date) -> Bool {
            func isPlausible(_ time: Date) -> Bool { time.timeIntervalSince(now) <= HAQuotaMirror.clockTolerance }
            if isPlausible(date) {
                // `past` may be ahead, too, if the clock of this Mac was corrected since.
                if let past, isPlausible(past), date < past { return false }
                past = date
                ahead = nil
            } else {
                if let latest = [past, ahead].compactMap({ $0 }).max(), date < latest { return false }
                ahead = date
            }
            return true
        }
    }

    /// The same as in `QuotaPreferences`, which pauses records that are further ahead.
    private static let clockTolerance: TimeInterval = 60

    private let wallClock: () -> Date
    private var slots: [QuotaTarget: Slot] = [:]

    init(wallClock: @escaping () -> Date = { Date() }) {
        self.wallClock = wallClock
    }

    /// Only what the server currently offers. A record without a sample is an answer; no record is an outage.
    var records: [QuotaTarget: HAQuotaRecord] {
        slots.compactMapValues { $0.isAvailable ? $0.record : nil }
    }

    /// The accounts with a sensor of their own, so never `.all`.
    static let sensors: [QuotaTarget: String] = {
        var sensors: [QuotaTarget: String] = [:]
        for target in QuotaTarget.allCases { sensors[target] = HAQuotaRecord.entityID(for: target) }
        return sensors
    }()

    static func target(of entityID: String) -> QuotaTarget? {
        sensors.first { $0.value == entityID }?.key
    }

    static func sensors(for targets: Set<QuotaTarget>) -> Set<String> {
        Set(targets.contains(.all) ? Array(sensors.values) : targets.compactMap { sensors[$0] })
    }

    /// Takes the latest state of a sensor, or nil if the server has none.
    mutating func observe(_ target: QuotaTarget, _ entity: HAEntity?) {
        var slot = slots[target] ?? Slot()
        defer { slots[target] = slot }
        guard let entity else {
            // A sensor created anew may count its revisions from the start.
            slot.record = nil
            slot.isAvailable = false
            return
        }
        // Invalid attributes count as an outage, too.
        guard entity.state != "unavailable", let new = entity.quota else {
            slot.isAvailable = false
            return
        }
        if let last = slot.record, new.revision <= last.revision {
            if new == last { slot.isAvailable = true }
            return
        }
        if let sample = new.sample {
            var measured = Measured(account: sample.accountRef)
            if let known = slot.measured, known.account == sample.accountRef { measured = known }
            guard measured.advance(to: sample.measuredAt, now: wallClock()) else { return }
            slot.measured = measured
        }
        slot.record = new
        slot.isAvailable = true
    }
}

/// What `HomeAssistant` last announced through `onQuotaChange`.
struct HAQuotaState: Equatable {
    var serverID: UUID?
    var ready = false
    var records: [QuotaTarget: HAQuotaRecord] = [:]
}

/// The one-time read of all states behind an explicit refresh. Only the rows of `sensors` are used.
struct HAQuotaRead {
    let request: Int
    var sensors: Set<String>
    let expires: TimeInterval
}
