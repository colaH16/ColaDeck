import AppKit
import DeckCore
import Security

/// A launch key never contains an executable path or command.
enum DeckService: CaseIterable, Sendable {
    case discord, obs

    var id: String {
        switch self {
        case .discord: "com.hnc.DiscordPTB"
        case .obs: "com.obsproject.obs-studio"
        }
    }

    var title: String { self == .discord ? "Discord PTB" : "OBS" }

    func accepts(_ url: URL) -> Bool {
        let team = self == .discord ? "53Q6R32WPB" : "2MMRE5MTB8"
        return SignedApplication.accepts(url, identifier: id, team: team)
    }
}

enum SignedApplication {
    static func accepts(_ url: URL, identifier id: String, team: String) -> Bool {
        let check = "anchor apple generic and identifier \"\(id)\" and certificate leaf[subject.OU] = \"\(team)\""
        var code: SecStaticCode?
        var rule: SecRequirement?
        guard url.isFileURL, url.pathExtension == "app",
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(check as CFString, [], &rule) == errSecSuccess, let rule
        else { return false }
        return SecStaticCodeCheckValidity(code, [], rule) == errSecSuccess
    }
}

@MainActor
final class ServiceLauncher {
    private let running: (DeckService) -> Bool
    private let locate: (DeckService) -> URL?
    private let verify: @Sendable (DeckService, URL) -> Bool
    private let launch: (URL) async throws -> Void
    private let session: () -> ConsoleSession
    private var pending: [DeckService: Task<Void, Never>] = [:]
    var hasPendingAction: Bool { !pending.isEmpty }
    var notice: ((String) -> Void)?

    init(running: @escaping (DeckService) -> Bool = {
             !NSRunningApplication.runningApplications(withBundleIdentifier: $0.id).isEmpty
         },
         locate: @escaping (DeckService) -> URL? = {
             NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.id)
         },
         verify: @escaping @Sendable (DeckService, URL) -> Bool = { $0.accepts($1) },
         launch: @escaping (URL) async throws -> Void = { url in
             let config = NSWorkspace.OpenConfiguration()
             config.createsNewApplicationInstance = false
             _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
         },
         session: @escaping () -> ConsoleSession = ConsoleSession.current) {
        self.running = running
        self.locate = locate
        self.verify = verify
        self.launch = launch
        self.session = session
    }

    /// true consumes this down event even if verification or startup fails.
    func consume(_ entry: Entry, screen: ConsoleSession) -> Bool {
        entry.kind == .regular && consume(entry.action, screen: screen)
    }

    /// For keys with a long press, call this only with the action that was chosen.
    func consume(_ action: KeyAction?, screen: ConsoleSession) -> Bool {
        let app: DeckService
        let launchOnly: Bool
        switch action {
        case .obs(let value)?:
            app = .obs
            launchOnly = value == .launch
        case .discord?:
            app = .discord
            launchOnly = false
        default:
            return false
        }
        guard pending[app] == nil else { return true }
        if running(app) {
            guard app == .obs else { return false }
            guard screen == .unlocked, session() == .unlocked else { return true }
            if launchOnly { notice?("OBS 실행 중") }
            return launchOnly
        }
        guard screen == .unlocked, session() == .unlocked else { return true }
        guard let url = locate(app) else {
            notice?("\(app.title) 앱을 찾을 수 없습니다.")
            return true
        }
        notice?("\(app.title) 실행 준비 중")
        pending[app] = Task { [weak self, verify] in
            guard let self else { return }
            defer { pending[app] = nil }
            let valid = try? await DiscordRPC.background { verify(app, url) }
            guard !Task.isCancelled, session() == .unlocked else { return }
            guard valid == true else {
                notice?("\(app.title) 서명을 확인할 수 없습니다.")
                return
            }
            do {
                if !running(app) { try await launch(url) }
                if !Task.isCancelled { notice?("\(app.title) 실행 중") }
            } catch {
                if !Task.isCancelled { notice?("\(app.title) 실행 실패") }
            }
        }
        return true
    }

    func cancel() {
        for task in pending.values { task.cancel() }
    }
}
