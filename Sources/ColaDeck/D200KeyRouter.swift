import DeckCore
import Foundation

/// The deck that a press, a list or an OBS command belongs to.
enum DeckSource: Hashable {
    case mk2
    /// Zero for the first D200, one for the second.
    case d200(Int)

    /// Devices of one model show the same page and act as one.
    func isSameModel(as other: DeckSource) -> Bool { (self == .mk2) == (other == .mk2) }
}

/// Decides what the keys of one D200 in normal use do, by the rules that apply to an MK.2. It needs no MK.2, and
/// nothing it cancels belongs to another deck. The transport has checked that the frame on the device is current.
@MainActor
final class D200KeyRouter {
    /// What the keys mean right now.
    struct Scene {
        let screen: DeviceScreen
        let board: Board
        /// Changes whenever a key may mean something else.
        let token: Int
    }

    struct Report: Equatable {
        let down: Set<Int>
        /// The keys whose key-down counted on this page.
        let held: Set<Int>
        /// All keys that are down.
        let physical: Set<Int>
        let wasClear: Bool
        let time: TimeInterval
    }

    /// Everything that a press can reach. Tests replace all of it.
    struct Host {
        /// Nil unless the device may act right now, in the session that it shows.
        var scene: @MainActor () -> Scene?
        /// Answers whether the press of this key at this time is still held.
        var confirm: @MainActor (Int, TimeInterval, @escaping @MainActor (Bool) -> Void) -> Void
        /// Stops the running list if this key started it.
        var stopList: @MainActor (Int) -> Bool
        var shortcuts: @MainActor (Report, Scene) -> HAKeys.Shortcuts
        var lists: @MainActor (Report, Scene) -> HAKeys.Multis
        /// Whether Discord or OBS still works on a press of this device.
        var isBusy: @MainActor () -> Bool
        /// Starts the app of a service that does not run. True if that is all the press may do.
        var launch: @MainActor (Entry, ConsoleSession) -> Bool
        /// Passes the report on to Discord and OBS, which decide their own keys.
        var services: @MainActor (Report, Scene) -> Void
        var outputs: @MainActor (TimeInterval, ConsoleSession) -> OBSKeys.Targets
        var homeGeneration: @MainActor () -> UInt64
        var navigate: @MainActor (DeviceScreen) -> Void
        var run: @MainActor (HAKeys.Press, _ longPress: Bool, TimeInterval) -> Void
        /// Ends what depends on a key-up that will not come, or everything if the device may not act anymore.
        var interrupt: @MainActor () -> Void
        /// Ends everything that the device has started or may still start.
        var cancel: @MainActor () -> Void
        /// A press with a long action was decided, so a frame put off for it is due.
        var settled: @MainActor () -> Void
        var now: @MainActor () -> TimeInterval = { HIDReport.now }
        var pause: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    }

    private let host: Host
    private var keys = HAKeys()
    private var timer: Task<Void, Never>?
    /// The page that `held` and the press belong to.
    private var token: Int?
    /// The keys whose key-down counted on this page.
    private(set) var held = Set<Int>()
    /// Whether a key with a long action waits for its decision.
    var isTiming: Bool { keys.press != nil }

    init(host: Host) { self.host = host }

    func receive(_ key: Int, down: Bool, held physical: Set<Int>, at time: TimeInterval) {
        // The last position of a profile has no key on this deck.
        guard (0..<D200Page.keyCount).contains(key) else { return }
        guard let scene = host.scene() else { return interrupt() }
        if let token, token != scene.token { interrupt() }
        token = scene.token

        guard down || held.contains(key) else { return }
        // A repeated key-down without a release is not a new press.
        let isNew = down && held.insert(key).inserted
        held.formIntersection(physical)
        let report = Report(down: down ? [key] : [], held: held, physical: physical,
                            wasClear: down && physical == [key], time: time)
        // Pressing the key of a running list again stops it.
        let stopped = down && host.stopList(key)
        guard host.now() - time < 0.5 else { return cancel() }

        let timed = keys.press != nil
        var outputs = OBSKeys.Targets()
        var recipients = HAKeys.Shortcuts()
        var lists = HAKeys.Multis()
        if !timed {
            // First, so that as little as possible can change after the key-down.
            recipients = host.shortcuts(report, scene)
            if !stopped { lists = host.lists(report, scene) }
            // Nothing may start until a key with a long press has been decided. Only a new key-down without any
            // other key starts an app. On the last release, all sets of the report are empty and thus equal, too.
            if isNew, !stopped, report.wasClear, report.held == [key], !host.isBusy(),
               (0..<0.5).contains(host.now() - time),
               scene.screen.entries.indices.contains(key), let entry = scene.screen.entries[key],
               entry.longAction == nil, host.launch(entry, scene.screen.session) { return }
            host.services(report, scene)
            var next = scene.screen
            if next.press(report.down, physical: physical, board: scene.board) { return host.navigate(next) }
            guard !stopped else { return }
            outputs = host.outputs(time, scene.screen.session)
        }
        let outcome = keys.input(down: report.down, held: report.held, physical: physical,
                                 entries: scene.screen.entries, commonTiming: scene.board.usesCommonTiming,
                                 settings: scene.board.timing, generation: host.homeGeneration(), outputs: outputs,
                                 shortcuts: recipients, multis: lists, now: time)
        if !timed, let press = keys.press { startTimer(press) }
        follow(outcome, time: time)
        if timed, keys.press == nil { host.settled() }
    }

    /// The device got a new frame or page, so no key-up will follow. What has already been decided goes on,
    /// such as a list that shows its progress on the new frame.
    func interrupt() {
        drop()
        host.interrupt()
    }

    /// The session, the profile or the connection has changed.
    func cancel() {
        drop()
        host.cancel()
    }

    private func drop() {
        timer?.cancel()
        timer = nil
        keys.cancel()
        held = []
        token = nil
    }

    private func follow(_ outcome: HAKeys.Outcome, time: TimeInterval) {
        guard case .run(let press, let longPress) = outcome else { return }
        host.run(press, longPress, time)
    }

    private func startTimer(_ press: HAKeys.Press) {
        timer?.cancel()
        timer = Task { [weak self, host] in
            for delay in press.timing.steps {
                let due = press.started + delay
                // A sleep can end slightly early on the HID clock.
                while host.now() < due {
                    do { try await host.pause(due - host.now()) } catch { return }
                }
                guard !Task.isCancelled, let self, self.keys.press == press else { return }
                let now = host.now()
                if press.timing.actsWhileHeld {
                    guard now - due < PressTiming.maxTimerDelay else { return }
                    // Without a confirmation the press stays, and its release decides.
                    host.confirm(press.key, press.started) { [weak self] isHeld in
                        if isHeld { self?.runHeld(press, due: due) }
                    }
                    return
                }
                // With cancellation, a timer only gives the press up. It never runs anything.
                self.follow(self.keys.elapsed(now: now), time: now)
                if self.keys.press == nil { host.settled() }
            }
        }
    }

    private func runHeld(_ press: HAKeys.Press, due: TimeInterval) {
        let now = host.now()
        // An input delivered before the confirmation may have decided or ended this press.
        guard keys.press == press, now - due < PressTiming.maxTimerDelay else { return }
        guard let scene = host.scene(), scene.token == token else { return interrupt() }
        follow(keys.elapsed(now: now), time: now)
        host.settled()
    }
}
