import Combine
import DeckCore
import Foundation

/// Keeps the usage of the local accounts current. Accounts load independently, one read at a time each.
/// A read only starts, and its result only counts, while the live console matches the configured session.
@MainActor
final class MacQuotaMonitor: ObservableObject {
    static let interval: TimeInterval = 5 * 60
    static let redraw: TimeInterval = 60

    private struct Record {
        var sample: MacQuotaSample?
        var error: MacQuotaError?
        /// When the last read started. Nil if there was none or it was cancelled, so the next one is due.
        var attempted: TimeInterval?
        /// The read whose result counts. Nil once it finished or was cancelled.
        var load: UInt64?
        /// The latest read, even if cancelled. The next one waits for it to end.
        var task: Task<Void, Never>?
    }

    /// Republishes for SwiftUI, because the text also changes with the clock alone.
    @Published private var revision: UInt64 = 0
    /// Called after a value or status changed, and every minute while there is something to show.
    var onChange: (() -> Void)?

    private let liveSession: @MainActor () -> ConsoleSession
    private let uptime: @MainActor () -> TimeInterval
    private let pause: @MainActor (TimeInterval) async throws -> Void
    private let identity: @MainActor (MacQuotaAccount) async -> String?
    private let read: @MainActor (MacQuotaAccount) async throws -> MacQuotaSample
    private var session: ConsoleSession = .unknown
    /// Refreshed automatically. While locked, also the only accounts that may be read or shown.
    private var automatic: Set<MacQuotaAccount> = []
    private var records: [MacQuotaAccount: Record] = [:]
    private var lastLoad: UInt64 = 0
    private var timer: Task<Void, Never>?

