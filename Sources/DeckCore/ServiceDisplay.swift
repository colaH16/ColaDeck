import Foundation

/// The Discord or OBS state, or the account usage, a key shows. Independent of what the key does,
/// and never a permission to control anything.
public enum ServiceDisplay: String, Codable, CaseIterable, Hashable, Sendable {
    /// Always the key's own icon and captions, even if its action has a state.
    case fixed
    case microphone, deafen, recording, replay
    case claudeMax, claudePro, codex

    /// The state that belongs to an action, or nil if it has none.
    public static func suggested(for action: KeyAction?) -> ServiceDisplay? {
        switch action {
        case .discord(let binding)?:
            switch binding.action {
            case .mute, .talk, .silence: return .microphone
            case .deafen: return .deafen
            }
        case .obs(let output)?:
            switch output {
            case .record: return .recording
            case .buffer: return .replay
            case .launch: return nil
            }
        case .quota(let binding)?:
            return binding.target.quotaDisplay
        case .ha?, .folder?, .preset?, .previousPage?, .nextPage?, .local?, .multi?, nil:
            return nil
        }
    }
}

extension Entry {
    /// The service state to show. Keys without a choice follow their tap action, or the long one
    /// if there is no tap. Says nothing about the lock screen; see `serviceLocked`.
    public var effectiveService: ServiceDisplay? {
        guard display == nil, serviceDisplay != .fixed else { return nil }
        return serviceDisplay ?? ServiceDisplay.suggested(for: action ?? longAction)
    }

    /// Checks the service fields, except that `Board` derives the visibility of folder keys later.
    var hasValidService: Bool {
        guard serviceDisplay == nil || display == nil else { return false }
        guard serviceLocked == true else { return true }
        return serviceDisplay != nil && serviceDisplay != .fixed && (visible || kind == .folder)
    }
}
