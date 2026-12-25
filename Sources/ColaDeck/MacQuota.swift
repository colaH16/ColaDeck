import CryptoKit
import Foundation

enum MacQuotaAccount: String, CaseIterable, Hashable, Sendable {
    case claudeMax, claudePro, codex
}

enum MacQuotaError: Error, Equatable, Sendable {
    case notInstalled, signedOut, wrongAccount, invalidData, unavailable
    case timedOut, cancelled, rateLimited, untrusted
}

struct MacQuotaWindow: Equatable, Sendable {
    let minutes: Int
    let usedPercent: Double
    let resetAt: Date?

    /// As measured. Not a current value once `isExpired(at:measuredAt:)` is true.
    var remainingPercent: Double { min(max(100 - usedPercent, 0), 100) }

    func isExpired(at now: Date) -> Bool {
        guard let resetAt else { return false }
        // Compared as Double, so that a time that is not a number never counts as passed.
        return resetAt.timeIntervalSince(now) <= 0
    }

    /// Without a usable reset time, a measurement counts as current for at most one window length.
    /// A length or measurement time that gives no such bound counts as expired.
    func isExpired(at now: Date, measuredAt: Date) -> Bool {
        if isExpired(at: now) { return true }
        if let resetAt, resetAt.timeIntervalSince1970.isFinite { return false }
        guard minutes > 0, measuredAt.timeIntervalSince1970.isFinite else { return true }
        // Multiplied as Double, so that extreme lengths cannot overflow.
        return measuredAt.addingTimeInterval(Double(minutes) * 60) <= now
    }
}

struct MacQuotaSample: Equatable, Sendable {
    let account: MacQuotaAccount
    /// Opaque digest for telling accounts apart. Stays local and is never shown or persisted itself.
    /// Only separately hashed pairing proofs are persisted, once the user confirms a pairing.
    let identity: String
    /// When the usage was originally fetched, not when the cache was read.
    let measuredAt: Date
    /// Ascending by `minutes`, one per length.
    let windows: [MacQuotaWindow]
}

