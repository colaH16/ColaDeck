import Foundation

/// Merges a Home Assistant snapshot with live state events.
/// Call `beginSnapshot()` before requesting the snapshot. Use a new value for each connection.
public struct HAIndex: Sendable {
    public private(set) var rows: [String: HAEntity] = [:]
    public private(set) var ready = false
    private var pending: [String: HAEntity] = [:]
    private var pendingRemovals: Set<String> = []
    private var tombstones: Set<String> = []
    private var temperatureUnit: String?

    public init() {}

    /// Applies the unit from the server's settings to every row without its own, now and later.
    /// Returns true if `rows` changed.
    @discardableResult
    public mutating func setTemperatureUnit(_ unit: String) -> Bool {
        guard unit != temperatureUnit else { return false }
        temperatureUnit = unit
        let affected = rows.values.filter(\.lacksTemperatureUnit)
        for row in affected { rows[row.id] = resolved(row) }
        return !affected.isEmpty
    }

    /// Takes only newer dates from a list read in the background, and only for rows that are otherwise
    /// unchanged. Everything else is left to the events. Returns the IDs of the updated rows.
    @discardableResult
    public mutating func refreshDates(_ entities: [HAEntity]) -> [String] {
        guard ready else { return [] }
        var refreshed: [String] = []
        for entity in entities {
            let new = resolved(entity)
            guard let old = rows[new.id], new.hasSameContent(as: old), Self.supersedes(new, old),
                  let date = new.reported ?? new.updated else { continue }
            if let oldDate = old.reported ?? old.updated, date <= oldDate { continue }
            rows[new.id] = new
            refreshed.append(new.id)
        }
        return refreshed
    }

    /// Existing rows stay visible, but `ready` is false until the snapshot finishes.
    public mutating func beginSnapshot() {
        ready = false
        // A snapshot requested from here on already covers earlier events.
        tombstones.formUnion(pendingRemovals)
        pendingRemovals.removeAll()
        pending.removeAll()
    }

    /// Returns true only if `rows` changed; buffered and rejected events return false.
    /// A removed ID stays blocked, even for newer states, until the next snapshot.
    @discardableResult
    public mutating func update(_ id: String, entity: HAEntity?) -> Bool {
        if let entity, entity.id != id { return false }
        guard ready else {
            buffer(id, entity)
            return false
        }
        guard let entity = entity.map(resolved) else {
            tombstones.insert(id)
            return rows.removeValue(forKey: id) != nil
        }
        guard !tombstones.contains(id), Self.supersedes(entity, rows[id]) else { return false }
        rows[id] = entity
        return true
    }

    public mutating func finishSnapshot(_ entities: [HAEntity]) {
        var merged: [String: HAEntity] = [:]
        for entity in entities where Self.supersedes(entity, merged[entity.id]) {
            merged[entity.id] = entity
        }
        for (id, entity) in pending {
            // An event alone cannot revive an earlier removal; the snapshot must confirm it.
            if tombstones.contains(id), merged[id] == nil { continue }
            if Self.supersedes(entity, merged[id]) { merged[id] = entity }
        }
        for id in pendingRemovals { merged[id] = nil }
        rows = temperatureUnit == nil ? merged : merged.mapValues(resolved)
        tombstones = pendingRemovals
        pending.removeAll()
        pendingRemovals.removeAll()
        ready = true
    }

    private mutating func buffer(_ id: String, _ entity: HAEntity?) {
        guard let entity else {
            pendingRemovals.insert(id)
            pending[id] = nil
            return
        }
        guard !pendingRemovals.contains(id), Self.supersedes(entity, pending[id]) else { return }
        pending[id] = entity
    }

    private func resolved(_ entity: HAEntity) -> HAEntity {
        guard let temperatureUnit, entity.lacksTemperatureUnit else { return entity }
        var entity = entity
        entity.serverTemperatureUnit = temperatureUnit
        return entity
    }

    /// Equal timestamps favor the later arrival; undated data never replaces dated data.
    private static func supersedes(_ new: HAEntity, _ old: HAEntity?) -> Bool {
        guard let old else { return true }
        guard new != old else { return false }
        guard let oldDate = old.updated else { return true }
        guard let newDate = new.updated else { return false }
        return newDate >= oldDate
    }
}
