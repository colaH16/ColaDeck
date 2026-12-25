import DeckCore
import Foundation

/// Where the usage of an account comes from. One choice per account, shared by all keys.
enum QuotaSource: String, CaseIterable, Codable, Sendable {
    case mac, ha, automatic
}

/// What one source currently knows about an account.
struct QuotaReading: Equatable, Sendable {
    let sample: MacQuotaSample?
    let error: MacQuotaError?
    let loading: Bool

    init(sample: MacQuotaSample? = nil, error: MacQuotaError? = nil, loading: Bool = false) {
        self.sample = sample
        self.error = error
        self.loading = loading
    }
}

struct QuotaStatus: Equatable, Sendable {
    let mac: QuotaReading
    let ha: QuotaReading
    /// Always the whole reading of one source, never a mix.
    let selected: QuotaReading
    /// The source of `selected`. Nil while the automatic choice is paused or has no value.
    let effective: QuotaSource?
    let paired: Bool
    /// Whether both sources have a fresh success that the user can compare and confirm.
    let canConfirm: Bool
    /// Short enough for the note line of a key.
    let message: String?
}

/// The chosen source per account, and the user's confirmations that both sources measure the same account.
/// Saves only the choice and opaque digests, never an identifier or a measurement.
@MainActor
final class QuotaPreferences {
    static let key = "quotaSources"

    /// `server` covers the server and the account. The others cover `server` and the identity that one source
    /// reports, so each source can be verified without knowing the current server.
    private struct Pair: Equatable {
        let server: String
        let mac: String
        let ha: String
    }

    private struct Entry: Equatable {
        var source: QuotaSource = .mac
        var pair: Pair?
    }

    private let defaults: UserDefaults
    private var entries: [QuotaTarget: Entry]
    /// Accounts whose confirmation was dropped since launch. Only affects the message.
    private var dropped: Set<QuotaTarget> = []

    init(defaults: UserDefaults) {
        self.defaults = defaults
        entries = Self.load(from: defaults)
    }

    func source(_ target: QuotaTarget) -> QuotaSource { entries[target]?.source ?? .mac }

    func hasPair(_ target: QuotaTarget) -> Bool { entries[target]?.pair != nil }

    /// Keeps the confirmation. Without one, `.automatic` can be chosen but shows no value.
    func select(_ source: QuotaSource, for target: QuotaTarget) {
        guard target.localAccount != nil else { return }
        update(target) { $0.source = source }
    }

    /// Forgets the confirmation and returns to the Mac.
    func unlink(_ target: QuotaTarget) {
        dropped.remove(target)
        update(target) { $0 = Entry() }
    }

    /// Call only for an explicit action of the unlocked user. Does not change the chosen source.
    /// Binds identities, not values, so measurement times are compared to the clock only in `evaluate`.
    @discardableResult
    func confirm(_ target: QuotaTarget, mac: QuotaReading, ha: HAQuotaRecord?, serverID: UUID?) -> Bool {
        guard let account = target.localAccount, let serverID,
              let (local, remote) = QuotaCheck.comparison(account, mac: mac, ha: ha) else { return false }
        let server = QuotaCheck.serverProof(target, serverID)
        let pair = Pair(
            server: server,
            mac: QuotaCheck.proof(.mac, target, server: server, identity: local.identity),
            ha: QuotaCheck.proof(.ha, target, server: server, identity: remote.identity)
        )
        dropped.remove(target)
        update(target) { $0.pair = pair }
        return true
    }

