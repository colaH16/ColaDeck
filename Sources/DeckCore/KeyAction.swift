import Foundation

public enum OBSAction: String, Codable, Sendable, CaseIterable {
    case launch, buffer, record
}

/// Navigation belongs to the board. A regular key can have only one service action.
public enum KeyAction: Codable, Equatable, Sendable {
    case ha(HABinding)
    case discord(DiscordBinding)
    case obs(OBSAction)
}

/// An entry inside a larger file has a field this version does not know.
/// Holds only the entry's position, never the field's name.
struct UnknownEntryField: Error {
    let codingPath: [any CodingKey]
}

private enum EntryField: String, CodingKey {
    case tile, kind, visible, child, action
}

/// Matches every key. A container keyed by `EntryField` would hide unknown ones.
private struct AnyField: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

extension Entry {
    /// Rejects unknown fields, including the separate action fields used before v3.
    public init(from decoder: any Decoder) throws {
        let stored = try decoder.container(keyedBy: AnyField.self).allKeys
        guard stored.allSatisfy({ EntryField(rawValue: $0.stringValue) != nil }) else {
            if decoder.codingPath.isEmpty { throw BoardError.invalidStructure }
            throw UnknownEntryField(codingPath: decoder.codingPath)
        }
        let fields = try decoder.container(keyedBy: EntryField.self)
        self.init(tile: try fields.decode(Tile.self, forKey: .tile),
                  kind: try fields.decode(KeyKind.self, forKey: .kind),
                  visible: try fields.decode(Bool.self, forKey: .visible))
        child = try fields.decodeIfPresent(UUID.self, forKey: .child)
        action = try fields.decodeIfPresent(KeyAction.self, forKey: .action)
    }

    public var ha: HABinding? {
        get { if case .ha(let binding) = action { binding } else { nil } }
        set { if newValue != nil || ha != nil { action = newValue.map(KeyAction.ha) } }
    }
    public var discord: DiscordBinding? {
        get { if case .discord(let binding) = action { binding } else { nil } }
        set { if newValue != nil || discord != nil { action = newValue.map(KeyAction.discord) } }
    }
    public var obs: OBSAction? {
        get { if case .obs(let binding) = action { binding } else { nil } }
        set { if newValue != nil || obs != nil { action = newValue.map(KeyAction.obs) } }
    }
}
