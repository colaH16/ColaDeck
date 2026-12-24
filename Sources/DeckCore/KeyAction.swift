import Foundation

public enum OBSAction: String, Codable, Sendable, CaseIterable {
    case launch, buffer, saveReplay, record
}

/// Navigation belongs to the board. A regular key can have only one service action.
public enum KeyAction: Codable, Equatable, Sendable {
    case ha(HABinding)
    case discord(DiscordBinding)
    case obs(OBSAction)
}

extension CodingUserInfoKey {
    static let boardVersion = CodingUserInfoKey(rawValue: "ColaDeck.boardVersion")!
}

extension Entry {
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

    private enum Keys: CodingKey {
        case tile, kind, visible, child, action, ha, discord, launchOBS
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        self.init(tile: try values.decode(Tile.self, forKey: .tile),
                  kind: try values.decode(KeyKind.self, forKey: .kind),
                  visible: try values.decode(Bool.self, forKey: .visible))
        child = try values.decodeIfPresent(UUID.self, forKey: .child)
        if decoder.userInfo[.boardVersion] as? Int == 3 {
            guard !values.contains(.ha), !values.contains(.discord), !values.contains(.launchOBS)
            else { throw BoardError.invalidStructure }
            action = try values.decodeIfPresent(KeyAction.self, forKey: .action)
        } else {
            guard !values.contains(.action) else { throw BoardError.invalidStructure }
            let legacy: [KeyAction] = try [
                values.decodeIfPresent(HABinding.self, forKey: .ha).map(KeyAction.ha),
                values.decodeIfPresent(DiscordBinding.self, forKey: .discord).map(KeyAction.discord),
                values.decodeIfPresent(Bool.self, forKey: .launchOBS) == true ? .obs(.launch) : nil
            ].compactMap { $0 }
            guard legacy.count <= 1 else { throw BoardError.invalidStructure }
            action = legacy.first
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        try values.encode(tile, forKey: .tile)
        try values.encode(kind, forKey: .kind)
        try values.encode(visible, forKey: .visible)
        try values.encodeIfPresent(child, forKey: .child)
        if encoder.userInfo[.boardVersion] as? Int == 3 {
            try values.encodeIfPresent(action, forKey: .action)
        } else {
            switch action {
            case .ha(let binding): try values.encode(binding, forKey: .ha)
            case .discord(let binding): try values.encode(binding, forKey: .discord)
            case .obs(.launch): try values.encode(true, forKey: .launchOBS)
            case .obs: throw BoardError.invalidStructure
            case nil: break
            }
        }
    }
}
