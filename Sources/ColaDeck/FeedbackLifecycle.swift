import DeckCore
import Foundation

/// A connection that a phase can depend on.
enum FeedbackService: Hashable, Sendable {
    case home, discord, obs

    /// Nil for actions that work without a connection.
    init?(_ action: KeyAction?) {
        switch action {
        case .ha?, .preset?: self = .home
        case .discord?: self = .discord
        case .obs(.launch)?, .folder?, .previousPage?, .nextPage?, .local?, .quota?, .multi?, nil: return nil
        case .obs?: self = .obs
        }
    }
}

/// What to draw for recent presses. Purely visual, so nothing here can trigger or allow an action.
struct PressFeedback: Equatable {
    /// How long decorations stay after the physical key-up.
    static let neighborTail: TimeInterval = 0.170
    static let keyTail: TimeInterval = 0.450

    struct Press: Equatable {
        let key: Int
        /// The HID time of the key-down. Together with the key it identifies the press.
        let started: TimeInterval
        var phase = NeighborFeedback.Phase.pressed
        /// Only the newest press decorates its neighbors, and only if its key went down alone.
        /// Once lost, this never comes back.
        var neighbors = true
        var released: TimeInterval?
        /// The service that `phase` depends on.
        var service: FeedbackService?
        /// Services that lost their connection since the key-down. They can no longer mark this press.
        var lost: Set<FeedbackService> = []

        fileprivate mutating func neutralize() {
            phase = .pressed
            service = nil
        }
    }

    /// Oldest first.
    private(set) var presses: [Press] = []

    /// The next time something disappears. Nil while every key is still down.
    var deadline: TimeInterval? {
        presses.compactMap { press in
            press.released.map { $0 + (press.neighbors ? Self.neighborTail : Self.keyTail) }
        }.min()
    }

    /// The presses without their countdown and services, which are not visible.
    var appearance: [Press] {
        presses.map { press in
            var press = press
            press.released = nil
            press.service = nil
            press.lost = []
            return press
        }
    }

    mutating func clear() { presses = [] }

    /// Replaces everything already released. Other keys still down stay marked, without neighbors.
    /// Keys that go down together get no neighbors either, since none of them is the newest.
    mutating func press(_ keys: Set<Int>, at time: TimeInterval) {
        guard !keys.isEmpty else { return }
        presses.removeAll { $0.released != nil || keys.contains($0.key) }
        for index in presses.indices { presses[index].neighbors = false }
        disarm()
        presses += keys.sorted().map { Press(key: $0, started: time, neighbors: keys.count == 1) }
    }

    /// `physical` holds all keys that are down, including those the current frame ignores.
    mutating func observe(_ physical: Set<Int>, at time: TimeInterval) {
        for index in presses.indices {
            let press = presses[index]
            guard press.released == nil, time >= press.started, !physical.contains(press.key) else { continue }
            presses[index].released = time
            if press.phase == .warning { presses[index].neutralize() }
        }
    }

    /// Never restarts a countdown or revives a press that is gone.
    mutating func mark(_ phase: NeighborFeedback.Phase, key: Int, started: TimeInterval? = nil,
                       service: FeedbackService? = nil, now: TimeInterval) {
        expire(now: now)
        guard let index = presses.lastIndex(where: { $0.key == key && (started == nil || $0.started == started) }),
              phase != .warning || presses[index].released == nil else { return }
        if let service, presses[index].lost.contains(service) { return }
        presses[index].phase = phase
        presses[index].service = service
    }

    /// The release no longer runs a long action. Results that were already reached stay.
    mutating func disarm() {
        for index in presses.indices where presses[index].phase == .warning { presses[index].neutralize() }
    }

    /// The connection ended, so its warnings and requests no longer hold, not even after a reconnection.
    /// A cancelled press stays cancelled. Countdowns do not change.
    mutating func drop(_ service: FeedbackService) {
        for index in presses.indices {
            presses[index].lost.insert(service)
            guard presses[index].service == service else { continue }
            switch presses[index].phase {
            case .warning, .stopRequested: presses[index].neutralize()
            case .pressed, .cancelled, .folderOpened: break
            }
        }
    }

    /// Keeps only the press that opened a new page.
    mutating func carry(_ key: Int, started: TimeInterval, as phase: NeighborFeedback.Phase, now: TimeInterval) {
        presses.removeAll { $0.key != key || $0.started != started }
        mark(phase, key: key, started: started, now: now)
    }

    mutating func expire(now: TimeInterval) {
        presses.removeAll { press in press.released.map { now >= $0 + Self.keyTail } ?? false }
        for index in presses.indices {
            if let released = presses[index].released, now >= released + Self.neighborTail {
                presses[index].neighbors = false
            }
        }
    }
}

/// Adds the clock and a single timer. The timer only expires by absolute time,
/// so even a late one cannot affect a newer press.
@MainActor
final class FeedbackLifecycle {
    private(set) var state = PressFeedback()
    /// Called only when the appearance changed.
    var onChange: (() -> Void)?
    private let clock: @MainActor () -> TimeInterval
    private let pause: @MainActor (TimeInterval) async throws -> Void
    private var timer: Task<Void, Never>?
    private var due: TimeInterval?
    /// The last known connections. Services without one are missing.
    private var connections: [FeedbackService: UInt64] = [:]

    init(clock: @escaping @MainActor () -> TimeInterval = { HIDReport.now },
         pause: @escaping @MainActor (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0))
         }) {
        self.clock = clock
        self.pause = pause
    }

    func clear() { update { state, _ in state.clear() } }
    func disarm() { update { state, _ in state.disarm() } }
    func press(_ keys: Set<Int>, at time: TimeInterval) { update { state, _ in state.press(keys, at: time) } }
    func observe(_ physical: Set<Int>, at time: TimeInterval) {
        update { state, now in state.observe(physical, at: min(time, now)) }
    }
    func mark(_ phase: NeighborFeedback.Phase, key: Int, started: TimeInterval? = nil,
              service: FeedbackService? = nil) {
        update { state, now in state.mark(phase, key: key, started: started, service: service, now: now) }
    }
    func carry(_ key: Int, started: TimeInterval, as phase: NeighborFeedback.Phase) {
        update { state, now in state.carry(key, started: started, as: phase, now: now) }
    }

    /// Reports the current connection, or nil without one. Repeating the same value has no effect.
    /// Losing or replacing a connection affects only the presses known at this point.
    func follow(_ service: FeedbackService, connection: UInt64?) {
        let previous = connections[service]
        guard previous != connection else { return }
        connections[service] = connection
        if previous != nil { update { state, _ in state.drop(service) } }
    }

    /// OBS reports nil whenever it drops its input, even long after a press was decided.
    /// Its `.stopRequested` names no press, so requests arrive through `onRequestSent` instead.
    func followOBS(_ value: NeighborFeedback?) {
        guard let value else { return disarm() }
        if value.phase == .warning || value.phase == .cancelled { mark(value.phase, key: value.key, service: .obs) }
    }

    private func update(_ change: (inout PressFeedback, TimeInterval) -> Void) {
        let previous = state.appearance
        let now = clock()
        change(&state, now)
        state.expire(now: now)
        schedule()
        if state.appearance != previous { onChange?() }
    }

    private func schedule() {
        let next = state.deadline
        guard next != due else { return }
        timer?.cancel()
        timer = nil
        due = next
        guard let next else { return }
        timer = Task { [weak self, clock, pause] in
            // A sleep can end slightly early on the HID clock.
            while clock() < next {
                do { try await pause(next - clock()) } catch { return }
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.due = nil
            self.update { _, _ in }
        }
    }
}
