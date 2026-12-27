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
    static let changes: AnyPublisher<Void, Never> = {
        let workspace = NSWorkspace.shared
        let wake = workspace.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
        return changes(in: workspace, applications: \.runningApplications)
            .merge(with: wake.map { _ in () })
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
        let paths = NSRunningApplication.runningApplications(withBundleIdentifier: rule.target.bundleID)
            .filter { !$0.isTerminated }.map { $0.bundleURL?.path }
        return color(rule, paths: paths)
    }

    static func color(_ rule: AppBackground, paths: [String?]) -> Int? {
        guard !rule.target.isWebApp else { return nil }
        if paths.isEmpty { return rule.stopped }
        // An unidentified process or another copy with this bundle ID cannot establish status.
        return paths.contains { $0 == rule.target.path || $0 == rule.target.resolvedPath } ? rule.running : nil
    }
}
