import Foundation

/// What Home Assistant last published about one account's usage.
/// Times are passed on as stated. Whether they are plausible or current is decided elsewhere.
public struct HAQuotaRecord: Equatable, Sendable {
    public let revision: Int
    /// The last successful measurement; nil if the server currently has none.
    public let sample: HAQuotaSample?
    /// The last attempt, successful or not. Says nothing about how old `sample` is.
    public let lastAttempt: HAQuotaAttempt?

    public init(revision: Int, sample: HAQuotaSample?, lastAttempt: HAQuotaAttempt?) {
        self.revision = revision
        self.sample = sample
        self.lastAttempt = lastAttempt
    }

    /// The only entity that may report this account, or nil for `.all`.
    public static func entityID(for target: QuotaTarget) -> String? {
        switch target {
        case .claudeMax: "sensor.coladeck_claude_max"
        case .claudePro: "sensor.coladeck_claude_pro"
        case .codex: "sensor.coladeck_codex"
        case .all: nil
        }
    }
}

public struct HAQuotaAttempt: Equatable, Sendable {
    public let attemptedAt: Date
    /// A short status code, never a message; nil if the attempt succeeded.
    public let error: String?

    public init(attemptedAt: Date, error: String?) {
        self.attemptedAt = attemptedAt
        self.error = error
    }
}

public struct HAQuotaSample: Equatable, Sendable {
    /// The server's pseudonym for the account. Never shown or logged.
    public let accountRef: String
    public let sampleID: UUID
    /// When the usage was originally measured, not when Home Assistant reported it.
    public let measuredAt: Date
    /// Ascending by `minutes`, one per length.
    public let windows: [HAQuotaWindow]

    public init(accountRef: String, sampleID: UUID, measuredAt: Date, windows: [HAQuotaWindow]) {
        self.accountRef = accountRef
        self.sampleID = sampleID
        self.measuredAt = measuredAt
        self.windows = windows
    }
}

/// Keeps the identifiers out of anything that prints or dumps a sample, or a value containing one.
extension HAQuotaSample: CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["measuredAt": measuredAt, "windows": windows], displayStyle: .struct)
    }
}

public struct HAQuotaWindow: Equatable, Sendable {
    public let minutes: Int
    public let usedPercent: Double
    public let resetAt: Date?

    public init(minutes: Int, usedPercent: Double, resetAt: Date?) {
        self.minutes = minutes
        self.usedPercent = usedPercent
        self.resetAt = resetAt
    }
}

// MARK: - Decoding

extension HAQuotaRecord {
    /// Nil for every entity that does not report usage. The ID must match exactly.
    static func target(of entityID: String) -> QuotaTarget? {
        QuotaTarget.allCases.first { self.entityID(for: $0) == entityID }
    }

    /// All or nothing: one invalid part rejects the whole record, so that no part is mistaken for current.
    init?(_ attributes: HAQuotaAttributes, target: QuotaTarget, state: String) {
        guard attributes.revision >= 0, state == String(attributes.revision) else { return nil }
        var sample: HAQuotaSample?
        if let raw = attributes.sample {
            guard let valid = raw.validated(for: target) else { return nil }
            sample = valid
        }
        self.init(revision: attributes.revision, sample: sample, lastAttempt: attributes.lastAttempt?.value)
    }
}