/// Components are length-prefixed, so moving text between them changes the digest.
func macQuotaIdentity(_ components: [String]) -> String {
    var hash = SHA256()
    for component in components {
        let bytes = Data(component.utf8)
        hash.update(data: Data("\(bytes.count):".utf8))
        hash.update(data: bytes)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Reads the usage Claude Code last cached for a profile. Never writes, runs the CLI or uses the network.
enum ClaudeQuotaReader {
    static let sizeLimit = 16 * 1024 * 1024
    /// Covers a cache written between capturing `now` and reading the file.
    private static let clockTolerance: TimeInterval = 5

    static func read(_ account: MacQuotaAccount, home: URL, now: Date) throws -> MacQuotaSample {
        let folder = try profile(account).folder
        let url = home.appending(path: ".claude-profile/\(folder)/.claude.json", directoryHint: .notDirectory)
        return try sample(from: bytes(at: url), account: account, now: now)
    }

    static func sample(from data: Data, account: MacQuotaAccount, now: Date) throws -> MacQuotaSample {
        let tier = try profile(account).tier
        // Decoding errors can quote the file, so they are never passed on.
        guard let file = try? JSONDecoder().decode(ProfileFile.self, from: data) else {
            throw MacQuotaError.invalidData
        }
        let login = try verified(file.oauthAccount, tier: tier)

        guard let cache = file.cachedUsageUtilization else { throw MacQuotaError.unavailable }
        guard try identifier(cache.accountUuid) == login.accountID else { throw MacQuotaError.wrongAccount }
        guard let milliseconds = cache.fetchedAtMs, milliseconds.isFinite, milliseconds > 0 else {
            throw MacQuotaError.invalidData
        }
        let measuredAt = Date(timeIntervalSince1970: milliseconds / 1000)
        guard measuredAt <= now.addingTimeInterval(clockTolerance) else { throw MacQuotaError.invalidData }

        guard let usage = cache.utilization else { throw MacQuotaError.unavailable }
        let windows = try [
            window(.session, legacy: usage.fiveHour, limits: usage.limits),
            window(.weekly, legacy: usage.sevenDay, limits: usage.limits)
        ].compactMap { $0 }
        guard !windows.isEmpty else { throw MacQuotaError.unavailable }

        return MacQuotaSample(
            account: account,
            identity: login.identity,
            measuredAt: measuredAt,
            windows: windows
        )
    }

    /// The identity of the current login, comparable to that of a sample. Ignores the cached usage,
    /// so it also works while that is missing or malformed.
    static func identity(_ account: MacQuotaAccount, home: URL) throws -> String {
        let folder = try profile(account).folder
        let url = home.appending(path: ".claude-profile/\(folder)/.claude.json", directoryHint: .notDirectory)
        return try identity(from: bytes(at: url), account: account)
    }

    static func identity(from data: Data, account: MacQuotaAccount) throws -> String {
        let tier = try profile(account).tier
        guard let file = try? JSONDecoder().decode(ProfileLogin.self, from: data) else {
            throw MacQuotaError.invalidData
        }
        return try verified(file.oauthAccount, tier: tier).identity
    }

    private static func verified(
        _ login: ProfileLogin.Login?, tier: String
    ) throws -> (accountID: String, identity: String) {
        guard let login else { throw MacQuotaError.signedOut }
        let accountID = try identifier(login.accountUuid)
        let organizationID = try identifier(login.organizationUuid)
        guard try identifier(login.organizationType) == tier else { throw MacQuotaError.wrongAccount }
        return (accountID, macQuotaIdentity(["claude", accountID, organizationID]))
    }

    private static func profile(_ account: MacQuotaAccount) throws -> (folder: String, tier: String) {
        switch account {
        case .claudeMax: ("claude-max", "claude_max")
        case .claudePro: ("claude-pro", "claude_pro")
        case .codex: throw MacQuotaError.wrongAccount
        }
    }

    private static func identifier(_ value: String?) throws -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { throw MacQuotaError.invalidData }
        return trimmed
    }

    /// The same window can appear in both the old fields and `limits`. Both must tell the same story.
    private static func window(
        _ base: BaseWindow, legacy: LegacyWindow?, limits: [LimitEntry]?
    ) throws -> MacQuotaWindow? {
        // Counted before dropping entries without usage: a repeated window is ambiguous either way.
        let entries = (limits ?? []).filter { $0.base == base }
        guard entries.count <= 1 else { throw MacQuotaError.invalidData }
        let readings = [legacy?.reading, entries.first?.reading].compactMap { $0 }
        guard let first = readings.first, let last = readings.last else { return nil }

        guard abs(first.percent - last.percent) <= 1 else { throw MacQuotaError.invalidData }
        if let one = first.resetAt, let other = last.resetAt, abs(one.timeIntervalSince(other)) > 1 {
            throw MacQuotaError.invalidData
        }
        let used = (readings.first(where: \.isPrecise) ?? first).percent
        // Usage is valid without a reset time. One reported by either source is kept, so that expiry is honored.
        return MacQuotaWindow(minutes: base.rawValue, usedPercent: used, resetAt: first.resetAt ?? last.resetAt)
    }

    /// Checks the opened descriptor rather than the path, so the file cannot be swapped in between.
    /// `O_NONBLOCK` keeps a FIFO from blocking the open.
    private static func bytes(at url: URL) throws -> Data {
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw MacQuotaError.notInstalled
            case ELOOP: throw MacQuotaError.untrusted
            default: throw MacQuotaError.unavailable
            }
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw MacQuotaError.unavailable }
        guard info.st_mode & S_IFMT == S_IFREG else { throw MacQuotaError.untrusted }
        guard info.st_size <= sizeLimit else { throw MacQuotaError.invalidData }
        let data: Data
        do {
            data = try handle.read(upToCount: sizeLimit + 1) ?? Data()
        } catch {
            throw MacQuotaError.unavailable
        }
        // The file may have grown since it was checked.
        guard data.count <= sizeLimit else { throw MacQuotaError.invalidData }
        return data
    }
}

// MARK: - File contents

/// Only the login, so that nothing else in the file can keep it from being decoded.
private struct ProfileLogin: Decodable {
    struct Login: Decodable {
        let accountUuid: String?
        let organizationUuid: String?
        let organizationType: String?
    }

    let oauthAccount: Login?
}

/// Only the fields needed for usage. Everything else in the file is left undecoded.
private struct ProfileFile: Decodable {
    struct Cache: Decodable {
        let accountUuid: String?
        let fetchedAtMs: Double?
        let utilization: Usage?
    }

