import Foundation

/// What a Home Assistant step does. `run` is only for scenes and scripts, the rest only for devices with power.
public enum MultiPower: String, Codable, CaseIterable, Hashable, Sendable {
    case on, off, toggle, run
}

/// Discord states a step sets. Each names the result, so repeating it changes nothing.
public enum MultiVoice: String, Codable, CaseIterable, Hashable, Sendable {
    case mute, unmute, deafen, undeafen
}

public enum MultiOutput: String, Codable, CaseIterable, Hashable, Sendable {
    case startRecord, splitRecord, stopRecord, startBuffer, saveBuffer, stopBuffer
}

/// One thing a list does. The case and label names are stored in board files.
public enum MultiCommand: Codable, Equatable, Sendable {
    /// Only app launches may wait for the app to come to the front.
    case local(LocalAction, wait: Bool)
    /// Sends keys to the app opened by an earlier step of the same list, given by that step's ID.
    /// Shortcuts for the current or a fixed app are `.local(.shortcut)`.
    case shortcut(ShortcutChord, openedBy: UUID)
    /// Tenths of a second.
    case delay(Int)
    /// Server, entity and what to do with it.
    case ha(UUID, String, MultiPower)
    case discord(MultiVoice)
    case obs(MultiOutput)
    /// Opens a folder of the board. Only as the last step.
    case folder(UUID)
    /// Opens a root page. Only as the last step.
    case page(UUID)

    /// A shortcut can refer to either kind of launch. The path alone does not authorize execution.
    public var openedAppPath: String? {
        switch self {
        case .local(.app(let path), _): path
        case .local(.openApp(let target), _): target.path
        default: nil
        }
    }

    /// Checks the command alone, without the rest of the list, the board or anything on this Mac.
    var isValid: Bool {
        switch self {
        case .local(let action, let wait):
            return action.isValid && (!wait || openedAppPath != nil)
        case .shortcut(let chord, _): return chord.isSupportedKey
        case .delay(let tenths): return (1...100).contains(tenths)
        case .ha(_, let entityID, let power):
            let entity = HAEntity(id: entityID, name: "", state: "")
            return power == .run ? entity.canRunAsPreset : entity.canTogglePower
        case .discord, .obs, .folder, .page: return true
        }
    }

    /// Commands that warrant a warning when editing or linking a list.
    var isSensitive: Bool {
        switch self {
        case .local(.shortcut, _), .local(.quit, _), .shortcut, .ha, .obs: true
        case .discord(let voice): voice == .unmute || voice == .undeafen
        case .local, .delay, .folder, .page: false
        }
    }
}

public struct MultiStep: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var command: MultiCommand
    /// Whether a plain failure lets the list go on. Blocked and unknown results always end it.
    public var continueOnFailure: Bool

    public init(id: UUID = UUID(), command: MultiCommand, continueOnFailure: Bool = false) {
        self.id = id
        self.command = command
        self.continueOnFailure = continueOnFailure
    }
}

/// A named list of steps that any number of keys may run. Kept in the board's library, where it can
/// also stay unused. Lists hold no other lists, and never run while locked.
public struct MultiAction: Codable, Equatable, Identifiable, Sendable {
    public static let timeoutSeconds = 60
    private static let stepCounts = 2...10

    public var id: UUID
    public var name: String
    public var steps: [MultiStep]
    /// Imported lists check every verifiable local target before issuing the first command.
    /// Absent on older boards and on lists created manually.
    public var requiresTargetPreflight: Bool? = nil

    public init(id: UUID = UUID(), name: String, steps: [MultiStep]) {
        self.id = id
        self.name = name
        self.steps = steps
    }

    /// Checks everything the list can tell by itself. `Board` also checks that its folder or page exists.
    public var isValid: Bool {
        guard (try? Board.validName(name)) != nil, Self.stepCounts.contains(steps.count) else { return false }
        var seen: Set<UUID> = []
        var apps: Set<UUID> = []
        for (index, step) in steps.enumerated() {
            guard seen.insert(step.id).inserted, step.command.isValid else { return false }
            switch step.command {
            case .local:
                if step.command.openedAppPath != nil { apps.insert(step.id) }
            case .shortcut(_, openedBy: let source):
                guard apps.contains(source) else { return false }
            case .folder, .page:
                guard index == steps.count - 1 else { return false }
            case .delay, .ha, .discord, .obs: break
            }
        }
        return true
    }

    /// Whether any step warrants a warning when editing or linking this list.
    public var sensitive: Bool { steps.contains { $0.command.isSensitive } }

    /// The folder or page the list ends in.
    var destination: UUID? {
        switch steps.last?.command {
        case .folder(let id)?, .page(let id)?: id
        default: nil
        }
    }

    /// The folder the list ends in; nil if it ends in a page or does not navigate.
    var folder: UUID? {
        if case .folder(let id)? = steps.last?.command { id } else { nil }
    }
}
