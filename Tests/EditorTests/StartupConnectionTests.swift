import DeckCore
import Foundation
import os
import ServiceManagement
import Testing
@testable import ColaDeck

// Real clients on fake transports, credential stores and login items, with isolated defaults.

private struct Refused: LocalizedError {
    var errorDescription: String? { "mock refusal" }
}

@MainActor
private final class FakeRegistry {
    var status = SMAppService.Status.notRegistered
    /// What macOS reports after a registration.
    var registered = SMAppService.Status.enabled
    var fails = false
    private(set) var updates: [Bool] = []

    func update(_ enable: Bool) throws {
        updates.append(enable)
        if registered == .requiresApproval && enable { status = registered }
        if fails { throw Refused() }
        status = enable ? registered : .notRegistered
    }

    func item() -> LoginItem {
        LoginItem(readStatus: { self.status }, update: { try await self.update($0) })
    }
}

private actor HomeStore: HACredentialStore {
    private(set) var login: HACredentials?
    private(set) var removals = 0
    private let denies: Bool

    init(_ login: HACredentials?, denies: Bool) {
        self.login = login
        self.denies = denies
    }

    func read() throws -> HACredentials {
        guard let login else { throw HASecretsError.notFound }
        return login
    }

    func save(_ credentials: HACredentials) { login = credentials }

    func remove() throws {
        removals += 1
        if denies { throw Refused() }
        login = nil
    }
}

private actor OBSStore: OBSCredentialStore {
    private(set) var login: OBSLogin?
    private(set) var removals = 0
    private(set) var saves = 0
    private var holdsRemoval: Bool
    private let denies: Bool

    init(_ login: OBSLogin?, denies: Bool = false, holdsRemoval: Bool = false) {
        self.login = login
        self.denies = denies
        self.holdsRemoval = holdsRemoval
    }

    func read() throws -> OBSLogin {
        guard let login else { throw OBSVaultError.notFound }
        return login
    }

    func save(_ login: OBSLogin) {
        saves += 1
        self.login = login
    }

    func remove() async throws {
        removals += 1
        while holdsRemoval { try await Task.sleep(for: .milliseconds(3)) }
        if denies { throw OBSVaultError.denied }
        login = nil
    }

    func finishRemoval() { holdsRemoval = false }
}

private final class DiscordStore: Sendable {
    private struct State: Sendable {
        var grant: DiscordGrant?
        var removals = 0
    }
    private let state: OSAllocatedUnfairLock<State>
    private let denies: Bool

    init(_ grant: DiscordGrant?, denies: Bool) {
        state = OSAllocatedUnfairLock(initialState: State(grant: grant))
        self.denies = denies
    }

    var hasLogin: Bool { state.withLock { $0.grant != nil } }
    var removals: Int { state.withLock { $0.removals } }

    func load() throws -> DiscordGrant {
        guard let grant = state.withLock({ $0.grant }) else { throw DiscordAuthError.storage }
        return grant
    }

    func save(_ grant: DiscordGrant) { state.withLock { $0.grant = grant } }

    func delete() throws {
        state.withLock { $0.removals += 1 }
        if denies { throw DiscordAuthError.storage }
        state.withLock { $0.grant = nil }
    }
}

@MainActor
private final class Deletion {
    var isDone = false
}

@MainActor
private final class SilentSocket: HASocket {
    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) {}
    func send(_ text: String) {}
    func cancel() {}
}

/// Accepts the login and then stays quiet until it is closed.
@MainActor
private final class IdleWire: OBSWire {
    var holdsOpen = false
    private(set) var opening = false
    private(set) var opened = false
    private var closed = false
    private var reader: CheckedContinuation<OBSMessage, any Error>?

    func open(port: UInt16, password: String) async throws {
        opening = true
        while holdsOpen && !closed { try await Task.sleep(for: .milliseconds(3)) }
        guard !closed else { throw OBSFailure.offline }
        opened = true
    }

