import AppKit
import Combine
import DeckCore

extension Entry {
    func shownAppBackground(locked: Bool) -> AppBackground? {
        guard let rule = appBackground, !locked || (visible && rule.showLocked) else { return nil }
        return rule
    }
}

extension DeviceScreen {
    func background(at index: Int, board: Board) -> AppBackground? {
        guard entries.indices.contains(index), let entry = entries[index],
              let rule = entry.shownAppBackground(locked: session != .unlocked),
              stillShows(entry, at: index, board: board) else { return nil }
        return rule
    }
}

/// Presentation only. Never use running-application observations to authorize a command.
@MainActor
enum AppRunState {
    private static let web = WebChecks()

    static let changes: AnyPublisher<Void, Never> = {
        let workspace = NSWorkspace.shared
        let wake = workspace.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
        let events = changes(in: workspace, applications: \.runningApplications)
            .merge(with: wake.map { _ in () }).share()
        // The list can change before the web app's bundle URL becomes available.
        // Re-read once after a burst, never feeding verification results back into the debounce.
        let settled = events.debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .filter { MainActor.assumeIsolated { web.invalidate() } }
        return events.merge(with: settled, web.updated)
            .receive(on: DispatchQueue.main).share().eraseToAnyPublisher()
    }()

    // The list also tracks menu-bar and background apps that do not send launch notifications.
    // Observe changes only. The first frame always reads the current state directly.
    static func changes<Workspace: NSObject, App>(
        in workspace: Workspace, applications: KeyPath<Workspace, [App]>
    ) -> AnyPublisher<Void, Never> {
        workspace.publisher(for: applications, options: [.new])
            .map { _ in () }.eraseToAnyPublisher()
    }

    static func color(_ rule: AppBackground) -> Int? {
        let target = rule.target
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID)
            .filter { !$0.isTerminated }
        if target.isWebApp {
            guard target.isValid else { return nil }
            let paths = apps.map { app -> String? in
                guard app.bundleIdentifier == target.bundleID, let url = app.bundleURL, url.isFileURL else { return nil }
                return url.path
            }
            guard web.verified(target, running: !paths.isEmpty) else { return nil }
            return color(rule, paths: paths)
        }
        return color(rule, paths: apps.map { $0.bundleURL?.path })
    }

    // Paths are observations for a single bundle identifier. Disk identity is checked separately.
    static func color(_ rule: AppBackground, paths: [String?]) -> Int? {
        if rule.target.isWebApp {
            guard rule.target.isValid, paths.count <= 1 else { return nil }
        }
        if paths.isEmpty { return rule.stopped }
        // An unidentified process or another copy with this bundle ID cannot establish status.
        return paths.contains { $0 == rule.target.path || $0 == rule.target.resolvedPath } ? rule.running : nil
    }

    /// Cache only the identity check, never a color or permission to display it.
    /// Each refresh asks the current screen and editor for their still-visible targets.
    @MainActor
    final class WebChecks {
        let updated = PassthroughSubject<Void, Never>()
        private let queue = DispatchQueue(label: "ColaDeck.webAppIdentity", qos: .utility)
        typealias Schedule = (@escaping @MainActor @Sendable () -> Void) -> Void
        private let schedule: Schedule
        private var refreshScheduled = false
        private let check: @Sendable (AppTarget) -> Bool
        private struct Result {
            let running: Bool
            let matches: Bool
            let generation: Int
            let checked: ContinuousClock.Instant
        }
        private var results: [AppTarget: Result] = [:]
        private var pending: Set<AppTarget> = []
        private var generation = 0

        init(check: @escaping @Sendable (AppTarget) -> Bool = { $0.matchesDisk() },
             schedule: @escaping Schedule = { refresh in
                 DispatchQueue.main.asyncAfter(deadline: .now() + 25) { refresh() }
             }) {
            self.check = check
            self.schedule = schedule
        }

        // Finder moves need not change the process list. Refresh before cached proof expires.
        // Only a new request from a visible key arms the next one-shot refresh.
        private func scheduleRefresh() {
            guard !refreshScheduled else { return }
            refreshScheduled = true
            schedule { [weak self] in
                guard let self else { return }
                self.refreshScheduled = false
                if self.invalidate() { self.updated.send() }
            }
        }

        func invalidate() -> Bool {
            guard !results.isEmpty || !pending.isEmpty else { return false }
            generation &+= 1
            return true
        }

        func verified(_ target: AppTarget, running: Bool) -> Bool {
            scheduleRefresh()
            // A different app launching must not blank an unchanged, recently verified key.
            // Discard that proof immediately if the observed state changes.
            if let result = results[target] {
                if result.running != running || result.checked.duration(to: .now) >= .seconds(30) {
                    results[target] = nil
                } else if result.generation == generation {
                    return result.matches
                }
            }
            let previous = results[target]?.matches == true
            // At most 15 device keys and 15 editor keys are visible together.
            guard pending.count < 64, pending.insert(target).inserted else { return previous }
            queue.async { [self, check, generation] in
                let matches = check(target)
                DispatchQueue.main.async { [self] in
                    pending.remove(target)
                    if generation == self.generation {
                        if results[target] == nil, results.count >= 64,
                           let oldest = results.min(by: { $0.value.checked < $1.value.checked }) {
                            results[oldest.key] = nil
                        }
                        results[target] = Result(running: running, matches: matches,
                                                 generation: generation, checked: .now)
                    }
                    updated.send()
                }
            }
            return previous
        }
    }
}
