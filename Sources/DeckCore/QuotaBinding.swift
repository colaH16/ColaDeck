import Foundation

/// The account whose usage a key refreshes, or all of them.
public enum QuotaTarget: String, Codable, Sendable, CaseIterable, Hashable {
    case claudeMax, claudePro, codex, all
}

/// Refreshes usage values. Never decides what a key shows, on the lock screen or elsewhere;
/// see `Entry.serviceDisplay` and `Entry.serviceLocked`.
public struct QuotaBinding: Codable, Equatable, Sendable {
    public var target: QuotaTarget
    /// Whether the key may refresh while locked. Valid only for a visible key.
    public var allowLocked: Bool

    public init(_ target: QuotaTarget, allowLocked: Bool = false) {
        self.target = target
        self.allowLocked = allowLocked
    }
}

public extension QuotaTarget {
    /// The state that shows this account, or nil for `.all`, which no single key can show.
    var quotaDisplay: ServiceDisplay? {
        switch self {
        case .claudeMax: .claudeMax
        case .claudePro: .claudePro
        case .codex: .codex
        case .all: nil
        }
    }
}

public extension ServiceDisplay {
    /// The account this state shows, or nil if it is not a usage value. Never `.all`.
    var quotaTarget: QuotaTarget? {
        switch self {
        case .claudeMax: .claudeMax
        case .claudePro: .claudePro
        case .codex: .codex
        case .fixed, .microphone, .deafen, .recording, .replay: nil
        }
    }
}