    func send(_ request: OBSRequest, id: String) async throws {}

    func receive() async throws -> OBSMessage {
        guard !closed else { throw OBSFailure.offline }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }

    func close() {
        closed = true
        reader?.resume(throwing: OBSFailure.offline)
        reader = nil
    }
}

@MainActor
private final class Services {
    static let grant = DiscordGrant(appID: "12345678901234567", access: "synthetic", refresh: nil,
                                    expires: Date().addingTimeInterval(3600))
    static let obsLogin = OBSLogin(port: 4556, password: "mock-obs-login")

    let credentials: HACredentials
    let homeStore: HomeStore
    let obsStore: OBSStore
    let discordStore: DiscordStore
    let home: HomeAssistant
    let obs: OBSClient
    let discord: DiscordClient

    /// `missing` has no saved login. No service can delete its login if `denies` is set.
    init(missing: LinkedService? = nil, denies: Bool = false) throws {
        let credentials = try HACredentials(address: "https://home.invalid", token: "synthetic-key")
        let homeStore = HomeStore(missing == .home ? nil : credentials, denies: denies)
        let obsStore = OBSStore(missing == .obs ? nil : Services.obsLogin, denies: denies)
        let discordStore = DiscordStore(missing == .discord ? nil : Services.grant, denies: denies)
        self.credentials = credentials
        self.homeStore = homeStore
        self.obsStore = obsStore
        self.discordStore = discordStore
        home = HomeAssistant(makeSocket: { _ in SilentSocket() }, console: { .unlocked }, now: { 1_000 },
                             automaticTimer: false, vault: homeStore)
        obs = OBSClient(wireFactory: { IdleWire() }, vault: obsStore, session: { .unlocked },
                        retryDelay: .milliseconds(20))
        discord = DiscordClient(session: { .unlocked }, open: { throw DiscordSocketError.closed },
                                load: { try discordStore.load() }, renew: { $0 },
                                saveGrant: { discordStore.save($0) }, deleteGrant: { try discordStore.delete() })
    }

    func controls(_ service: LinkedService, _ defaults: UserDefaults) -> ServiceControls {
        switch service {
        case .home: ServiceControls(home: home, defaults: defaults)
        case .discord: ServiceControls(discord: discord, defaults: defaults)
        case .obs: ServiceControls(obs: obs, defaults: defaults)
        }
    }

    /// Connected or still trying, which is what a disconnect ends.
    func isLive(_ service: LinkedService) -> Bool {
        switch service {
        case .home: home.serverID != nil
        case .discord: discord.active
        case .obs: obs.active
        }
    }

    var live: Set<LinkedService> { Set(LinkedService.allCases.filter(isLive)) }
    var isVaultBusy: Bool { home.vaultBusy || discord.vaultBusy || obs.vaultBusy }

    func savedLogins() async -> Set<LinkedService> {
        var result = Set<LinkedService>()
        if await homeStore.login != nil { result.insert(.home) }
        if await obsStore.login != nil { result.insert(.obs) }
        if discordStore.hasLogin { result.insert(.discord) }
        return result
    }

    func removals() async -> Int {
        let homeRemovals = await homeStore.removals
        let obsRemovals = await obsStore.removals
        return homeRemovals + obsRemovals + discordStore.removals
    }

