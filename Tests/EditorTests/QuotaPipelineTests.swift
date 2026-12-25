import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Frames as Home Assistant sends them, through the real parser, client, coordinator and presentation.
// Servers, accounts and measurements are synthetic. No network, CLI, profile, keychain or login session.

/// The wall clock of every test. It never moves.
private let base = Date(timeIntervalSince1970: 1_800_000_000)
private let macLogin = String(repeating: "b", count: 64), haAccount = String(repeating: "a", count: 64)

private func iso(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

/// One measurement, as either source can report it.
private struct Usage {
    let account: String
    let measuredAt: Date
    let windows: [(minutes: Int, used: Double)]
    private let id = UUID()

    init(_ account: String, minutesAgo: Double, _ windows: (minutes: Int, used: Double)...) {
        self.account = account
        measuredAt = base.addingTimeInterval(-minutesAgo * 60)
        self.windows = windows
    }

    private func reset(_ minutes: Int) -> Date { base.addingTimeInterval(Double(minutes) * 30) }

    func mac(_ target: MacQuotaAccount) -> MacQuotaSample {
        MacQuotaSample(account: target, identity: account, measuredAt: measuredAt, windows: windows.map {
            MacQuotaWindow(minutes: $0.minutes, usedPercent: $0.used, resetAt: reset($0.minutes))
        })
    }

    func row(_ target: QuotaTarget, revision: Int, schema: Int, failure: String?, updated: Date) throws -> [String: Any] {
        let isCodex = target == .codex
        let limits = windows.map { window -> [String: Any] in
            ["limit_kind": isCodex ? "codex" : window.minutes == 300 ? "session" : "weekly_all",
             "window_minutes": window.minutes, "used_percent": window.used, "reset_at": iso(reset(window.minutes))]
        }
        let sample: [String: Any] = [
            "source": isCodex ? "server.openclaw_codex" : "server.claude_observer", "account_ref": account,
            "sample_id": id.uuidString.lowercased(), "measured_at": iso(measuredAt),
            "time_basis": isCodex ? "sdk_first_received" : "observer_captured", "windows": limits
        ]
        let error: Any = failure.map { $0 as Any } ?? NSNull()
        let attempt: [String: Any] = ["attempted_at": iso(base), "error": error]
        let attributes: [String: Any] = ["friendly_name": "합성 사용량", "schema_version": schema, "revision": revision,
                                         "sample": sample, "last_attempt": attempt]
        return ["entity_id": try #require(HAQuotaRecord.entityID(for: target)), "state": String(revision),
                "attributes": attributes, "last_changed": iso(updated), "last_updated": iso(updated),
                "last_reported": iso(updated)]
    }
}

/// Answers like a server. Never opens a connection.
@MainActor private final class WireSocket: HASocket {
    private weak var server: Server?
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?

    init(_ server: Server) { self.server = server }

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) {
        self.callback = callback
        reply(["type": "auth_required"])
    }

    func send(_ text: String) {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        let id = json["id"] as? Int ?? 0
        switch json["type"] as? String {
        case "auth": reply(["type": "auth_ok"])
        case "ping": reply(["id": id, "type": "pong"])
        case "get_states": reply(["id": id, "type": "result", "success": true, "result": server?.states ?? []])
        default: reply(["id": id, "type": "result", "success": true, "result": NSNull()])
        }
    }

    func cancel() { callback = nil }
    func drop() { callback?(nil) }
    func emit(_ frame: [String: Any]) { if let incoming = parse(frame) { callback?(incoming) } }

    /// Later, like a real answer, so that the client has finished sending first.
    private func reply(_ frame: [String: Any]) {
        guard let incoming = parse(frame) else { return }
        Task { callback?(incoming) }
    }

    private func parse(_ frame: [String: Any]) -> HAIncoming? {
        do { return try HAIncoming.parse(JSONSerialization.data(withJSONObject: frame)) } catch {
            Issue.record("The parser refused a synthetic frame")
            return nil
        }
    }
}

@MainActor private final class Server {
    private var rows: [QuotaTarget: [String: Any]] = [:]
    private var sockets: [WireSocket] = []
    private var reports = 0

    var states: [[String: Any]] { Array(rows.values) }