    /// `uptime` must keep counting during system sleep and ignore changes to the wall clock.
    /// `identity` returns the identity of the current Claude login, or nil if it is not certain.
    init(session: @escaping @MainActor () -> ConsoleSession = { ConsoleSession.current() },
         uptime: @escaping @MainActor () -> TimeInterval = { MacQuotaMonitor.continuousTime() },
         pause: @escaping @MainActor (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0))
         },
         identity: @escaping @MainActor (MacQuotaAccount) async -> String? = {
             await MacQuotaMonitor.localIdentity($0)
         },
         read: @escaping @MainActor (MacQuotaAccount) async throws -> MacQuotaSample = {
             try await MacQuotaMonitor.readLocal($0)
         }) {
        liveSession = session
        self.uptime = uptime
        self.pause = pause
        self.identity = identity
        self.read = read
    }

    /// Sets the accounts of the saved displays that this session may show. Repeating the same values
    /// has no effect. `.all` is not a display and is ignored.
    func configure(accounts: Set<QuotaTarget>, session: ConsoleSession) {
        let saved = session == .unknown ? [] : accounts.subtracting([.all]).flatMap(\.readerAccounts)
        apply(Set(saved), session: session)
    }

    /// Ends all reads and timers without calling `onChange`, so the owner cannot restart it by accident.
    func stop() {
        automatic = []
        session = .unknown
        for account in MacQuotaAccount.allCases {
            cancel(account)
            records[account]?.attempted = nil
        }
        timer?.cancel()
        timer = nil
        revision &+= 1
    }

    /// Refreshes now on an explicit request. While locked, only the configured accounts are included.
    /// Returns whether at least one account is being read, including reads that were already running.
    @discardableResult
    func request(_ target: QuotaTarget, session: ConsoleSession) -> Bool {
        guard session != .unknown, liveSession() == session else { return false }
        // The accounts of a locked session are also allowed once unlocked, but never the other way around.
        if session == .unlocked { apply(automatic, session: session) }
        guard self.session == session else { return false }
        let accounts = target.readerAccounts.filter { permits($0) }
        guard !accounts.isEmpty else { return false }
        let idle = accounts.filter { records[$0]?.load == nil }
        for account in idle { start(account) }
        if !idle.isEmpty { notify() }
        return true
    }

    func presentation(_ target: QuotaTarget, at now: Date) -> QuotaPresentation {
        let accounts = target.readerAccounts
        if accounts.count == 1 { return presentation(of: accounts[0], at: now) }
        let shown = accounts.filter { permits($0) }
        let loading = shown.contains { records[$0]?.load != nil }
        return Self.overview(details: shown.map { presentation(of: $0, at: now).detail }, loading: loading)
    }

    /// All accounts together, with one detail text for each account that may be shown.
    static func overview(details: [String], loading: Bool) -> QuotaPresentation {
        QuotaPresentation(
            account: "전체",
            primary: "\(details.count)개 계정",
            countdown: loading ? "갱신 중" : "새로고침",
            secondary: nil,
            note: nil,
            detail: details.isEmpty ? "표시할 수 있는 계정 없음" : details.joined(separator: "\n\n")
        )
    }

    /// The last known state of one account. Empty for `.all` and for accounts the session may not show.
    func reading(_ target: QuotaTarget) -> QuotaReading {
        let accounts = target.readerAccounts
        guard accounts.count == 1, permits(accounts[0]), let record = records[accounts[0]] else {
            return QuotaReading()
        }
        return QuotaReading(sample: record.sample, error: record.error, loading: record.load != nil)
    }

    /// Waits for the latest read of an account to end, even if its result no longer counts.
    func settled(_ account: MacQuotaAccount) async {
        await records[account]?.task?.value
    }

    // MARK: - Session

    /// Whether the configured session may read and show this account.
    private func permits(_ account: MacQuotaAccount) -> Bool {
        switch session {
        case .unlocked: true
        case .locked: automatic.contains(account)
        case .unknown: false
        }
    }

    /// The configuration can lag behind the console, for example while no device is connected.
    private var isCurrent: Bool { session != .unknown && liveSession() == session }

    private func apply(_ accounts: Set<MacQuotaAccount>, session: ConsoleSession) {
        let moved = session != self.session
        let removed = automatic.subtracting(accounts)
        let changed = moved || accounts != automatic
        automatic = accounts
        self.session = session
        for account in MacQuotaAccount.allCases where moved || removed.contains(account) { cancel(account) }
        // Also without a change, to make up for a start that the live console did not allow.
        let started = startDue()
        guard changed || started else { return }
        schedule()
        notify()
    }

    private func presentation(of account: MacQuotaAccount, at now: Date) -> QuotaPresentation {
        let record = permits(account) ? records[account] : nil
        return .make(account: account, sample: record?.sample, error: record?.error,
                     loading: record?.load != nil, now: now)
    }

    // MARK: - Reading

    private func startDue() -> Bool {
        let now = uptime()
        let due = MacQuotaAccount.allCases.filter { account in
            guard automatic.contains(account), records[account]?.load == nil else { return false }
            return records[account]?.attempted.map { now >= $0 + Self.interval } ?? true
        }
        guard !due.isEmpty, isCurrent else { return false }
        for account in due { start(account) }
        return true
    }

    private func start(_ account: MacQuotaAccount) {
        lastLoad &+= 1
        let id = lastLoad
        var record = records[account] ?? Record()
        let previous = record.task
        record.attempted = uptime()
        record.load = id
        record.task = Task { [weak self, identity, read] in
            await previous?.value
            guard self?.admits(account, load: id) == true else { return }
            let result = await Self.result(of: account, read: read)
            var kept: MacQuotaSample?
            if case .failure(let error) = result,
               let last = self?.withdraw(account, load: id, after: error) {
                let current = await identity(account)
                if current == last.identity { kept = last }
            }
            self?.finish(account, load: id, with: result, keeping: kept)
        }
        records[account] = record
    }

    /// The task can begin well after it was created, so the console is checked again right before reading.
    private func admits(_ account: MacQuotaAccount, load id: UInt64) -> Bool {
        guard records[account]?.load == id else { return false }
        if isCurrent { return true }
        cancel(account)
        notify()
        return false
    }

    private static func result(
        of account: MacQuotaAccount, read: @MainActor (MacQuotaAccount) async throws -> MacQuotaSample
    ) async -> Result<MacQuotaSample, MacQuotaError> {
        do {
            let sample = try await read(account)
            guard sample.account == account, !sample.windows.isEmpty else { return .failure(.invalidData) }
            return .success(sample)
        } catch let error as MacQuotaError {
            return .failure(error)
        } catch {
            // Other errors may describe local files, so only their kind is kept.
            return .failure(error is CancellationError ? .cancelled : .unavailable)
        }
    }

    /// Clears the last value after a failure, because the login may have changed since it was measured.
    /// Returns it if checking the current login may bring it back. If that check is cancelled, it stays cleared.
    private func withdraw(
        _ account: MacQuotaAccount, load id: UInt64, after error: MacQuotaError
    ) -> MacQuotaSample? {
        guard records[account]?.load == id else { return nil }
        let last = records[account]?.sample
        records[account]?.sample = nil
        // Checking the Codex login would take another run of its CLI.
        guard error.isTemporary, account != .codex, isCurrent else { return nil }
        return last
    }

    /// `kept` is the last value if it was verified to belong to the current login. Only used after a failure.
    private func finish(
        _ account: MacQuotaAccount, load id: UInt64, with result: Result<MacQuotaSample, MacQuotaError>,
        keeping kept: MacQuotaSample?
    ) {
        guard records[account]?.load == id else { return }
        guard isCurrent else {
            cancel(account)
            notify()
            return
        }
        records[account]?.load = nil
        switch result {
        case .success(let sample):
            records[account]?.sample = sample
            records[account]?.error = nil
        case .failure(let error):
            records[account]?.sample = kept
            records[account]?.error = error
        }
        if timer == nil { schedule() }
        notify()
    }

    /// Drops the result of a running read and makes the account due again.
    private func cancel(_ account: MacQuotaAccount) {
        guard records[account]?.load != nil else { return }
        records[account]?.task?.cancel()
        records[account]?.load = nil
        records[account]?.attempted = nil
    }

    nonisolated static func readLocal(_ account: MacQuotaAccount) async throws -> MacQuotaSample {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch account {
        case .claudeMax, .claudePro:
            return try await DiscordRPC.background { try ClaudeQuotaReader.read(account, home: home, now: Date()) }
        case .codex:
            return try await CodexQuotaReader.read(home: home)
        }
    }

    /// Reads only the Claude profile. Nil for Codex and whenever the login cannot be determined.
    nonisolated static func localIdentity(_ account: MacQuotaAccount) async -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return try? await DiscordRPC.background { try ClaudeQuotaReader.identity(account, home: home) }
    }

    // MARK: - Clock

    private nonisolated static let origin = ContinuousClock.now

    nonisolated static func continuousTime() -> TimeInterval {
        (ContinuousClock.now - origin) / Duration.seconds(1)
    }

    /// One timer for both the next automatic read and the next redraw.
    private func schedule() {
        timer?.cancel()
        timer = nil
        let isNeeded = MacQuotaAccount.allCases.contains {
            permits($0) && (automatic.contains($0) || records[$0]?.sample != nil)
        }
        guard isNeeded else { return }
        let now = uptime()
        // An overdue account is running or was not allowed to start. Either way the next minute is soon enough.
        let due = automatic.compactMap { records[$0]?.attempted }.map { $0 + Self.interval }.filter { $0 > now }
        let wake = min(now + Self.redraw, due.min() ?? .infinity)
        timer = Task { [weak self, uptime, pause] in
            while !Task.isCancelled, uptime() < wake {
                do { try await pause(wake - uptime()) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.tick()
        }
    }

    private func tick() {
        _ = startDue()
        schedule()
        notify()
    }

    /// The state is already up to date here, so `onChange` may safely call back into the monitor.
    private func notify() {
        revision &+= 1
        onChange?()
    }
}

private extension QuotaTarget {
    var readerAccounts: [MacQuotaAccount] {
        switch self {
        case .claudeMax: [.claudeMax]
        case .claudePro: [.claudePro]
        case .codex: [.codex]
        case .all: MacQuotaAccount.allCases
        }
    }
}

private extension MacQuotaError {
    /// Whether the last value may stay, marked with the error, once its login is verified.
    /// Not if the login or its source is already known to be gone or different.
    var isTemporary: Bool {
        switch self {
        case .invalidData, .unavailable, .timedOut, .cancelled, .rateLimited: true
        case .notInstalled, .signedOut, .wrongAccount, .untrusted: false
        }
    }
}