    func close() {
        home.disconnect()
        discord.disconnect()
        obs.disconnect()
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct StartupConnectionTests {
    private static let all = Set(LinkedService.allCases)
    private static let launchKeys = [StartupPolicy.usbKey, StartupPolicy.haKey, StartupPolicy.discordKey,
                                     StartupPolicy.obsKey]

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    private func using(_ check: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await check(defaults)
    }

    private func policy(_ defaults: UserDefaults, _ session: ConsoleSession = .unlocked,
                        elgato: Bool = false) -> StartupPolicy {
        StartupPolicy(defaults: defaults, session: session, elgatoRunning: elgato)
    }

    private func chosen(_ defaults: UserDefaults) -> [Bool] {
        Self.launchKeys.map { defaults.bool(forKey: $0) }
    }

    private func turnOnAll(_ defaults: UserDefaults) {
        for key in Self.launchKeys { defaults.set(true, forKey: key) }
    }

    /// Connects all services with their saved logins.
    private func connectAll(_ services: Services) async throws {
        await services.home.restore()
        services.discord.restore()
        services.obs.restore()
        // The keychain is read before the first attempt.
        try await waitUntil { services.live == Self.all && services.obs.status == "OBS 연결 중" }
        try await waitUntil { !services.isVaultBusy }
    }

    // MARK: Startup

    @Test func newInstallConnectsNothingAndKeepsTheOldKeys() async throws {
        try await using { defaults in
            #expect(chosen(defaults) == [false, false, false, false])
            let fresh = policy(defaults)
            #expect(fresh.usb == .skip && !fresh.restoreHA && !fresh.restoreDiscord && !fresh.restoreOBS)
            let registry = FakeRegistry()
            #expect(!registry.item().isRegistered && registry.updates.isEmpty)
            // Choices saved by earlier versions must survive.
            #expect(Self.launchKeys == ["connectUSBOnLaunch", "restoreHAOnLaunch", "restoreDiscordOnLaunch",
                                        "restoreOBSOnLaunch"])
            #expect(LinkedService.allCases.map(\.startupKey) == [StartupPolicy.haKey, StartupPolicy.discordKey,
                                                                 StartupPolicy.obsKey])
        }
    }

    @Test(arguments: 0..<32)
    func everyCombinationIsIndependent(_ bits: Int) async throws {
        try await using { defaults in
            let choices = (0..<4).map { bits & (1 << $0) != 0 }
            let atLogin = bits & 16 != 0
            for (key, isOn) in zip(Self.launchKeys, choices) { defaults.set(isOn, forKey: key) }
            let registry = FakeRegistry(), login = registry.item()

            // Registering or removing the login item changes no launch choice, and a launch by hand
            // follows the same choices.
            for enable in [atLogin, !atLogin, atLogin] {
                await login.set(enable)
                #expect(login.isRegistered == enable && registry.status == (enable ? .enabled : .notRegistered))
                #expect(chosen(defaults) == choices)
                let launch = policy(defaults)
                #expect(launch.usb == (choices[0] ? .connect : .skip))
                #expect([launch.restoreHA, launch.restoreDiscord, launch.restoreOBS] == Array(choices[1...]))
            }

            // Elgato only keeps the USB device away.
            let occupied = policy(defaults, elgato: true)
            #expect(occupied.usb == (choices[0] ? .occupied : .skip))
            #expect([occupied.restoreHA, occupied.restoreDiscord, occupied.restoreOBS] == Array(choices[1...]))

            // Only OBS may start while locked, because its client waits for the unlock.
            for session in [ConsoleSession.locked, .unknown] {
                let locked = policy(defaults, session)
                #expect(locked.usb == .skip && !locked.restoreHA && !locked.restoreDiscord)
                #expect(locked.restoreOBS == choices[3])
            }
        }
    }

    @Test(arguments: 0..<8)
    func launchRestoresExactlyTheChosenServices(_ bits: Int) async throws {
        try await using { defaults in
            let services = try Services()
            defer { services.close() }
            var expected = Set<LinkedService>()
            for (index, service) in LinkedService.allCases.enumerated() where bits & (1 << index) != 0 {
                defaults.set(true, forKey: service.startupKey)
                expected.insert(service)
            }
            policy(defaults).restoreServices(home: services.home, discord: services.discord, obs: services.obs)
            try await waitUntil { services.live == expected }
            try await Task.sleep(for: .milliseconds(20))
            #expect(services.live == expected)
        }
    }

    @Test(arguments: LinkedService.allCases)
    func failedRestoreLeavesTheOthersAlone(_ failing: LinkedService) async throws {
        try await using { defaults in
            turnOnAll(defaults)
            let services = try Services(missing: failing)
            defer { services.close() }
            policy(defaults).restoreServices(home: services.home, discord: services.discord, obs: services.obs)
            let others = Self.all.subtracting([failing])
            try await waitUntil {
                services.live == others && (failing != .home || !services.home.notice.isEmpty)
            }
            #expect(chosen(defaults) == [true, true, true, true])
        }
    }

    @Test func choicesNeverTouchLiveConnections() async throws {
        try await using { defaults in
            let services = try Services()
            defer { services.close() }
            try await connectAll(services)
            let generation = services.home.generation
            for isOn in [true, false] {
                for key in Self.launchKeys {
                    defaults.set(isOn, forKey: key)
                    #expect(services.live == Self.all && services.home.generation == generation)
                }
            }
            try await Task.sleep(for: .milliseconds(20))
            let removals = await services.removals()
            #expect(services.live == Self.all && removals == 0)
        }
    }

    // MARK: Login item

    @Test func failedLoginItemReportsAndKeepsItsState() async {
        let registry = FakeRegistry(), login = registry.item()
        registry.fails = true
        await login.set(true)
        #expect(!login.isRegistered && !login.isBusy && login.errorMessage?.contains("mock refusal") == true)
        await login.set(false) // Already off.
        #expect(registry.updates == [true])

        // macOS can report an error although the registration only waits for approval.
        registry.registered = .requiresApproval
        await login.set(true)
        #expect(login.isRegistered && login.status == .requiresApproval && login.errorMessage == nil)
        registry.status = .enabled
        login.refresh()
        #expect(login.status == .enabled && registry.updates == [true, true])
    }

    // MARK: Disconnecting

    @Test(arguments: LinkedService.allCases, [false, true])
    func disconnectKeepsTheLoginAndTheChoice(service: LinkedService, reconnects: Bool) async throws {
        try await using { defaults in
            turnOnAll(defaults)
            defaults.set(reconnects, forKey: service.startupKey)
            let before = chosen(defaults)
            let services = try Services()
            defer { services.close() }
            try await connectAll(services)
            let controls = services.controls(service, defaults)
            #expect(controls.notice == nil)
            controls.disconnect()
            try await waitUntil { !services.isLive(service) }
            #expect(services.live == Self.all.subtracting([service]) && chosen(defaults) == before)
            let saved = await services.savedLogins(), removals = await services.removals()
            #expect(saved == Self.all && removals == 0)

            let notice = try #require(controls.notice)
            #expect(notice.contains("다시 자동으로 연결합니다") == reconnects)
            #expect(notice.contains("자동으로 연결하지 않습니다") == !reconnects)
            controls.clearNotice()
            #expect(controls.notice == nil)
        }
    }

    // MARK: Deleting a login

    @Test(arguments: LinkedService.allCases)
    func cancelledDeletionChangesNothing(_ service: LinkedService) async throws {
        try await using { defaults in
            turnOnAll(defaults)
            let services = try Services()
            defer { services.close() }
            try await connectAll(services)
            let controls = services.controls(service, defaults)
            controls.requestDeletion()
            #expect(controls.isAskingToDelete && !services.isVaultBusy)
            controls.cancelDeletion()
            try await Task.sleep(for: .milliseconds(20))
            let saved = await services.savedLogins(), removals = await services.removals()
            #expect(!controls.isAskingToDelete && saved == Self.all && removals == 0)
            #expect(services.live == Self.all && chosen(defaults) == [true, true, true, true])
        }
    }

    @Test(arguments: LinkedService.allCases)
    func failedDeletionChangesNothing(_ service: LinkedService) async throws {
        try await using { defaults in
            turnOnAll(defaults)
            let services = try Services(denies: true)
            defer { services.close() }
            try await connectAll(services)
            let controls = services.controls(service, defaults)
            controls.requestDeletion()
            controls.confirmDeletion()
            #expect(services.isVaultBusy)
            try await waitUntil { !services.isVaultBusy }
            let saved = await services.savedLogins(), removals = await services.removals()
            #expect(saved == Self.all && removals == 1)
            #expect(services.live == Self.all && chosen(defaults) == [true, true, true, true])
        }
    }

    @Test(arguments: LinkedService.allCases)
    func deletionAffectsOnlyItsOwnService(_ service: LinkedService) async throws {
        try await using { defaults in
            turnOnAll(defaults)
            defaults.set("strong", forKey: FeedbackStrength.key)
            let services = try Services()
            defer { services.close() }
            try await connectAll(services)
            let controls = services.controls(service, defaults)
            controls.requestDeletion()
            controls.confirmDeletion()
            // Nothing is given up before the login is really gone.
            #expect(services.isLive(service) && defaults.bool(forKey: service.startupKey))
            try await waitUntil { !services.isVaultBusy && !services.isLive(service) }

            let expected = Self.launchKeys.map { $0 != service.startupKey }
            let saved = await services.savedLogins(), removals = await services.removals()
            #expect(saved == Self.all.subtracting([service]) && removals == 1)
            #expect(services.live == Self.all.subtracting([service]) && chosen(defaults) == expected)
            #expect(FeedbackStrength.load(from: defaults) == .strong)

            // A later login does not turn the automatic connection back on.
            switch service {
            case .home: services.home.connect(services.credentials)
            case .discord: services.discord.connect(appID: Services.grant.appID, save: true)
            case .obs:
                services.obs.connect(port: 4556, password: "mock-obs-login", remember: true)
                try await waitUntil { services.obs.vaultNotice == "키체인에 저장했습니다." }
            }
            #expect(services.live == Self.all && chosen(defaults) == expected)
        }
    }

    @Test func deletionWarnsAboutItsEffects() {
        for service in LinkedService.allCases {
            let text = service.deletionMessage
            for part in [service.title, "연결을 끊고", "자동 연결을 끕니다", "저절로 켜지지 않습니다", "키 배치와 다른 설정은 그대로"] {
                #expect(text.contains(part), "\(service): \(part)")
            }
        }
    }

    @Test func loginAcceptedDuringADeletionIsNotSaved() async throws {
        let store = OBSStore(Services.obsLogin, holdsRemoval: true), wire = IdleWire()
        wire.holdsOpen = true
        let client = OBSClient(wireFactory: { wire }, vault: store, session: { .unlocked })
        defer { client.disconnect() }
        client.connect(port: 4556, password: "mock-obs-login", remember: true)
        try await waitUntil { wire.opening }
        let deletion = Deletion()
        client.forget { deletion.isDone = true }
        wire.holdsOpen = false
        try await waitUntil { wire.opened }
        try await Task.sleep(for: .milliseconds(20))
        #expect(client.active && client.vaultBusy && !deletion.isDone)
        await store.finishRemoval()
        try await waitUntil { !client.vaultBusy }
        let saves = await store.saves, login = await store.login
        #expect(deletion.isDone && !client.active && saves == 0 && login == nil)
    }

    @Test func homeRetriesAtOnceWithTheLoginInMemory() throws {
        let services = try Services()
        services.home.retryNow()
        #expect(services.home.generation == 0 && !services.home.isWaitingToRetry)
        services.home.connect(services.credentials)
        services.home.systemWillSleep()
        #expect(services.home.isWaitingToRetry && services.home.linkState == .connecting)
        services.home.retryNow()
        #expect(!services.home.isWaitingToRetry && services.home.serverID == services.credentials.id)
        services.close()
        #expect(services.home.linkState == .off)
    }
}
