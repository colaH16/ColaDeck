import Foundation

public enum DiscordAction: String, CaseIterable, Codable, Sendable {
    case mute, deafen, talk, silence

    public var temporary: Bool { self == .talk || self == .silence }
}

public struct DiscordBinding: Codable, Equatable, Sendable {
    public let action: DiscordAction
    public var muteWhileLocked: Bool

    public init(_ action: DiscordAction, muteWhileLocked: Bool = false) {
        self.action = action
        self.muteWhileLocked = muteWhileLocked
    }

    public func permits(locked: Bool, visible: Bool) -> Bool {
        !locked || (visible && action == .mute && muteWhileLocked)
    }
}