/// Version 1 of the attributes. Fields that may be null must still be present.
/// Everything not listed here is ignored and never kept.
struct HAQuotaAttributes: Decodable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case revision, sample
        case lastAttempt = "last_attempt"
    }

    let revision: Int
    let sample: Sample?
    let lastAttempt: Attempt?

    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        guard try box.decode(Int.self, forKey: .schemaVersion) == 1 else { throw HAWireError.malformedFrame }
        revision = try box.decode(Int.self, forKey: .revision)
        // Decoding an optional this way accepts null, but not a missing key.
        sample = try box.decode(Sample?.self, forKey: .sample)
        lastAttempt = try box.decode(Attempt?.self, forKey: .lastAttempt)
    }

    enum Source: String, Decodable {
        case claude = "server.claude_observer"
        case codex = "server.openclaw_codex"

        /// The only basis this source may state.
        var timeBasis: TimeBasis {
            switch self {
            case .claude: .captured
            case .codex: .received
            }
        }
    }

    /// Checked against the source, but not kept: both state when the usage was first obtained.
    enum TimeBasis: String, Decodable {
        case captured = "observer_captured"
        case received = "sdk_first_received"
    }

    enum LimitKind: String, Decodable {
        case session, codex
        case weekly = "weekly_all"

        func allows(minutes: Int, source: Source) -> Bool {
            switch self {
            case .session: source == .claude && minutes == 300
            case .weekly: source == .claude && minutes == 10_080
            case .codex: source == .codex && minutes > 0
            }
        }
    }

    struct Sample: Decodable {
        private enum CodingKeys: String, CodingKey {
            case source, windows
            case accountRef = "account_ref"
            case sampleID = "sample_id"
            case measuredAt = "measured_at"
            case timeBasis = "time_basis"
        }

        let source: Source
        let accountRef: String
        let sampleID: UUID
        let measuredAt: Date
        let windows: [Window]

        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            source = try box.decode(Source.self, forKey: .source)
            guard try box.decode(TimeBasis.self, forKey: .timeBasis) == source.timeBasis else {
                throw HAWireError.malformedFrame
            }
            accountRef = try box.decode(String.self, forKey: .accountRef)
            windows = try box.decode([Window].self, forKey: .windows)

            // Compared with its own canonical form, because the parser may tolerate other spellings.
            let id = try box.decode(String.self, forKey: .sampleID)
            guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id.lowercased(),
                  let date = utcDate(try box.decode(String.self, forKey: .measuredAt), milliseconds: true)
            else { throw HAWireError.malformedFrame }
            sampleID = uuid
            measuredAt = date
        }

        func validated(for target: QuotaTarget) -> HAQuotaSample? {
            let expected: Source
            switch target {
            case .claudeMax, .claudePro: expected = .claude
            case .codex: expected = .codex
            case .all: return nil
            }
            let isReference = accountRef.utf8.count == 64
                && accountRef.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            guard source == expected, isReference, !windows.isEmpty,
                  windows.allSatisfy({ $0.kind.allows(minutes: $0.value.minutes, source: source) }),
                  Set(windows.map(\.value.minutes)).count == windows.count
            else { return nil }
            return HAQuotaSample(accountRef: accountRef, sampleID: sampleID, measuredAt: measuredAt,
                                 windows: windows.map(\.value).sorted { $0.minutes < $1.minutes })
        }
    }

    struct Window: Decodable {
        private enum CodingKeys: String, CodingKey {
            case kind = "limit_kind"
            case minutes = "window_minutes"
            case usedPercent = "used_percent"
            case resetAt = "reset_at"
        }

        let kind: LimitKind
        let value: HAQuotaWindow

        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            kind = try box.decode(LimitKind.self, forKey: .kind)
            let used = try box.decode(Double.self, forKey: .usedPercent)
            guard (0...100).contains(used) else { throw HAWireError.malformedFrame }
            var resetAt: Date?
            if let text = try box.decode(String?.self, forKey: .resetAt) {
                guard let date = utcDate(text) else { throw HAWireError.malformedFrame }
                resetAt = date
            }
            value = HAQuotaWindow(minutes: try box.decode(Int.self, forKey: .minutes),
                                  usedPercent: used, resetAt: resetAt)
        }
    }

    struct Attempt: Decodable {
        private enum CodingKeys: String, CodingKey {
            case attemptedAt = "attempted_at"
            case error
        }

        let value: HAQuotaAttempt

        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            let error = try box.decode(String?.self, forKey: .error)
            guard let date = utcDate(try box.decode(String.self, forKey: .attemptedAt)),
                  error.map(Self.isStatusCode) ?? true
            else { throw HAWireError.malformedFrame }
            value = HAQuotaAttempt(attemptedAt: date, error: error)
        }

        /// Too narrow for a sentence, a path or a URL.
        private static func isStatusCode(_ text: String) -> Bool {
            (1...64).contains(text.utf8.count) && text.utf8.allSatisfy { byte in
                switch byte {
                case 48...57, 65...90, 97...122, 45, 46, 95: true // Digits, letters, "-", "." and "_".
                default: false
                }
            }
        }
    }
}

/// With `milliseconds`, exactly three fractional digits are required, and the result equals the `Date`
/// made from the same whole number of milliseconds. Otherwise the fraction is optional.
private func utcDate(_ text: String, milliseconds: Bool = false) -> Date? {
    let zone = text.hasSuffix("Z") ? 1 : text.hasSuffix("+00:00") ? 6 : 0
    guard zone > 0, let date = parseTimestamp(text) else { return nil }
    guard milliseconds else { return date }
    guard text.utf8.count - zone == "2000-01-01T00:00:00.000".utf8.count else { return nil }
    return Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
}