    /// Call only when an input changed, not while drawing: a mismatch deletes the saved confirmation.
    func evaluate(
        _ target: QuotaTarget, mac: QuotaReading, ha: HAQuotaRecord?, serverID: UUID?, now: Date
    ) -> QuotaStatus {
        guard let account = target.localAccount else {
            return QuotaStatus(mac: mac, ha: QuotaReading(), selected: mac, effective: .mac,
                               paired: false, canConfirm: false, message: nil)
        }
        // A record that no server vouches for is not used.
        let record = serverID == nil ? nil : ha
        let remote = QuotaCheck.reading(record, account: account, now: now)
        let isMismatch = QuotaCheck.isMismatch(account, mac: mac, ha: record)
        let verified = verify(target, mac: mac, ha: record, serverID: serverID, isMismatch: isMismatch)
        let times = [mac.sample?.measuredAt, record?.sample?.measuredAt].compactMap { $0 }
        let hasValidTimes = times.allSatisfy { QuotaCheck.isPast($0, now: now) }

        func status(_ selected: QuotaReading, _ effective: QuotaSource?, _ message: String? = nil) -> QuotaStatus {
            QuotaStatus(
                mac: mac, ha: remote, selected: selected, effective: effective, paired: hasPair(target),
                canConfirm: hasValidTimes && serverID != nil
                    && QuotaCheck.comparison(account, mac: mac, ha: record) != nil,
                message: message
            )
        }
        func paused(_ message: String) -> QuotaStatus {
            status(QuotaReading(loading: mac.loading || remote.loading), nil, message)
        }

        switch source(target) {
        case .mac: return status(mac, .mac)
        case .ha: return status(remote, .ha, record == nil ? "HA 확인 필요" : nil)
        case .automatic: break
        }

        if isMismatch { return paused("계정 불일치") }
        guard hasPair(target) else { return paused(dropped.contains(target) ? "변경됨, 재확인" : "계정 확인 필요") }
        guard hasValidTimes else { return paused("측정 시각 오류") }

        let local = verified.mac && QuotaCheck.keepsSample(mac.error)
            ? mac.sample.flatMap { QuotaCheck.isWellFormed($0) ? $0 : nil } : nil
        switch (local, verified.ha ? remote.sample : nil) {
        case let (local?, other?):
            if QuotaCheck.conflicts(local, other) { return paused("측정값 충돌") }
            let isRemoteNewer = !QuotaCheck.isSameTime(local, other) && other.measuredAt > local.measuredAt
            return isRemoteNewer ? status(remote, .ha) : status(mac, .mac)
        case (.some, nil): return status(mac, .mac)
        case (nil, .some): return status(remote, .ha)
        case (nil, nil):
            return status(QuotaReading(error: mac.error ?? remote.error, loading: mac.loading || remote.loading), nil)
        }
    }

    // MARK: - Confirmation

    /// Which samples belong to the confirmed accounts. Any contradiction drops the confirmation for both.
    private func verify(
        _ target: QuotaTarget, mac: QuotaReading, ha: HAQuotaRecord?, serverID: UUID?, isMismatch: Bool
    ) -> (mac: Bool, ha: Bool) {
        guard let pair = entries[target]?.pair else { return (false, false) }
        // Without a login the server is unknown, which is not the same as changed.
        let serverMatch = serverID.map { QuotaCheck.serverProof(target, $0) == pair.server }
        let macMatch = mac.sample.map {
            QuotaCheck.proof(.mac, target, server: pair.server, identity: $0.identity) == pair.mac
        }
        let haMatch = ha?.sample.map {
            QuotaCheck.proof(.ha, target, server: pair.server, identity: QuotaCheck.identity($0)) == pair.ha
        }
        guard !isMismatch, serverMatch != false, macMatch != false, haMatch != false else {
            drop(target)
            return (false, false)
        }
        return (macMatch == true, serverMatch == true && haMatch == true)
    }

    private func drop(_ target: QuotaTarget) {
        dropped.insert(target)
        update(target) { $0.pair = nil }
    }

    // MARK: - Storage

    private func update(_ target: QuotaTarget, _ change: (inout Entry) -> Void) {
        let old = entries[target] ?? Entry()
        var new = old
        change(&new)
        guard new != old else { return }
        entries[target] = new
        save()
    }

