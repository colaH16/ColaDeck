import DeckCore
import Foundation

extension Entry {
    /// The live value this key may show. While locked it needs its own permission besides the key's.
    func shownDisplay(locked: Bool) -> KeyDisplay? {
        guard let display, !locked || (visible && display.showLocked) else { return nil }
        return display
    }
}

extension DeviceScreen {
    /// Whether a key may tell the state of the device behind this gesture, be it as a label, a color or a
    /// warning. While locked, the saved key has to permit it for the same action where a locked route
    /// leads, since the entries of the screen can be older than the board.
    func showsHomeStatus(of entry: Entry, at index: Int, longPress: Bool, board: Board) -> Bool {
        switch session {
        case .unlocked: return true
        case .unknown: return false
        case .locked:
            return entry.homeStatusAllowed(longPress: longPress) && stillShows(entry, at: index, board: board)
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

    /// How much the text of `label` matters.
    func labelPriority(_ id: String, server: UUID, preset: Bool = false) -> StatusPriority {
        guard ready, server == serverID, let row = entity(id) else { return .offline }
        guard preset || row.canTogglePower else {
            return ["", "unknown", "unavailable"].contains(row.state) ? .failed : .ordinary
        }
        switch label(id, server: server, preset: preset) {
        case "대기": return .progress
        case "불명", "불가": return .failed
        default: return .ordinary
        }
    }

    /// The device that an action controls. Nil for a sensor, which cannot be controlled.
    fileprivate func control(_ action: KeyAction?) -> ServiceSource? {
        let server: UUID, id: String, isPreset: Bool
        switch action {
        case .ha(let binding)? where binding.canTogglePower:
            (server, id, isPreset) = (binding.serverID, binding.entityID, false)
        case .preset(let preset)?:
            (server, id, isPreset) = (preset.serverID, preset.item.entityID, true)
        default:
            return nil
        }
        let text = String(label(id, server: server, preset: isPreset).prefix(48))
        let priority = labelPriority(id, server: server, preset: isPreset)
        return ServiceSource(display: nil, face: ServiceFace(text, priority: priority, look: .unchanged))
    }
}

/// Everything drawn on one key of the device. Hidden values never get in here, so neither
/// images, feedback nor caches can contain them.
struct DeviceFace: Hashable {
    /// What the key would show if it followed its action.
    struct Control: Hashable {
        let tile: Tile
        let state: String?
    }

    var tile: Tile
    var backgroundRGB: Int? = nil
    /// The state of the key's action, or the one chosen for the key.
    var state: String? = nil
    /// The live value. Drawn in place of the title if there is a state, too.
    var value: String? = nil
    /// No neighbor may show feedback, so the key has to carry it alone.
    var isolated = false
    /// Set only if the user chose what to show. Never drawn: it tells a change that matters to a press
    /// from one that is only shown.
    var control: Control? = nil
    /// The usage of the account shown here. Never set together with `state`, so warnings come first.
    var quota: QuotaPresentation? = nil
    /// How far the list started by this key is, such as "2/5". Only for show: no press depends on it.
    var progress: String? = nil

    /// What to draw. Progress takes the place of the state and of anything live, but not of the title.
    var drawnState: String? { progress ?? state }
    var drawnValue: String? { progress == nil ? value : nil }

    /// Exclude throttled values, but refresh an app background immediately on notification.
    fileprivate var withoutValue: DeviceFace {
        var face = self
        face.value = nil
        face.quota = nil
        return face
    }

    /// The part that a press depends on.
    fileprivate var input: DeviceFace {
        var face = withoutValue
        face.backgroundRGB = nil
        face.progress = nil
        guard let control else { return face }
        face.tile = control.tile
        face.state = control.state
        face.control = nil
        return face
    }
}

@MainActor extension DeviceFace {
    /// How the device would draw a key now, as far as Discord and OBS are concerned. Only reads the
    /// clients. Live values and Home Assistant warnings are not included.
    static func preview(_ entry: Entry, locked: Bool, discord: DiscordClient,
                        obs: OBSClient) -> (tile: Tile, state: String?) {
        let services = ServiceReader(discord: discord, obs: obs)
        guard entry.choosesService else {
            return services.automatic(entry, locked: locked) ?? (tile: entry.tile, state: nil)
        }
        return services.chosen(entry, shown: entry.shownService(locked: locked), locked: locked, on: entry.tile)
    }

    /// The whole face, including a state that was chosen independently of the action.
    init(_ entry: Entry, at index: Int, screen: DeviceScreen, board: Board, home: HomeAssistant,
         now: Date = Date(), services: ServiceReader) {
        let locked = screen.session != .unlocked
        self.init(entry, at: index, screen: screen, board: board, home: home, now: now, service: { _ in
            services.automatic(entry, locked: locked).map { ($0.tile, $0.state) }
        })
        guard entry.choosesService else {
            showQuota(at: index, screen: screen, board: board, now: now, services: services)
            return
        }

        let base: Tile
        switch entry.action ?? entry.longAction {
        case .ha?, .discord?, .obs?: base = entry.tile
        // At most a lock in place of the icon, because the key cannot be used now.
        case .preset?, .local?, .quota?, .multi?, .folder?, .previousPage?, .nextPage?, nil: base = tile
        }
        // Without permission, not even a warning about the device may show.
        let others = [false, true].compactMap { longPress in
            screen.showsHomeStatus(of: entry, at: index, longPress: longPress, board: board)
                ? home.control(longPress ? entry.longAction : entry.action) : nil
        }
        let plain = services.chosen(entry, shown: nil, locked: locked, on: base, others: others)
        // While locked, a change without permission to be shown must not even cause a repaint.
        control = locked ? Control(tile: plain.tile, state: plain.state) : Control(tile: tile, state: state)
        let shown = screen.service(at: index, board: board)
        let drawn = shown == nil ? plain
            : services.chosen(entry, shown: shown, locked: locked, on: base, others: others)
        tile = drawn.tile
        state = drawn.state
        showQuota(at: index, screen: screen, board: board, now: now, services: services)
    }

    /// Adds the progress of a running list to a finished face. A warning keeps the key to itself.
    mutating func show(progress: String, of entry: Entry, at index: Int, screen: DeviceScreen, board: Board,
                       home: HomeAssistant, now: Date = Date(), services: ServiceReader) {
        // A progress update queued before the session changed must not reveal a warning or a step.
        guard screen.session == .unlocked else { return }
        guard state != nil else {
            self.progress = progress
            return
        }
        let warns: Bool
        switch entry.choosesService ? nil : entry.action ?? entry.longAction {
        case .ha(let binding)?:
            warns = home.labelPriority(binding.entityID, server: binding.serverID) >= .offline
        case .preset(let preset)?:
            warns = home.labelPriority(preset.item.entityID, server: preset.serverID, preset: true) >= .offline
        default:
            // Without captions, only a status that must not be missed is left.
            var quiet = entry
            quiet.showStatus = false
            warns = DeviceFace(quiet, at: index, screen: screen, board: board, home: home, now: now,
                               services: services).state != nil
        }
        if !warns { self.progress = progress }
    }

    /// Call last: a warning keeps the key to itself, and without permission nothing is even read.
    private mutating func showQuota(at index: Int, screen: DeviceScreen, board: Board, now: Date,
                                    services: ServiceReader) {
        guard state == nil, let target = screen.quotaTarget(at: index, board: board) else { return }
        quota = services.quota(target, now)
    }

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
        let showsHome = screen.showsHomeStatus(of: entry, at: index, longPress: entry.action == nil, board: board)
        switch action {
        case .obs?, .discord?:
            if let action, let face = service(action) {
                tile = face.0
                state = face.1
            }
        case .ha(let binding)?:
            guard showsHome, !isHidden(binding.serverID, binding.entityID) else { break }
            let label = home.label(binding.entityID, server: binding.serverID)
            if binding.canTogglePower {
                tile.colorIndex = label == "켜짐" ? 1 : label == "꺼짐" ? 0 : 3
            }
            // A value takes the place of the label. The color still tells on from off.
            // `captionsStatus` is only about Discord and OBS: a sensor's label is its reading.
            if display == nil { state = String(label.prefix(48)) }
        case .preset(let preset)?:
            if screen.presetBinding(at: index, board: board) == nil {
                tile.symbol = "lock.fill"
                tile.colorIndex = 0
            }
            // The lock above is about running the preset, not about the state of its device.
            guard showsHome, !isHidden(preset.serverID, preset.item.entityID) else { break }
            let label = home.label(preset.item.entityID, server: preset.serverID, preset: true)
            state = label.isEmpty ? nil : label
        case .local?, .multi?:
            // Never runs while locked. A key whose value is hidden keeps the icon chosen to replace it.
            if screen.session != .unlocked, hidden == nil {
                tile.symbol = "lock.fill"
                tile.colorIndex = 0
            }
        case .quota(let binding)?:
            if screen.session != .unlocked, !binding.allowLocked, hidden == nil {
                tile.symbol = "lock.fill"
                tile.colorIndex = 0
            }
        case .folder?,.previousPage?, .nextPage?, nil:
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

/// How a redraw affects input. Only the action and its state matter to a press; a live value or a state
/// that the key merely shows does not.
struct RepaintPlan: Equatable {
    /// A change was put off during a press and is due now.
    let flush: Bool
    /// Nothing but live values can differ. They may wait a moment, unlike the state of a service.
    let valuesOnly: Bool
    /// Nothing that matters to a press differs.
    let displayOnly: Bool
    /// Keeps the input revision, so held keys and running actions are not affected.
    let keepsInput: Bool
    /// Put off until the key is released.
    let isDeferred: Bool

    init(from old: [DeviceFace?], to new: [DeviceFace?], onlyIfChanged: Bool, holding: Bool,
         deferred: Bool, screen: DeviceScreen) {
        flush = deferred && !holding
        let samePage = onlyIfChanged && !flush && old.count == new.count
        let changed = samePage ? new.indices.filter { old[$0]?.input != new[$0]?.input } : []
        displayOnly = samePage && changed.isEmpty
        valuesOnly = displayOnly && new.indices.allSatisfy { old[$0]?.withoutValue == new[$0]?.withoutValue }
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
