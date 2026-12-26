import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-047: shortcuts from an action to its connection settings.
// Fake transports and stores only. No window, network, keychain, CLI or device.

@MainActor private final class Counter {
    var count = 0
}

@MainActor private final class DeadSocket: HASocket {
    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) {}
    func send(_ text: String) {}
    func cancel() {}
}

@MainActor private final class DeadWire: OBSWire {
    func open(port: UInt16, password: String) async throws { throw OBSFailure.offline }
    func send(_ request: OBSRequest, id: String) async throws {}
    func receive() async throws -> OBSMessage { throw OBSFailure.offline }
    func close() {}
}

private actor HomeStore: HACredentialStore {
    private(set) var reads = 0

    func read() throws -> HACredentials {
        reads += 1
        throw HASecretsError.notFound
    }

    func save(_ credentials: HACredentials) {}
    func remove() {}
}

private actor OBSStore: OBSCredentialStore {
    private(set) var reads = 0

    func read() throws -> OBSLogin {
        reads += 1
        throw OBSVaultError.notFound
    }

    func save(_ login: OBSLogin) {}
    func remove() {}
}

/// Real clients that count every attempt to reach something outside.
@MainActor private final class Rig {
    let attempts: Counter
    let homeStore = HomeStore()
    let obsStore = OBSStore()
    let home: HomeAssistant
    let discord: DiscordClient
    let obs: OBSClient
    let quota: QuotaCoordinator

    init(defaults: UserDefaults) {
        let attempts = Counter()
        self.attempts = attempts
        home = HomeAssistant(makeSocket: { _ in
            attempts.count += 1
            return DeadSocket()
        }, console: { .unlocked }, now: { 1_000 }, automaticTimer: false, vault: homeStore)
        discord = DiscordClient(session: { .unlocked }, open: {
            attempts.count += 1
            throw DiscordSocketError.closed
        }, load: { throw DiscordAuthError.storage }, renew: { $0 }, saveGrant: { _ in }, deleteGrant: {})
        obs = OBSClient(wireFactory: {
            attempts.count += 1
            return DeadWire()
        }, vault: obsStore, session: { .unlocked })
        let mac = MacQuotaMonitor(session: { .unlocked }, uptime: { 1_000 }, identity: { _ in
            attempts.count += 1
            return nil
        }, read: { _ in
            attempts.count += 1
            throw MacQuotaError.unavailable
        })
        quota = QuotaCoordinator(home: home, mac: mac, defaults: defaults, session: { .unlocked })
    }

    func link(_ service: ActionService) -> ActionConnectionLink {
        ActionConnectionLink(service: service, home: home, discord: discord, obs: obs, quota: quota)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ActionConnectionLinkTests {
    private static let linked: [ActionService] = [.ha, .discord, .obs, .quota]
    private static let unlinked: [ActionService] =
        [.unassigned, .standard, .folder, .previousPage, .nextPage, .multi] + LocalKind.allCases.map { .local($0) }

    private func using(_ check: @MainActor (Rig) async throws -> Void) async throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await check(Rig(defaults: defaults))
    }

    // AC-047
    @Test func eachServiceOpensItsOwnSettings() {
        #expect(ConnectionRoute(.ha) == .service(.home))
        #expect(ConnectionRoute(.discord) == .service(.discord))
        #expect(ConnectionRoute(.obs) == .service(.obs))
        #expect(ConnectionRoute(.quota) == .quota)
        #expect(Set(Self.linked.compactMap { ConnectionRoute($0)?.id }).count == Self.linked.count)
    }

    // AC-047
    @Test func actionsWithoutAConnectionOfferNoLink() {
        for service in Self.unlinked { #expect(ConnectionRoute(service) == nil, "\(service)") }
    }

    // AC-047
    @Test func settingsStartWithTheRequestedService() async throws {
        try await using { rig in
            for service in LinkedService.allCases {
                let settings = ConnectionSettings(home: rig.home, discord: rig.discord, obs: rig.obs,
                                                  selection: service)
                #expect(settings.selection == service)
            }
            // The settings menu still opens without a choice.
            #expect(ConnectionSettings(home: rig.home, discord: rig.discord, obs: rig.obs).selection == .home)
        }
    }

    // AC-047
    @Test func notesTellWhetherAnActionCanBeAssigned() throws {
        for service in LinkedService.allCases { #expect(service.assignmentNote(.connected) == nil) }

        let offline = try #require(LinkedService.home.assignmentNote(.off))
        #expect(offline.contains("먼저 연결하세요") && offline.contains("그대로"))
        let connecting = try #require(LinkedService.home.assignmentNote(.connecting))
        #expect(connecting.contains("연결 중") && connecting.contains("새 대상"))

        for service in [LinkedService.discord, .obs] {
            for state in [LinkState.off, .connecting] {
                let note = try #require(service.assignmentNote(state))
                #expect(note.contains("미리 할당할 수 있습니다"), "\(service) \(state)")
            }
        }
        // The microphone may be in an unknown state even though the connection is up.
        let warning = try #require(LinkedService.discord.assignmentNote(.attention))
        #expect(warning.contains("할당할 수 있습니다") && warning.contains("마이크 상태"))
    }

    // AC-047
    @Test func showingLinksReachesNothing() async throws {
        try await using { rig in
            for service in Self.linked + Self.unlinked { _ = rig.link(service).body }
            for service in LinkedService.allCases {
                _ = ConnectionSettings(home: rig.home, discord: rig.discord, obs: rig.obs, selection: service)
            }
            _ = QuotaSettings(quota: rig.quota, home: rig.home, console: { .unlocked })
            // Anything started by mistake would run in a task of its own.
            try await Task.sleep(for: .milliseconds(20))

            let homeReads = await rig.homeStore.reads, obsReads = await rig.obsStore.reads
            #expect(rig.attempts.count == 0 && homeReads == 0 && obsReads == 0)
            #expect(rig.home.generation == 0 && rig.home.linkState == .off)
            #expect(!rig.discord.active && rig.discord.linkState == .off)
            #expect(!rig.obs.active && rig.obs.linkState == .off)
        }
    }

    // AC-047
    @Test func showingLinksKeepsALiveConnection() async throws {
        try await using { rig in
            rig.home.connect(try HACredentials(address: "https://home.invalid", token: "synthetic-key"))
            defer { rig.home.disconnect() }
            let server = rig.home.serverID, generation = rig.home.generation
            #expect(rig.home.linkState == .connecting && rig.attempts.count == 1)
            for service in Self.linked { _ = rig.link(service).body }
            #expect(rig.home.serverID == server && rig.home.generation == generation && rig.attempts.count == 1)
        }
    }
}