    private func save() {
        var stored: [String: [String: String]] = [:]
        for (target, entry) in entries where entry != Entry() {
            var row = ["source": entry.source.rawValue]
            row["server"] = entry.pair?.server
            row["mac"] = entry.pair?.mac
            row["ha"] = entry.pair?.ha
            stored[target.rawValue] = row
        }
        if stored.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else {
            defaults.set(stored, forKey: Self.key)
        }
    }

    /// Damaged parts fall back to the Mac and to no confirmation. A value forced by device management
    /// is ignored, because it is not the user's confirmation.
    private static func load(from defaults: UserDefaults) -> [QuotaTarget: Entry] {
        guard !defaults.objectIsForced(forKey: key),
              let stored = defaults.dictionary(forKey: key) else { return [:] }
        var entries: [QuotaTarget: Entry] = [:]
        for target in QuotaTarget.allCases where target.localAccount != nil {
            guard let row = stored[target.rawValue] as? [String: Any] else { continue }
            var entry = Entry()
            if let name = row["source"] as? String, let source = QuotaSource(rawValue: name) { entry.source = source }
            if let server = row["server"] as? String, let mac = row["mac"] as? String, let ha = row["ha"] as? String,
               [server, mac, ha].allSatisfy(QuotaCheck.isDigest) {
                entry.pair = Pair(server: server, mac: mac, ha: ha)
            }
            entries[target] = entry
        }
        return entries
    }
}

// MARK: - Checks

/// Stateless rules for comparing the two sources.
private enum QuotaCheck {
    enum Side: String {
        case mac = "coladeck.quota.pair.mac.v1"
        case ha = "coladeck.quota.pair.ha.v1"
    }

    /// Small clock differences between the Mac and the server are not a measurement from the future.
    private static let clockTolerance: TimeInterval = 60
    /// Dates that went through text can differ by rounding.
    private static let timePrecision: TimeInterval = 0.001

    static func serverProof(_ target: QuotaTarget, _ server: UUID) -> String {
        macQuotaIdentity(["coladeck.quota.pair.server.v1", target.rawValue, server.uuidString])
    }

    /// `server` is the result of `serverProof`.
    static func proof(_ side: Side, _ target: QuotaTarget, server: String, identity: String) -> String {
        macQuotaIdentity([side.rawValue, target.rawValue, server, identity])
    }

    static func isDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// The server's pseudonym is hashed at once, so that no reading carries it.
    static func identity(_ sample: HAQuotaSample) -> String {
        macQuotaIdentity(["coladeck.quota.ha.account", sample.accountRef])
    }

    // MARK: Home Assistant

    /// Nil without a usable account. Everything else is checked by `isWellFormed`.
    private static func converted(_ raw: HAQuotaSample, account: MacQuotaAccount) -> MacQuotaSample? {
        guard !raw.accountRef.allSatisfy(\.isWhitespace) else { return nil }
        let windows = raw.windows.map {
            MacQuotaWindow(minutes: $0.minutes, usedPercent: $0.usedPercent, resetAt: $0.resetAt)
        }
        return MacQuotaSample(account: account, identity: identity(raw), measuredAt: raw.measuredAt,
                              windows: windows.sorted { $0.minutes < $1.minutes })
    }

    /// No record means that the server or entity is unavailable. A record without a sample has not measured yet.
    static func reading(_ record: HAQuotaRecord?, account: MacQuotaAccount, now: Date) -> QuotaReading {
        guard let record else { return QuotaReading(error: .unavailable) }
        let failure = record.lastAttempt?.error.map { error($0) }
        // The old numbers may belong to another account.
        if failure == .wrongAccount { return QuotaReading(error: failure) }
        guard let raw = record.sample else { return QuotaReading(error: failure) }
        guard let sample = converted(raw, account: account), isWellFormed(sample),
              isPast(sample.measuredAt, now: now) else { return QuotaReading(error: .invalidData) }
        return QuotaReading(sample: sample, error: failure)
    }

