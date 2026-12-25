import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Synthetic accounts, servers and values only. No profile, CLI, network, keychain or real console.

/// Never opens a connection. The test delivers the frames.
@MainActor private final class FakeSocket: HASocket {
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?
    private(set) var sent: [String] = []

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) { sent.append(text) }
    func cancel() {}
    func emit(_ frame: HAIncoming?) { callback?(frame) }
}

/// A coordinator with a real monitor and preferences, but a fake reader, console and Home Assistant.
@MainActor private final class Rig {
    var live: ConsoleSession = .unlocked
    var server: UUID? = UUID()
    var records: [QuotaTarget: HAQuotaRecord] = [:]
    var local: [MacQuotaAccount: MacQuotaSample] = [:]
    /// Whether Home Assistant takes requests.
    var accepts = true
    private(set) var reads: [MacQuotaAccount] = []
    private(set) var asks: [Set<QuotaTarget>] = []
    private(set) var changes = 0
    private var pauses = 0
    private var wake: AsyncStream<Void>.Continuation?

    let now = Date(timeIntervalSince1970: 1_798_210_000)
    let defaults: UserDefaults
    let home = HomeAssistant(makeSocket: { _ in FakeSocket() }, console: { .unlocked }, now: { 1_000 },
                             automaticTimer: false)

    lazy var mac: MacQuotaMonitor = self.makeMac()

    lazy var quota: QuotaCoordinator = {
        let feed = HAQuotaFeed(record: { self.records[$0] }, serverID: { self.server }, request: {
            self.asks.append($0)
            return self.accepts
        })
        let quota = QuotaCoordinator(home: home, mac: mac, defaults: defaults, feed: feed, session: { self.live },
                                     now: { self.now }, pause: { _ in try await self.pause() })
        quota.onChange = { self.changes += 1 }
        return quota
    }()

    init(defaults: UserDefaults) {
        self.defaults = defaults
        for account in MacQuotaAccount.allCases { local[account] = sample(account) }
        for target in [QuotaTarget.claudeMax, .claudePro, .codex] { records[target] = record() }
    }

    /// Not written as the initial value of `mac`, which may not mix main actor calls with `Task.sleep`.
    private func makeMac() -> MacQuotaMonitor {
        MacQuotaMonitor(
            session: { self.live }, uptime: { 1_000 },
            pause: { _ in try await Task.sleep(for: .seconds(3600)) },
            identity: { self.local[$0]?.identity },
            read: { account in
                self.reads.append(account)
                guard let sample = self.local[account] else { throw MacQuotaError.unavailable }
                return sample
            }
        )
    }

    // MARK: Values

    func sample(_ account: MacQuotaAccount, used: Double = 20, age: TimeInterval = 120,
                login: String = "synthetic-one") -> MacQuotaSample {
        MacQuotaSample(account: account, identity: macQuotaIdentity([login]), measuredAt: now.addingTimeInterval(-age),
                       windows: [MacQuotaWindow(minutes: 300, usedPercent: used,
                                                resetAt: now.addingTimeInterval(3 * 3600))])
    }

    func record(_ account: String = "a", used: Double = 30, age: TimeInterval = 60) -> HAQuotaRecord {
        let sample = HAQuotaSample(
            accountRef: String(repeating: account, count: 64), sampleID: UUID(),
            measuredAt: now.addingTimeInterval(-age),
            windows: [HAQuotaWindow(minutes: 300, usedPercent: used, resetAt: now.addingTimeInterval(3 * 3600))]
        )
        return HAQuotaRecord(revision: 1, sample: sample, lastAttempt: nil)
    }

    func used(_ target: QuotaTarget = .codex) -> Double? {
        quota.status(target).selected.sample?.windows.first?.usedPercent
    }

    func primary(_ target: QuotaTarget = .codex) -> String { quota.presentation(target, at: now).primary }

    // MARK: Steps