    func open() -> any HASocket {
        let socket = WireSocket(self)
        sockets.append(socket)
        return socket
    }

    /// A `stray` report only travels as an event. A `late` one was also written before all others.
    func publish(_ target: QuotaTarget, _ usage: Usage, revision: Int, schema: Int = 1, failure: String? = nil,
                 stray: Bool = false, late: Bool = false) throws {
        reports += 1
        let updated = base.addingTimeInterval(late ? -7_200 : Double(reports) - 3_600)
        let row = try usage.row(target, revision: revision, schema: schema, failure: failure, updated: updated)
        if !stray { rows[target] = row }
        let data: [String: Any] = ["entity_id": row["entity_id"] ?? "", "old_state": NSNull(), "new_state": row]
        let event: [String: Any] = ["event_type": "state_changed", "data": data]
        sockets.last?.emit(["id": 1, "type": "event", "event": event])
    }

    func drop() { sockets.last?.drop() }
}

/// The console and the local accounts.
@MainActor private final class World {
    var session = ConsoleSession.unlocked
    var mac: [MacQuotaAccount: Usage] = [:]
    private(set) var reads: [MacQuotaAccount] = []

    func read(_ account: MacQuotaAccount) throws -> MacQuotaSample {
        reads.append(account)
        guard let usage = mac[account] else { throw MacQuotaError.notInstalled }
        return usage.mac(account)
    }
}

@MainActor private final class Rig {
    private struct App {
        let home: HomeAssistant
        let monitor: MacQuotaMonitor
        let quota: QuotaCoordinator
    }

    let world = World(), server = Server()
    let credentials: HACredentials
    private let suite = "ColaDeck.Tests." + UUID().uuidString
    private let defaults: UserDefaults
    private var app: App
    private var marks = 0

    var home: HomeAssistant { app.home }
    var quota: QuotaCoordinator { app.quota }

    init() throws {
        credentials = try HACredentials(address: "https://home.invalid", token: "synthetic")
        defaults = try #require(UserDefaults(suiteName: suite))
        app = Self.launch(world, server, defaults)
    }

    /// Timers pause until they are cancelled, so nothing refreshes by itself.
    private static func launch(_ world: World, _ server: Server, _ defaults: UserDefaults) -> App {
        let home = HomeAssistant(makeSocket: { _ in server.open() }, console: { world.session }, now: { 1_000 },
                                 automaticTimer: false)
        let monitor = MacQuotaMonitor(session: { world.session }, uptime: { 1_000 },
                                      pause: { _ in try await Task.sleep(for: .seconds(3_600)) },
                                      identity: { world.mac[$0]?.account }, read: { try world.read($0) })
        let quota = QuotaCoordinator(home: home, mac: monitor, defaults: defaults, session: { world.session },
                                     now: { base }, pause: { _ in try await Task.sleep(for: .seconds(3_600)) })
        return App(home: home, monitor: monitor, quota: quota)
    }

    func relaunch() {
        quota.stop()
        home.disconnect()
        app = Self.launch(world, server, defaults)
    }

    func close() {
        quota.stop()
        home.disconnect()
        defaults.removePersistentDomain(forName: suite)
    }

    func connect(_ other: HACredentials? = nil) async throws {
        home.connect(other ?? credentials)
        try await until("connection") { self.home.ready }
    }

    func show(_ target: QuotaTarget = .claudeMax) -> QuotaPresentation { quota.presentation(target, at: base) }
    var status: QuotaStatus { quota.status(.claudeMax) }

    /// Compares both sources of one account and confirms them, as the user would. Codex stays on the server only.
    func pair() async throws {
        try await connect()
        quota.configure(accounts: [], session: .unlocked)
        #expect(quota.source(.claudeMax) == .mac)
        quota.select(.ha, for: .codex)
        quota.select(.automatic, for: .claudeMax)
        quota.configure(accounts: [.claudeMax, .codex], session: .unlocked)
        quota.compare(.claudeMax)
        try await until("comparison") { self.status.canConfirm }
        #expect(status.effective == nil && !status.paired && show().primary == "--")
        #expect(quota.confirm(.claudeMax))
        try await until("confirmation") { self.status.paired && self.status.effective != nil }
    }

