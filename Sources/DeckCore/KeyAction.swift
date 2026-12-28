import Foundation

public enum OBSAction: String, Codable, Sendable, CaseIterable {
    case launch, buffer, record
}

/// A climate preset as its own key. Valid only as the tap action of a regular key inside a
/// folder tagged with the same climate; the entry's title and visibility must match `item`.
public struct ClimatePreset: Codable, Equatable, Sendable {
    public var serverID: UUID
    public var climateID: String
    public var item: HAPreset

    public init(serverID: UUID, climateID: String, item: HAPreset) {
        self.serverID = serverID
        self.climateID = climateID
        self.item = item
    }
}

/// What a regular key does on tap or long press. `Board` checks which slot allows which action.
public enum KeyAction: Codable, Equatable, Sendable {
    case ha(HABinding)
    case discord(DiscordBinding)
    case obs(OBSAction)
    /// Opens a shared folder. Any number of keys may refer to the same one.
    case folder(UUID)
    case preset(ClimatePreset)
    case previousPage
    case nextPage
    /// Opens something on this Mac or sends a media key. Never runs while locked.
    case local(LocalAction)
    /// Refreshes account usage. Runs while locked only with its own permission.
    case quota(QuotaBinding)
    /// Runs a list from `Board.multis`. Any number of keys may share it. Never runs while locked.
    case multi(UUID)
}

/// An entry inside a larger file has a field this version does not know.
/// Holds only the entry's position, never the field's name.
struct UnknownEntryField: Error {
    let codingPath: [any CodingKey]
}

private enum EntryField: String, CodingKey {
    case tile, kind, visible, child, action, longAction, suppressDefaultLong, cancelOverride
    case display, serviceDisplay, serviceLocked, showStatus, importIssue, importDraft, appBackground, battery
    case homeStatusLocked, longHomeStatusLocked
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
        longAction = try fields.decodeIfPresent(KeyAction.self, forKey: .longAction)
        // Absent before v5.
        suppressDefaultLong = try fields.decodeIfPresent(Bool.self, forKey: .suppressDefaultLong) ?? false
        // Absent for keys that inherit the board's setting, and in v5 files from before it existed.
        cancelOverride = try fields.decodeIfPresent(Bool.self, forKey: .cancelOverride)
        // Absent for keys without a live value, and in v5 files from before they existed.
        do {
            display = try fields.decodeIfPresent(KeyDisplay.self, forKey: .display)
        } catch {
            // Foundation reports a fractional number for an integer without its position, and quotes
            // the number. Only the position of the display is kept.
            throw DecodingError.dataCorruptedError(forKey: .display, in: fields, debugDescription: "Invalid display")
        }
        // Absent in v5 files from before they existed. Kept nil, so loading such a file changes nothing.
        serviceDisplay = try fields.decodeIfPresent(ServiceDisplay.self, forKey: .serviceDisplay)
        serviceLocked = try fields.decodeIfPresent(Bool.self, forKey: .serviceLocked)
        importIssue = try fields.decodeIfPresent(ImportIssue.self, forKey: .importIssue)
        importDraft = try fields.decodeIfPresent(ImportDraft.self, forKey: .importDraft)
        showStatus = try fields.decodeIfPresent(Bool.self, forKey: .showStatus)
        do {
            appBackground = try fields.decodeIfPresent(AppBackground.self, forKey: .appBackground)
        } catch {
            throw DecodingError.dataCorruptedError(forKey: .appBackground, in: fields,
                                                   debugDescription: "Invalid app background")
        }
        battery = try fields.decodeIfPresent(BatteryRule.self, forKey: .battery)
        // Absent in v6 files from before they existed, which must not gain a permission.
        homeStatusLocked = try fields.decodeIfPresent(Bool.self, forKey: .homeStatusLocked) ?? false
        longHomeStatusLocked = try fields.decodeIfPresent(Bool.self, forKey: .longHomeStatusLocked) ?? false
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
