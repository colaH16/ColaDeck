import DeckCore

/// One connection of one device. A reconnected device gets a higher `connection`.
struct HoldDevice: Hashable, Sendable {
    let id: String
    let connection: UInt64

    static func mk2(_ connection: UInt64) -> HoldDevice { HoldDevice(id: "mk2", connection: connection) }
    /// Whichever of two MK.2 joined the hold of the other one.
    static func mk2Shared(_ connection: UInt64) -> HoldDevice {
        HoldDevice(id: "mk2.shared", connection: connection)
    }
    /// One of up to two D200. Each has its own connection.
    static func d200(_ index: Int, _ connection: UInt64) -> HoldDevice {
        HoldDevice(id: "d200.\(index)", connection: connection)
    }
}

/// A physical key that can hold a temporary action.
struct HoldSource: Hashable, Sendable {
    let device: HoldDevice
    let key: Int
}

/// Decides which held keys own the temporary voice action, across all devices. Pure bookkeeping:
/// `DiscordKeys` tracks the voice state and `DiscordClient` sends the commands.
///
/// Only a key-down makes a key a source. A key that lost its action (replaced, cancelled or refused)
/// is simply no source anymore, so it does nothing until it goes down again.
struct DiscordHolds {
    /// A complete snapshot of one device.
    struct Report {
        let device: HoldDevice
        let down: Set<Int>
        let held: Set<Int>
        /// The held keys with a temporary action. Every other held key is a foreign one.
        /// Keys held on another device may be included. They only tell whether opposite actions overlap.
        let actions: [Int: DiscordAction]
        let time: Double
        /// Temporary actions of keys held on decks that may show other entries. Like the keys of another
        /// device in `actions`, they only tell whether opposite actions overlap.
        var overlapping: Set<DiscordAction> = []
    }

    struct Group: Equatable {
        let action: DiscordAction
        /// The key and time of the first key-down.
        let key: Int
        let started: Double
        /// The time of the newest key-down.
        fileprivate(set) var latest: Double
        /// Empty only for a group that was given up before it started and still has to mute.
        fileprivate(set) var sources: Set<HoldSource>
        /// Opposite actions overlapped, so the microphone stays muted at the end.
        fileprivate(set) var mixed: Bool
    }

    /// What the press in progress has to do.
    enum Change: Equatable { case none, released, replaced, cancelled }

    private(set) var group: Group?
    /// The group waits for the previous press to be cleaned up.
    private(set) var isWaiting = false
    /// The waiting group needs a muted microphone, so the previous press must not leave it open.
    var waitsMuted: Bool { isWaiting && (group?.action == .silence || group?.mixed == true) }
    /// The latest connection of each device.
    private var retired: [String: UInt64] = [:]
    private var connections: [String: UInt64] = [:]

    mutating func apply(_ report: Report) -> Change {
        let device = report.device
        if let last = retired[device.id], device.connection <= last { return .none }
        if let known = connections[device.id], device.connection < known { return .none }
        connections[device.id] = device.connection
        // The releases of an earlier connection were never seen, so its keys do not count as released.
        guard drop(where: { $0.device.id == device.id && $0.device != device }) == .none else { return .cancelled }

        guard report.held.allSatisfy({ report.actions[$0] != nil }) else {
            guard let current = group, current.sources.contains(where: { $0.device != device }) else {
                cancel()
                return .cancelled
            }
            // Another device goes on holding. A foreign key ends only what its own device holds.
            return drop { $0.device == device }
        }

        let down = report.down.intersection(report.held)
        let silence = down.filter { report.actions[$0] == .silence }
        // Opposite keys in one report have no order. Muting wins.
        let chosen = silence.isEmpty ? down : silence
        let isReleased = { (source: HoldSource) in source.device == device && !report.held.contains(source.key) }
        guard let key = chosen.min(), let action = report.actions[key] else {
            guard var current = group, !current.sources.isEmpty else { return .none }
            current.sources = current.sources.filter { !isReleased($0) }
            return update(current)
        }

        let sources = Set(chosen.map { HoldSource(device: device, key: $0) })
        let mixed = Set(report.actions.values).union(report.overlapping).count > 1
        if var current = group, current.action == action, !current.sources.isEmpty {
            current.sources = current.sources.filter { !isReleased($0) }.union(sources)
            current.mixed = current.mixed || mixed
            current.latest = max(current.latest, report.time)
            group = current
            return .none
        }
        // Reports of two devices can arrive out of order. The later key-down wins, not the later report.
        if var current = group, !current.sources.isEmpty, report.time < current.latest {
            current.sources = current.sources.filter { !isReleased($0) }
            current.mixed = true
            return update(current)
        }
        let replaces = group != nil && !isWaiting
        group = Group(action: action, key: key, started: report.time, latest: report.time, sources: sources,
                      mixed: mixed || group != nil)
        isWaiting = true
        return replaces ? .replaced : .none
    }

    /// The device is gone without a release. Keys of other devices keep the action.
    mutating func lose(_ device: HoldDevice) -> Change {
        retired[device.id] = max(retired[device.id] ?? 0, device.connection)
        return drop { $0.device == device }
    }

    /// The IDs of the devices that hold the action now.
    var devices: Set<String> { Set((group?.sources ?? []).map(\.device.id)) }

    /// The held keys of these devices do not count anymore, but their next key-down does.
    mutating func cancel(_ ids: Set<String>) {
        _ = drop { ids.contains($0.device.id) }
    }

    /// The waiting group takes over.
    mutating func start() {
        isWaiting = false
        if group?.sources.isEmpty == true { group = nil }
    }

    /// Opposite actions overlapped, but nothing was sent that would leave the microphone muted.
    mutating func requireMute(key: Int, started: Double) {
        if isWaiting {
            group?.mixed = true
        } else {
            group = Group(action: .silence, key: key, started: started, latest: started, sources: [], mixed: true)
            isWaiting = true
        }
    }

    /// No held key counts anymore.
    mutating func cancel() {
        group = nil
        isWaiting = false
    }

    private mutating func drop(where isGone: (HoldSource) -> Bool) -> Change {
        guard var current = group, !current.sources.isEmpty else { return .none }
        current.sources = current.sources.filter { !isGone($0) }
        return update(current) == .released ? .cancelled : .none
    }

    private mutating func update(_ current: Group) -> Change {
        guard current.sources.isEmpty else {
            group = current
            return .none
        }
        let wasWaiting = isWaiting
        cancel()
        guard wasWaiting else { return .released }
        // It never started, but an overlap has to end muted all the same.
        if current.mixed { requireMute(key: current.key, started: current.started) }
        return .none
    }
}