    struct Usage: Decodable {
        let fiveHour: LegacyWindow?
        let sevenDay: LegacyWindow?
        let limits: [LimitEntry]?

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour", sevenDay = "seven_day", limits
        }
    }

    let oauthAccount: ProfileLogin.Login?
    let cachedUsageUtilization: Cache?
}

/// Raw values are the window length in minutes.
private enum BaseWindow: Int {
    case session = 300, weekly = 10080

    init?(kind: String) {
        switch kind {
        case "session": self = .session
        case "weekly_all": self = .weekly
        default: return nil
        }
    }

    var group: String {
        switch self {
        case .session: "session"
        case .weekly: "weekly"
        }
    }
}

private struct LegacyWindow: Decodable {
    let reading: ClaudeCacheReading?

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: ClaudeCacheReading.Key.self)
        reading = try ClaudeCacheReading(box, rounded: .utilization, precise: .utilizationPrecise)
    }
}

/// Model-specific and unknown entries are kept empty without validating them.
private struct LimitEntry: Decodable {
    let base: BaseWindow?
    let reading: ClaudeCacheReading?

    init(from decoder: Decoder) throws {
        guard let box = try? decoder.container(keyedBy: ClaudeCacheReading.Key.self),
              let kind = try? box.decode(String.self, forKey: .kind),
              let match = BaseWindow(kind: kind),
              try !box.contains(.scope) || box.decodeNil(forKey: .scope)
        else {
            base = nil
            reading = nil
            return
        }
        if let group = try box.decodeIfPresent(String.self, forKey: .group), group != match.group {
            throw MacQuotaError.invalidData
        }
        base = match
        reading = try ClaudeCacheReading(box, rounded: .percent, precise: .percentPrecise)
    }
}

private struct ClaudeCacheReading {
    enum Key: String, CodingKey {
        case kind, group, scope, percent, utilization
        case percentPrecise = "percent_precise"
        case utilizationPrecise = "utilization_precise"
        case resetsAt = "resets_at"
    }

    let percent: Double
    let isPrecise: Bool
    let resetAt: Date?

    /// Nil when no usage is reported, which is not the same as zero. Malformed fields still throw.
    init?(_ box: KeyedDecodingContainer<Key>, rounded: Key, precise: Key) throws {
        let reset = try box.decodeIfPresent(String.self, forKey: .resetsAt).map(Self.date)
        let exact = try box.decodeIfPresent(Double.self, forKey: precise)
        guard let whole = try box.decodeIfPresent(Double.self, forKey: rounded) else {
            // Precision without the value it refines is malformed, not missing.
            guard exact == nil else { throw MacQuotaError.invalidData }
            return nil
        }
        let used = exact ?? whole
        // The range also excludes NaN and infinity.
        guard (0...100).contains(whole), (0...100).contains(used), abs(used - whole) <= 1 else {
            throw MacQuotaError.invalidData
        }
        percent = used
        isPrecise = exact != nil
        resetAt = reset
    }

    /// Parsed by hand because the server sends a varying number of fractional digits.
    private static func date(_ text: String) throws -> Date {
        let pattern = #/([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]{1,9})?(Z|[+\-][0-9]{2}:[0-9]{2})/#
        guard let match = text.wholeMatch(of: pattern)?.output,
              let zone = timeZone(String(match.8))
        else { throw MacQuotaError.invalidData }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = DateComponents(
            year: Int(match.1), month: Int(match.2), day: Int(match.3),
            hour: Int(match.4), minute: Int(match.5), second: Int(match.6)
        )
        guard parts.isValidDate(in: calendar), let date = calendar.date(from: parts) else {
            throw MacQuotaError.invalidData
        }
        let fraction = match.7.flatMap { Double("0\($0)") } ?? 0
        return date.addingTimeInterval(fraction)
    }

    private static func timeZone(_ text: String) -> TimeZone? {
        if text == "Z" { return TimeZone(secondsFromGMT: 0) }
        let parts = text.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, parts[0] <= 14, parts[1] < 60 else { return nil }
        let seconds = parts[0] * 3600 + parts[1] * 60
        return TimeZone(secondsFromGMT: text.hasPrefix("-") ? -seconds : seconds)
    }
}