    /// Returns once everything published before has passed the coordinator, too.
    func settle() async throws {
        marks += 1
        let mark = marks
        try server.publish(.codex, Usage(haAccount, minutesAgo: 0, (300, Double(mark))), revision: mark)
        try await until("marker") { self.show(.codex).primary == "5h \(100 - mark)%" }
    }

    /// Waits for local reads that should not have been started, too.
    func localReads() async -> [MacQuotaAccount] {
        for account in MacQuotaAccount.allCases { await app.monitor.settled(account) }
        return world.reads
    }

    func until(_ step: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out: \(step)")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Everything saved, including the contents of encoded values.
    var stored: String {
        func text(_ value: Any) -> String {
            if let data = value as? Data { return String(decoding: data, as: UTF8.self) }
            if let row = value as? [String: Any] { return row.map { $0.key + " " + text($0.value) }.joined(separator: " ") }
            if let list = value as? [Any] { return list.map(text).joined(separator: " ") }
            return "\(value)"
        }
        return text(defaults.persistentDomain(forName: suite) ?? [:]).lowercased()
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct QuotaPipelineTests {
    enum Change: CaseIterable { case serverAccount, localLogin, server }

    /// The server has the newer sample, but only the weekly window.
    private func makeRig(revision: Int = 1) throws -> Rig {
        let rig = try Rig()
        rig.world.mac[.claudeMax] = Usage(macLogin, minutesAgo: 5, (300, 20), (10_080, 40))
        try rig.server.publish(.claudeMax, Usage(haAccount, minutesAgo: 1, (10_080, 30)), revision: revision)
        return rig
    }

    @Test func theNewestSampleIsShownWhole() async throws {
        let rig = try makeRig()
        defer { rig.close() }
        try await rig.pair()
        #expect(rig.status.effective == .ha && rig.status.selected.sample?.windows.map(\.minutes) == [10_080])
        let weekly = rig.show()
        #expect(weekly.primary == "주 70%" && weekly.secondary == nil)
        #expect(weekly.detail.contains("Home Assistant") && !weekly.detail.contains("5시간 한도"))
        let tile = Tile(title: "사용량", symbol: "gauge", colorIndex: 5)
        #expect(KeyRenderer.jpeg(tile, pressed: false, quota: weekly) != nil)

        rig.world.mac[.claudeMax] = Usage(macLogin, minutesAgo: 0.5, (300, 10), (10_080, 50))
        #expect(rig.quota.request(.claudeMax, session: .unlocked))
        try await rig.until("newer local sample") { rig.status.effective == .mac }
        #expect(rig.show().primary == "5h 90%" && rig.show().secondary == "주50% 3일")

        // A later report and a later attempt do not make the same measurement newer.
        try rig.server.publish(.claudeMax, Usage(haAccount, minutesAgo: 1, (10_080, 30)), revision: 2, failure: "timeout")
        try await rig.settle()
        #expect(rig.home.quotaRecord(for: .claudeMax)?.revision == 2)
        #expect(rig.status.effective == .mac && rig.show().primary == "5h 90%")
    }

    @Test func staleReportsNeverRollBack() async throws {
        let rig = try makeRig(revision: 5)
        defer { rig.close() }
        try await rig.pair()
        let newer = Usage(haAccount, minutesAgo: 0, (10_080, 5)), older = Usage(haAccount, minutesAgo: 3, (10_080, 5))
        try rig.server.publish(.claudeMax, older, revision: 4, stray: true, late: true)
        try rig.server.publish(.claudeMax, newer, revision: 4, stray: true) // Only its revision gives it away.
        try rig.server.publish(.claudeMax, older, revision: 6, stray: true) // Only its measurement does.
        try await rig.settle()
        #expect(rig.home.quotaRecord(for: .claudeMax)?.revision == 5)
        #expect(rig.status.effective == .ha && rig.status.paired && rig.show().primary == "주 70%")

        try rig.server.publish(.claudeMax, Usage(haAccount, minutesAgo: 0.5, (10_080, 35)), revision: 7)
        try await rig.settle()
        #expect(rig.show().primary == "주 65%")
    }

    @Test func serverOnlyAccountsNeverTouchTheMac() async throws {
        let rig = try makeRig()
        defer { rig.close() }
        // An unknown version is ignored without affecting the other rows of the same answer.
        try rig.server.publish(.claudePro, Usage(haAccount, minutesAgo: 1, (300, 1)), revision: 1, schema: 2)
        try await rig.connect()
        let accounts: Set<QuotaTarget> = [.claudeMax, .claudePro, .codex]
        rig.quota.configure(accounts: [], session: .unlocked)
        for target in accounts { rig.quota.select(.ha, for: target) }
        rig.quota.configure(accounts: accounts, session: .unlocked)
        rig.quota.request(.all, session: .unlocked)
        try await rig.settle()
        #expect(rig.show().primary == "주 70%" && rig.show(.claudePro).primary == "--")

        rig.world.session = .locked
        rig.quota.configure(accounts: [.claudeMax], session: .locked)
        #expect(!rig.quota.request(.codex, session: .locked) && !rig.quota.compare(.claudeMax))
        #expect(rig.show().primary == "주 70%" && rig.show(.codex).primary == "--")
        #expect(await rig.localReads().isEmpty)
    }

    @Test(arguments: Change.allCases) func aChangedAccountNeedsANewConfirmation(change: Change) async throws {
        let rig = try makeRig()
        defer { rig.close() }
        try await rig.pair()
        switch change {
        case .serverAccount:
            let other = String(repeating: "c", count: 64)
            try rig.server.publish(.claudeMax, Usage(other, minutesAgo: 1, (10_080, 30)), revision: 2)
        case .localLogin:
            rig.world.mac[.claudeMax] = Usage(String(repeating: "d", count: 64), minutesAgo: 0.75, (300, 20))
            rig.quota.request(.claudeMax, session: .unlocked)
        case .server:
            try await rig.connect(try HACredentials(address: "https://second.invalid", token: "synthetic-b"))
        }
        try await rig.until("mismatch") { !rig.status.paired }
        #expect(rig.status.effective == nil && rig.status.message != nil && rig.show().primary == "--")
        #expect(!rig.show().detail.contains("%") && rig.quota.source(.claudeMax) == .automatic)

        // Going back to the confirmed accounts does not bring the confirmation back.
        rig.world.mac[.claudeMax] = Usage(macLogin, minutesAgo: 0.75, (300, 25))
        try rig.server.publish(.claudeMax, Usage(haAccount, minutesAgo: 0.5, (10_080, 35)), revision: 3)
        if change == .server { try await rig.connect() }
        rig.quota.compare(.claudeMax)
        try await rig.until("original accounts") {
            rig.status.canConfirm && rig.status.mac.sample?.windows.first?.usedPercent == 25
                && rig.status.ha.sample?.windows.first?.usedPercent == 35
        }
        #expect(!rig.status.paired && rig.status.effective == nil && rig.show().primary == "--")
        #expect(rig.quota.confirm(.claudeMax))
        #expect(rig.status.effective == .ha && rig.show().primary == "주 65%")
    }

    @Test func aConfirmationOutlivesAnOutageAndARelaunch() async throws {
        let rig = try makeRig()
        defer { rig.close() }
        try await rig.pair()
        rig.server.drop()
        try await rig.until("local fallback") { rig.status.effective == .mac }
        #expect(rig.status.paired && rig.show().primary == "5h 80%")
        rig.home.retryNow()
        try await rig.until("reconnection") { rig.status.effective == .ha }

        let stored = rig.stored
        #expect(!stored.isEmpty)
        for secret in [macLogin, haAccount, rig.credentials.id.uuidString.lowercased(), "synthetic", "percent"] {
            #expect(!stored.contains(secret))
        }

        rig.relaunch()
        #expect(rig.quota.source(.claudeMax) == .automatic)
        rig.quota.configure(accounts: [.claudeMax], session: .unlocked)
        // The confirmed local account is shown without waiting for the server.
        try await rig.until("local sample") { rig.status.mac.sample != nil }
        #expect(rig.status.paired && rig.status.effective == .mac && rig.show().primary == "5h 80%")
        try await rig.connect()
        try await rig.until("restored pair") { rig.status.effective == .ha }
        #expect(rig.show().primary == "주 70%")
    }
}
