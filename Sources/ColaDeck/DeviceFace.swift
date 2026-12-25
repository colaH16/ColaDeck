import DeckCore
import Foundation

extension Entry {
    /// The live value this key may show. While locked it needs its own permission besides the key's.
    func shownDisplay(locked: Bool) -> KeyDisplay? {
        guard let display, !locked || (visible && display.showLocked) else { return nil }
        return display
    }

    /// The action has a state that a live value must not cover, such as an open microphone.
    /// OBS shows no state while locked.
    func hasPriorityState(locked: Bool) -> Bool {
        switch action ?? longAction {
        case .discord?: return true
        case .obs(let output)?: return !locked && output != .launch
        default: return false
        }
    }
}

@MainActor extension HomeAssistant {
    /// Short text for the key: a value with its unit, or a status. Never the value of another server.
    func displayText(_ display: KeyDisplay) -> String { displayText(display, now: Date()) }

    func displayText(_ display: KeyDisplay, now: Date) -> String {
        let connected = ready && serverID == display.serverID
        return display.text(entity: connected ? entity(display.entityID) : nil, connected: connected, now: now)
    }
}

/// Everything drawn on one key of the device. Hidden values never get in here, so neither
/// images, feedback nor caches can contain them.
struct DeviceFace: Hashable {
    var tile: Tile
    /// The state of the key's action.
    var state: String? = nil
    /// The live value. Drawn in place of the title if there is a state, too.
    var value: String? = nil
    /// No neighbor may show feedback, so the key has to carry it alone.
    var isolated = false

    fileprivate var withoutValue: DeviceFace {
        var face = self
        face.value = nil
        return face
    }
}

@MainActor extension DeviceFace {
    /// Shows the state of the tap action, or of the long one on a key without a tap.
    /// `service` supplies the face of Discord and OBS actions.
    init(_ entry: Entry, at index: Int, screen: DeviceScreen, board: Board, home: HomeAssistant,
         now: Date = Date(), service: (KeyAction) -> (Tile, String?)?) {
        let display = screen.display(at: index, board: board)
        // An action on the same entity must not give away a value that is hidden while locked.
        let hidden = screen.session == .unlocked || display != nil ? nil : entry.display
        func isHidden(_ server: UUID, _ entity: String) -> Bool {
            hidden?.serverID == server && hidden?.entityID == entity
        }

        self.init(tile: entry.tile)
        let action = entry.action ?? entry.longAction
        switch action {
        case .obs?, .discord?:
            if let action, let face = service(action) {
                tile = face.0
                state = face.1
            }
        case .ha(let binding)?:
            guard !isHidden(binding.serverID, binding.entityID) else { break }
            let label = home.label(binding.entityID, server: binding.serverID)
            if binding.canTogglePower {
                tile.colorIndex = label == "켜짐" ? 1 : label == "꺼짐" ? 0 : 3
            }
            // A value takes the place of the label. The color still tells on from off.
            if display == nil { state = String(label.prefix(48)) }
        case .preset(let preset)?:
            if screen.presetBinding(at: index, board: board) == nil {
                tile.symbol = "lock.fill"
                tile.colorIndex = 0
            }
            guard !isHidden(preset.serverID, preset.item.entityID) else { break }
            let label = home.label(preset.item.entityID, server: preset.serverID, preset: true)
            state = label.isEmpty ? nil : label
        case .local?:
            // Never runs while locked. A key whose value is hidden keeps the icon chosen to replace it.
            if screen.session != .unlocked, hidden == nil {
                tile.symbol = "lock.fill"
                tile.colorIndex = 0
            }
        case .folder?, .previousPage?, .nextPage?, nil:
            if screen.isFolderBlocked(index, board: board) {
                tile.symbol = "lock.fill"
                tile.colorIndex = 0
            }
        }
        // A service that replaces the title is warning about something, which outranks the value.
        if let display, tile.title == entry.tile.title {
            value = String(home.displayText(display, now: now).prefix(48))
        }
    }
}

/// How a redraw affects input. Only the action and its state matter to a press; a live value does not.
struct RepaintPlan: Equatable {
    /// A change was put off during a press and is due now.
    let flush: Bool
    /// Nothing but live values can differ.
    let valuesOnly: Bool
    /// Keeps the input revision, so held keys and running actions are not affected.
    let keepsInput: Bool
    /// Put off until the key is released.
    let isDeferred: Bool

    init(from old: [DeviceFace?], to new: [DeviceFace?], onlyIfChanged: Bool, holding: Bool,
         deferred: Bool, screen: DeviceScreen) {
        flush = deferred && !holding
        let samePage = onlyIfChanged && !flush && old.count == new.count
        let changed = samePage ? new.indices.filter { old[$0]?.withoutValue != new[$0]?.withoutValue } : []
        valuesOnly = samePage && changed.isEmpty
        keepsInput = samePage && (holding || changed.isEmpty || screen.readOnlyChanges(changed))
        isDeferred = keepsInput && holding && (deferred || !changed.isEmpty)
    }
}

/// Decides when live values are drawn again: at most once per second while they change, and every few
/// seconds otherwise, because a value can expire without any event. Runs only while values are shown.
@MainActor
final class DisplayRefresh {
    static let interval: TimeInterval = 5
    static let spacing: TimeInterval = 1

    /// Compares the current values with those on screen. Never carries a value itself.
    var onTick: (() -> Void)?
    private let clock: @MainActor () -> TimeInterval
    private let pause: @MainActor (TimeInterval) async throws -> Void
    private var timer: Task<Void, Never>?
    private var due: TimeInterval?
    /// Nil while no values are shown.
    private var lastDrawn: TimeInterval?

    init(clock: @escaping @MainActor () -> TimeInterval = { HIDReport.now },
         pause: @escaping @MainActor (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0))
         }) {
        self.clock = clock
        self.pause = pause
    }

    var isRunning: Bool { lastDrawn != nil }

    /// Call after each redraw.
    func drawn(hasValues: Bool) {
        guard hasValues else { return stop() }
        lastDrawn = clock()
        schedule(at: clock() + Self.interval)
    }

    func stop() {
        timer?.cancel()
        timer = nil
        due = nil
        lastDrawn = nil
    }

    /// Whether changed values may be drawn now. If not, `onTick` follows as soon as they may.
    func admits() -> Bool {
        guard let lastDrawn, clock() < lastDrawn + Self.spacing else { return true }
        schedule(at: lastDrawn + Self.spacing)
        return false
    }

    /// Keeps an earlier tick.
    private func schedule(at time: TimeInterval) {
        if let due, due <= time { return }
        timer?.cancel()
        due = time
        timer = Task { [weak self, clock, pause] in
            while !Task.isCancelled, clock() < time {
                do { try await pause(time - clock()) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.timer = nil
            self.due = nil
            self.onTick?()
            if self.isRunning { self.schedule(at: clock() + Self.interval) }
        }
    }
}
