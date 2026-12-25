import Combine
import DeckCore
import Foundation

/// What the coordinator uses of Home Assistant.
@MainActor
struct HAQuotaFeed {
    let record: @MainActor (QuotaTarget) -> HAQuotaRecord?
    let serverID: @MainActor () -> UUID?
    let request: @MainActor (Set<QuotaTarget>) -> Bool
}

/// Combines the usage measured on this Mac with that of Home Assistant, by the source chosen for each account.
/// Accounts set to Home Assistant are never read on this Mac, except by `compare`.
@MainActor
final class QuotaCoordinator: ObservableObject {
    /// Republishes for SwiftUI, because the text also changes with the clock alone.
    @Published private var revision: UInt64 = 0
    /// Called after a value, status or choice changed, and every minute while there is something to show.
    var onChange: (() -> Void)?

    private let mac: MacQuotaMonitor
    private let feed: HAQuotaFeed
    private let preferences: QuotaPreferences
    private let liveSession: @MainActor () -> ConsoleSession
    private let now: @MainActor () -> Date
    private let pause: @MainActor (TimeInterval) async throws -> Void

    private var session: ConsoleSession = .unknown
    /// The accounts of the saved displays. While locked, also the only ones that may be read or shown.
    private var accounts: Set<QuotaTarget> = []
    /// Only accounts that the session may show, as of the last event. Views never evaluate by themselves.
    private var statuses: [QuotaTarget: QuotaStatus] = [:]
    /// The server that `statuses` belongs to.
    private var server: UUID?
    /// The console had left the configured session at the last event, so nothing is shown.
    private var isOutdated = false
    /// Both sides can report back in the middle of a call. That only sets `needsRefresh`.
    private var isUpdating = false
    private var needsRefresh = false
    private var timer: Task<Void, Never>?