    /// Unknown codes are a temporary failure. The server's text is never passed on.
    private static func error(_ code: String) -> MacQuotaError {
        switch code {
        case "account_mismatch", "identity_unverified": .wrongAccount
        case "timeout", "timed_out": .timedOut
        case "rate_limited": .rateLimited
        default: .unavailable
        }
    }

    // MARK: Accounts

    /// Whether a source itself reports that its account is wrong or uncertain.
    static func isMismatch(_ account: MacQuotaAccount, mac: QuotaReading, ha: HAQuotaRecord?) -> Bool {
        if mac.error == .wrongAccount { return true }
        if let sample = mac.sample, sample.account != account { return true }
        guard let code = ha?.lastAttempt?.error else { return false }
        return error(code) == .wrongAccount
    }

    /// Whether a sample may still count after this error of its own source.
    static func keepsSample(_ error: MacQuotaError?) -> Bool {
        switch error {
        case nil, .invalidData, .unavailable, .timedOut, .cancelled, .rateLimited: true
        case .notInstalled, .signedOut, .wrongAccount, .untrusted: false
        }
    }

    /// Both samples, if each is the result of a finished, successful check and they do not contradict.
    static func comparison(
        _ account: MacQuotaAccount, mac: QuotaReading, ha: HAQuotaRecord?
    ) -> (mac: MacQuotaSample, ha: MacQuotaSample)? {
        guard !mac.loading, mac.error == nil, let local = mac.sample, local.account == account, isWellFormed(local),
              let ha, ha.lastAttempt?.error == nil, let raw = ha.sample,
              let remote = converted(raw, account: account), isWellFormed(remote),
              !conflicts(local, remote) else { return nil }
        return (local, remote)
    }

    // MARK: Values

    static func isPast(_ date: Date, now: Date) -> Bool {
        let time = date.timeIntervalSince1970
        return time.isFinite && time > 0 && date.timeIntervalSince(now) <= clockTolerance
    }

    static func isWellFormed(_ sample: MacQuotaSample) -> Bool {
        let time = sample.measuredAt.timeIntervalSince1970
        return time.isFinite && time > 0
            && !sample.identity.allSatisfy(\.isWhitespace)
            && !sample.windows.isEmpty
            && Set(sample.windows.map(\.minutes)).count == sample.windows.count
            && sample.windows.allSatisfy { window in
                window.minutes > 0 && (0...100).contains(window.usedPercent)
                    && (window.resetAt?.timeIntervalSince1970.isFinite ?? true)
            }
    }

    static func isSameTime(_ one: MacQuotaSample, _ other: MacQuotaSample) -> Bool {
        abs(one.measuredAt.timeIntervalSince(other.measuredAt)) < timePrecision
    }

    /// Two different results of the same moment: neither is newer, so neither can be chosen.
    /// The identities always differ between sources and are not compared.
    static func conflicts(_ one: MacQuotaSample, _ other: MacQuotaSample) -> Bool {
        guard isSameTime(one, other) else { return false }
        let left = one.windows.sorted { $0.minutes < $1.minutes }
        let right = other.windows.sorted { $0.minutes < $1.minutes }
        guard left.count == right.count else { return true }
        return !zip(left, right).allSatisfy { a, b in
            a.minutes == b.minutes && abs(a.usedPercent - b.usedPercent) < 0.01 && isSameReset(a.resetAt, b.resetAt)
        }
    }

    private static func isSameReset(_ one: Date?, _ other: Date?) -> Bool {
        guard let one, let other else { return one == nil && other == nil }
        return abs(one.timeIntervalSince(other)) <= 1
    }
}

private extension QuotaTarget {
    /// Nil for `.all`, which has no source of its own.
    var localAccount: MacQuotaAccount? {
        switch self {
        case .claudeMax: .claudeMax
        case .claudePro: .claudePro
        case .codex: .codex
        case .all: nil
        }
    }
}