    func configure(_ accounts: Set<QuotaTarget>, _ session: ConsoleSession = .unlocked) {
        live = session
        quota.configure(accounts: accounts, session: session)
    }

    func push() { home.onQuotaChange?() }

    /// Waits until every started read has been handled.
    func settle() async {
        for account in MacQuotaAccount.allCases { await mac.settled(account) }
    }

    func refresh(_ target: QuotaTarget = .codex) async {
        quota.request(target, session: live)
        await settle()
    }

    /// Codex set to automatic, with both sides loaded and confirmed.
    func pair() async {
        quota.select(.automatic, for: .codex)
        configure([.codex])
        await settle()
        #expect(quota.confirm(.codex))
    }

    // MARK: Clock

    private func pause() async throws {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        wake = continuation
        pauses += 1
        for await _ in stream { break }
        try Task.checkCancellation()
    }

    /// Lets the coordinator's own timer fire once and waits until it has paused again.
    func tick() async throws {
        try await wait { self.wake != nil }
        let before = pauses
        wake?.yield()
        wake = nil
        try await wait { self.pauses > before }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct QuotaCoordinatorTests {
    private func using(_ check: @MainActor (Rig) async throws -> Void) async throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let rig = Rig(defaults: defaults)
        defer { rig.quota.stop() }
        try await check(rig)
    }

    // MARK: Sources

    @Test func macIsTheDefaultAndNeverAsksHomeAssistant() async throws {
        try await using { rig in
            rig.configure([.codex, .all])
            #expect(rig.changes == 1)
            await rig.settle()
            #expect(rig.changes == 2)
            #expect(rig.quota.source(.codex) == .mac && rig.quota.status(.codex).effective == .mac)
            #expect(rig.primary() == "5h 80%")
            #expect(rig.quota.request(.codex, session: .unlocked))
            await rig.settle()
            #expect(rig.reads == [.codex, .codex])
            #expect(rig.asks.isEmpty)
        }
    }

    @Test func homeAssistantNeverReadsTheMac() async throws {
        try await using { rig in
            #expect(rig.quota.select(.ha, for: .codex))
            rig.configure([.codex])
            #expect(rig.quota.request(.codex, session: .unlocked))
            #expect(rig.asks == [[.codex]])
            #expect(rig.primary() == "5h 70%")

            // The timer only looks at what is already there.
            for _ in 0..<6 {
                let changes = rig.changes
                try await rig.tick()
                #expect(rig.changes == changes + 1)
            }
            rig.records[.codex] = rig.record(used: 40, age: 0)
            rig.push()
            #expect(rig.primary() == "5h 60%")

            rig.accepts = false
            #expect(!rig.quota.request(.codex, session: .unlocked))
            await rig.settle()
            #expect(rig.reads.isEmpty)
            #expect(rig.asks.count == 2)
        }
    }

    @Test func choosingHomeAssistantCancelsAScheduledRead() async throws {
        try await using { rig in
            rig.configure([.codex])
            #expect(rig.quota.status(.codex).mac.loading)
            rig.quota.select(.ha, for: .codex)
            await rig.settle()
            #expect(rig.reads.isEmpty)
            #expect(rig.used() == 30)

            rig.quota.select(.mac, for: .codex)
            await rig.settle()
            #expect(rig.reads == [.codex])
            #expect(rig.used() == 20)
        }
    }

    @Test func removedAccountIsNoLongerRead() async throws {
        try await using { rig in
            rig.configure([.codex, .claudeMax])
            rig.configure([.claudeMax])
            await rig.settle()
            #expect(rig.reads == [.claudeMax])
        }
    }

    @Test func refreshOfAllFollowsEachSource() async throws {
        try await using { rig in
            rig.quota.select(.ha, for: .claudePro)
            rig.quota.select(.automatic, for: .codex)
            // Choosing a source reads nothing that no key shows.
            await rig.settle()
            #expect(rig.reads.isEmpty && rig.asks.isEmpty)

            let changes = rig.changes
            #expect(rig.quota.request(.all, session: .unlocked))
            #expect(rig.changes == changes + 1)
            await rig.settle()
            #expect(Set(rig.reads) == [.claudeMax, .codex] && rig.reads.count == 2)
            #expect(rig.asks == [[.claudePro, .codex]])
            #expect(rig.primary(.all) == "3개 계정")
        }
    }

    // MARK: Automatic

    @Test func automaticShowsNothingUntilConfirmed() async throws {
        try await using { rig in
            rig.quota.select(.automatic, for: .codex)
            rig.configure([.codex])
            await rig.settle()
            let status = rig.quota.status(.codex)
            #expect(status.canConfirm && !status.paired && status.effective == nil)
            #expect(rig.used() == nil && rig.primary() == "--")

            #expect(rig.quota.confirm(.codex))
            #expect(rig.quota.status(.codex).paired)
            #expect(rig.used() == 30 && rig.quota.status(.codex).effective == .ha)
        }
    }

    @Test func automaticUsesTheNewestWholeMeasurement() async throws {
        try await using { rig in
            await rig.pair()
            rig.local[.codex] = rig.sample(.codex, used: 50, age: 10)
            await rig.refresh()
            #expect(rig.asks == [[.codex]])
            #expect(rig.used() == 50 && rig.quota.status(.codex).effective == .mac)

            rig.records[.codex] = rig.record(used: 60, age: 5)
            rig.push()
            #expect(rig.used() == 60 && rig.quota.status(.codex).effective == .ha)

            // Home Assistant is only disconnected, so the verified Mac value may be used.
            rig.records = [:]
            rig.push()
            #expect(rig.used() == 50 && rig.quota.status(.codex).paired)
        }
    }

    @Test func changedAccountOrServerNeedsANewConfirmation() async throws {
        let changes: [@MainActor (Rig) -> Void] = [
            { $0.server = UUID() },
            { $0.records[.codex] = $0.record("b") },
            { $0.local[.codex] = $0.sample(.codex, login: "synthetic-two") }
        ]
        for change in changes {
            try await using { rig in
                await rig.pair()
                let (server, records, local) = (rig.server, rig.records, rig.local)
                change(rig)
                rig.push()
                await rig.refresh()
                #expect(!rig.quota.status(.codex).paired)
                #expect(rig.used() == nil && rig.quota.source(.codex) == .automatic)

                // Going back does not bring the confirmation back.
                (rig.server, rig.records, rig.local) = (server, records, local)
                rig.push()
                await rig.refresh()
                #expect(rig.used() == nil)
                #expect(rig.quota.confirm(.codex))
                #expect(rig.used() == 30)
            }
        }
    }

    @Test func confirmationIsVerifiedAgainAfterALaunch() async throws {
        try await using { rig in
            await rig.pair()
            for isSame in [true, false] {
                let next = Rig(defaults: rig.defaults)
                defer { next.quota.stop() }
                next.server = isSame ? rig.server : UUID()
                next.configure([.codex])
                await next.settle()
                #expect(next.quota.source(.codex) == .automatic)
                #expect(next.quota.status(.codex).paired == isSame)
                #expect(next.used() == (isSame ? 30 : nil))
            }
        }
    }

    @Test func unseenChangeCannotBeConfirmed() async throws {
        try await using { rig in
            rig.quota.select(.automatic, for: .codex)
            rig.configure([.codex])
            await rig.settle()
            rig.records[.codex] = rig.record("b")
            #expect(!rig.quota.confirm(.codex))
            // Now it has been reported.
            #expect(rig.quota.confirm(.codex))

            rig.quota.unlink(.codex)
            rig.server = UUID()
            #expect(!rig.quota.confirm(.codex))
            #expect(!rig.quota.status(.codex).paired)
        }
    }

    @Test func unlinkReturnsToTheMac() async throws {
        try await using { rig in
            await rig.pair()
            rig.quota.unlink(.codex)
            #expect(rig.quota.source(.codex) == .mac && !rig.quota.status(.codex).paired)
            #expect(rig.used() == 20)

            // Choosing automatic again needs a new confirmation.
            rig.quota.select(.automatic, for: .codex)
            #expect(rig.used() == nil)
        }
    }

    @Test func unlinkReadsOnlyAShownAccount() async throws {
        try await using { rig in
            for target in [QuotaTarget.codex, .claudePro] { rig.quota.select(.ha, for: target) }
            rig.configure([.codex])
            for target in [QuotaTarget.codex, .claudePro] { rig.quota.unlink(target) }
            await rig.settle()
            #expect(rig.reads == [.codex])
            #expect(rig.asks.isEmpty)
        }
    }

    // MARK: Settings

    @Test func compareReadsBothSidesOnce() async throws {
        try await using { rig in
            rig.quota.select(.ha, for: .codex)
            rig.configure([.codex])
            // Codex is set to Home Assistant, and no key shows Claude Pro.
            let cases: [(QuotaTarget, MacQuotaAccount)] = [(.codex, .codex), (.claudePro, .claudePro)]
            for (target, account) in cases {
                #expect(rig.quota.compare(target))
                await rig.settle()
                #expect(rig.reads.last == account && rig.asks.last == [target])
                let status = rig.quota.status(target)
                #expect(status.mac.sample != nil && status.ha.sample != nil && status.canConfirm)
            }
            #expect(rig.quota.status(.codex).effective == .ha && rig.used() == 30)

            rig.configure([.codex])
            rig.push()
            await rig.settle()
            #expect(rig.reads.count == 2 && rig.asks.count == 2)
        }
    }

    @Test(arguments: [ConsoleSession.locked, .unknown])
    func settingsNeedTheUnlockedConsole(state: ConsoleSession) async throws {
        try await using { rig in
            await rig.pair()
            // The configuration has not caught up yet.
            rig.live = state
            #expect(!rig.quota.select(.mac, for: .codex))
            #expect(!rig.quota.confirm(.codex))
            #expect(!rig.quota.compare(.codex))
            #expect(!rig.quota.request(.codex, session: .unlocked))
            rig.quota.unlink(.codex)

            rig.live = .unlocked
            rig.push()
            await rig.settle()
            #expect(rig.quota.source(.codex) == .automatic && rig.quota.status(.codex).paired)
            #expect(rig.reads == [.codex] && rig.asks.isEmpty)
        }
    }

    @Test func allIsNoAccountOfItsOwn() async throws {
        try await using { rig in
            #expect(!rig.quota.select(.ha, for: .all))
            #expect(!rig.quota.confirm(.all))
            #expect(rig.quota.source(.all) == .mac)
            #expect(rig.quota.status(.all).selected == QuotaReading())
        }
    }

    // MARK: Session

    @Test func lockedRequestStaysWithinTheShownAccounts() async throws {
        try await using { rig in
            rig.quota.select(.ha, for: .claudePro)
            rig.quota.select(.ha, for: .codex)
            // Configured for the unlocked screen, so nothing is permitted while locked.
            rig.live = .locked
            #expect(!rig.quota.request(.all, session: .locked))

            rig.configure([.claudeMax, .claudePro], .locked)
            await rig.settle()
            #expect(!rig.quota.request(.codex, session: .locked))
            #expect(!rig.quota.request(.all, session: .unlocked))
            #expect(rig.asks.isEmpty)
            #expect(rig.quota.request(.all, session: .locked))
            await rig.settle()
            #expect(rig.reads == [.claudeMax, .claudeMax])
            #expect(rig.asks == [[.claudePro]])

            #expect(rig.primary(.all) == "2개 계정")
            #expect(rig.quota.status(.codex).ha == QuotaReading())
            #expect(rig.primary(.codex) == "--")
        }
    }

    @Test func lockHidesOtherAccountsAtOnce() async throws {
        try await using { rig in
            for target in [QuotaTarget.codex, .claudePro] { rig.quota.select(.ha, for: target) }
            rig.configure([.codex, .claudePro])
            #expect(rig.used(.claudePro) == 30)

            // Until the new session is configured, a report must not show anything.
            rig.live = .locked
            rig.push()
            #expect(rig.used(.codex) == nil && rig.used(.claudePro) == nil)
            rig.configure([.codex], .locked)
            #expect(rig.used(.codex) == 30 && rig.used(.claudePro) == nil)

            rig.configure([.codex, .claudePro], .unknown)
            rig.push()
            #expect(rig.used(.codex) == nil)
            #expect(!rig.quota.request(.codex, session: .unknown))
            rig.configure([.codex, .claudePro])
            #expect(rig.used(.claudePro) == 30)
            #expect(rig.asks.isEmpty && rig.reads.isEmpty)
        }
    }

    @Test func repeatedConfigurationIsQuiet() async throws {
        try await using { rig in
            rig.quota.select(.ha, for: .codex)
            let changes = rig.changes
            rig.configure([.codex])
            #expect(rig.changes == changes + 1)
            for _ in 0..<3 { rig.configure([.codex]) }
            #expect(rig.changes == changes + 1)

            // A short lock without a new configuration.
            rig.live = .locked
            rig.push()
            #expect(rig.used() == nil)
            rig.configure([.codex])
            #expect(rig.used() == 30)
        }
    }

    @Test func stopDropsReadsAndValuesQuietly() async throws {
        try await using { rig in
            rig.quota.select(.ha, for: .codex)
            rig.configure([.codex, .claudeMax])
            let changes = rig.changes
            rig.quota.stop()
            await rig.settle()
            #expect(rig.changes == changes)
            #expect(rig.reads.isEmpty)
            #expect(rig.used() == nil)
            // Late reports do not bring anything back.
            rig.push()
            #expect(rig.used() == nil)

            rig.configure([.codex, .claudeMax])
            await rig.settle()
            #expect(rig.used() == 30 && rig.used(.claudeMax) == 20)
        }
    }

    @Test func ownerMayCallBack() async throws {
        try await using { rig in
            rig.quota.select(.ha, for: .codex)
            var seen: [Double?] = []
            rig.quota.onChange = {
                seen.append(rig.used())
                if seen.count == 1 { rig.quota.request(.codex, session: .unlocked) }
            }
            rig.configure([.codex])
            #expect(seen == [30, 30])
            #expect(rig.asks == [[.codex]])
        }
    }

    // MARK: Home Assistant

    @Test func followsTheRealClient() async throws {
        try await using { rig in
            let socket = FakeSocket()
            let home = HomeAssistant(makeSocket: { _ in socket }, console: { .unlocked }, now: { 1_000 },
                                     automaticTimer: false)
            let quota = QuotaCoordinator(home: home, mac: rig.mac, defaults: rig.defaults, session: { .unlocked },
                                         now: { rig.now })
            defer {
                quota.stop()
                home.disconnect()
            }
            @MainActor func used() -> Double? { quota.status(.codex).selected.sample?.windows.first?.usedPercent }

            quota.select(.ha, for: .codex)
            quota.configure(accounts: [.codex], session: .unlocked)
            #expect(used() == nil)
            #expect(!quota.request(.codex, session: .unlocked))

            home.connect(try HACredentials(address: "https://home.invalid", token: "synthetic"))
            socket.emit(.challenge)
            socket.emit(.authorized)
            socket.emit(.result(1, true))
            let sensor = try #require(HAQuotaRecord.entityID(for: .codex))
            socket.emit(.snapshot(2, [HAEntity(id: sensor, name: "Codex", state: "1", updated: rig.now,
                                               quota: rig.record())]))
            #expect(used() == 30)
            let sent = socket.sent.count
            #expect(quota.request(.codex, session: .unlocked))
            #expect(socket.sent.count == sent + 1)

            socket.emit(nil)
            #expect(used() == nil)
            #expect(rig.reads.isEmpty)
        }
    }
}