    /// Takes over `home.onQuotaChange` and `mac.onChange`.
    init(home: HomeAssistant, mac: MacQuotaMonitor = MacQuotaMonitor(), defaults: UserDefaults = .standard,
         feed: HAQuotaFeed? = nil,
         session: @escaping @MainActor () -> ConsoleSession = { ConsoleSession.current() },
         now: @escaping @MainActor () -> Date = { Date() },
         pause: @escaping @MainActor (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0))
         }) {
        self.mac = mac
        self.feed = feed ?? HAQuotaFeed(record: { home.quotaRecord(for: $0) }, serverID: { home.serverID },
                                        request: { home.requestQuota($0) })
        preferences = QuotaPreferences(defaults: defaults)
        liveSession = session
        self.now = now
        self.pause = pause
        mac.onChange = { [weak self] in self?.changed() }
        home.onQuotaChange = { [weak self] in self?.changed() }
    }

    // MARK: - Following

    /// Sets the accounts of the saved displays that this session may show. Repeating the same values
    /// has no effect. `.all` is not a display and is ignored.
    func configure(accounts: Set<QuotaTarget>, session: ConsoleSession) {
        update { apply(session == .unknown ? [] : accounts.subtracting([.all]), session: session) }
    }

    /// Ends all reads and timers without calling `onChange`, so the owner cannot restart it by accident.
    func stop() {
        session = .unknown
        accounts = []
        statuses = [:]
        isOutdated = false
        timer?.cancel()
        timer = nil
        mac.stop()
        revision &+= 1
    }

    /// Refreshes the chosen sources now on an explicit request. While locked, only the configured accounts
    /// are included. Returns whether at least one source accepted.
    @discardableResult
    func request(_ target: QuotaTarget, session: ConsoleSession) -> Bool {
        guard session != .unknown, liveSession() == session else { return false }
        return update {
            // The accounts of a locked session are also allowed once unlocked, but never the other way around.
            if session == .unlocked { apply(accounts, session: session) }
            guard self.session == session else { return false }
            let targets = target.singles.filter { permits($0) }
            return ask(mac: targets.filter { preferences.source($0) != .ha },
                       ha: targets.filter { preferences.source($0) != .mac })
        }
    }

    // MARK: - Showing

    func presentation(_ target: QuotaTarget, at now: Date) -> QuotaPresentation {
        guard target == .all else {
            let status = self.status(target)
            return .make(target: target, reading: status.selected, source: status.effective,
                         message: status.message, now: now)
        }
        let shown = target.singles.filter { permits($0) }
        return MacQuotaMonitor.overview(details: shown.map { presentation($0, at: now).detail },
                                        loading: shown.contains { status($0).selected.loading })
    }

    func source(_ target: QuotaTarget) -> QuotaSource {
        target == .all ? .mac : preferences.source(target)
    }

    /// As of the last event. Empty for `.all` and for accounts the session may not show.
    func status(_ target: QuotaTarget) -> QuotaStatus {
        if let status = statuses[target] { return status }
        let source = self.source(target)
        return QuotaStatus(mac: QuotaReading(), ha: QuotaReading(), selected: QuotaReading(),
                           effective: source == .automatic ? nil : source, paired: false, canConfirm: false,
                           message: nil)
    }

    // MARK: - Settings

    // Only for the unlocked console, whatever session was configured last.

    /// Never reads an account that no saved display shows.
    @discardableResult
    func select(_ source: QuotaSource, for target: QuotaTarget) -> Bool {
        guard target != .all, liveSession() == .unlocked else { return false }
        update {
            preferences.select(source, for: target)
            needsRefresh = true
            apply(accounts, session: .unlocked)
        }
        return true
    }

    /// Records the user's statement that both sides are the same account. Applies only to the values that
    /// `status` reported last, so that a change nobody has seen yet cannot be confirmed.
    @discardableResult
    func confirm(_ target: QuotaTarget) -> Bool {
        guard session == .unlocked, liveSession() == .unlocked,
              let shown = statuses[target], shown.canConfirm else { return false }
        return update {
            needsRefresh = true
            guard evaluate(target) == shown, feed.serverID() == server else { return false }
            return preferences.confirm(target, mac: mac.reading(target), ha: feed.record(target), serverID: server)
        }
    }

    /// Ends the pair and returns to the Mac, which then refreshes the account if a saved display shows it.
    func unlink(_ target: QuotaTarget) {
        guard target != .all, liveSession() == .unlocked else { return }
        update {
            preferences.unlink(target)
            needsRefresh = true
            apply(accounts, session: .unlocked)
        }
    }

    /// Reads both sides once, whichever source is chosen and whether or not a key shows the account.
    @discardableResult
    func compare(_ target: QuotaTarget) -> Bool {
        guard liveSession() == .unlocked else { return false }
        return update {
            apply(accounts, session: .unlocked)
            return ask(mac: target.singles, ha: target.singles)
        }
    }

    // MARK: - Session

    /// Whether the configured session may read and show this account.
    private func permits(_ target: QuotaTarget) -> Bool {
        switch session {
        case .unlocked: true
        case .locked: accounts.contains(target)
        case .unknown: false
        }
    }

    /// The saved accounts that this Mac refreshes by itself.
    private var followed: Set<QuotaTarget> { accounts.filter { preferences.source($0) != .ha } }

    private func apply(_ accounts: Set<QuotaTarget>, session: ConsoleSession) {
        if session != self.session || accounts != self.accounts || (isOutdated && liveSession() == session) {
            needsRefresh = true
        }
        self.session = session
        self.accounts = accounts
        // Also without a change, because the monitor may have a read to make up for.
        mac.configure(accounts: followed, session: session)
    }

    /// The caller has checked that the configured session is live and permits these accounts.
    private func ask(mac local: [QuotaTarget], ha remote: [QuotaTarget]) -> Bool {
        guard !local.isEmpty || !remote.isEmpty else { return false }
        needsRefresh = true
        var accepted = false
        for target in local {
            if mac.request(target, session: session) { accepted = true }
        }
        if !remote.isEmpty, feed.request(Set(remote)) { accepted = true }
        return accepted
    }

    // MARK: - Changes

    private func changed() { update { needsRefresh = true } }

    /// Evaluates and reports at most once, after `body` has brought everything up to date.
    private func update<Value>(_ body: () -> Value) -> Value {
        guard !isUpdating else { return body() }
        isUpdating = true
        let value = body()
        isUpdating = false
        if needsRefresh {
            needsRefresh = false
            refresh()
        }
        return value
    }

    /// The state is already up to date when `onChange` is called, so it may safely call back.
    private func refresh() {
        isOutdated = session != .unknown && liveSession() != session
        server = feed.serverID()
        statuses = [:]
        if !isOutdated {
            for target in QuotaTarget.all.singles where permits(target) { statuses[target] = evaluate(target) }
        }
        schedule()
        revision &+= 1
        onChange?()
    }

    /// Also ends a pair whose accounts or server no longer match.
    private func evaluate(_ target: QuotaTarget) -> QuotaStatus {
        preferences.evaluate(target, mac: mac.reading(target), ha: feed.record(target), serverID: feed.serverID(),
                             now: now())
    }

    /// The monitor's own timer covers this one as long as it follows any account. Without it, the stored
    /// values of Home Assistant are evaluated again every minute, without asking for new ones.
    private func schedule() {
        let isNeeded = session != .unknown && followed.isEmpty
            && QuotaTarget.all.singles.contains { permits($0) && feed.record($0) != nil }
        guard isNeeded else {
            timer?.cancel()
            timer = nil
            return
        }
        guard timer == nil else { return }
        timer = Task { [weak self, pause] in
            while !Task.isCancelled {
                do { try await pause(MacQuotaMonitor.redraw) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.changed()
            }
        }
    }
}

private extension QuotaTarget {
    /// The accounts behind this target, never `.all` itself.
    var singles: [QuotaTarget] { self == .all ? [.claudeMax, .claudePro, .codex] : [self] }
}
