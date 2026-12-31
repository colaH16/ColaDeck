import Foundation

/// Why a board could not be loaded. Safe to show or log: it never holds titles, IDs,
/// field names from the file, paths, or underlying error text.
public struct BoardMigrationFailure: Error, Sendable {
    /// `invalidLocation`, `notRegularFile`, `tooLarge`, `ioFailed`, `damaged`, `unsupportedVersion`,
    /// `unknownField`, `invalidContent`, `conflict` or `unverified`.
    public let code: String
    /// `read`, `decode`, `validate`, `lock`, `backup`, `staging`, `commit` or `verify`.
    public let stage: String
    public let sourceVersion: Int?
    /// Whether an exact copy of the source is known to exist next to the board.
    public let backupVerified: Bool
    /// Position in the file, such as `panels[0].slots[3]`.
    public let location: String?

    public init(code: String, stage: String, sourceVersion: Int?, backupVerified: Bool, location: String?) {
        self.code = code
        self.stage = stage
        self.sourceVersion = sourceVersion
        self.backupVerified = backupVerified
        self.location = location
    }
}

extension BoardMigrationFailure {
    enum Code: String {
        case invalidLocation, notRegularFile, tooLarge, ioFailed, damaged, unsupportedVersion
        case unknownField, invalidContent, conflict, unverified
    }

    enum Stage: String {
        case read, decode, validate, lock, backup, staging, commit, verify
    }

    init(_ code: Code, _ stage: Stage, version: Int? = nil, backupVerified: Bool = false, location: String? = nil) {
        self.init(code: code.rawValue, stage: stage.rawValue, sourceVersion: version,
                  backupVerified: backupVerified, location: location)
    }
}

/// A fully checked file of any supported version, with its board in current form.
struct StoredBoard {
    static let currentVersion = 6

    private struct Header: Decodable {
        let version: Int
    }

    /// The current shape, which also fits v5 without its page settings. The entries of v2 through v4
    /// are upgraded to it before decoding, and their folders and climate presets are converted by
    /// `Board` afterwards.
    private struct File: Codable {
        let version: Int
        let board: Board
    }

    let data: Data
    let version: Int
    let board: Board

    /// Reads `board.json`, v2 through v6. Converting a board from before v5 may create new folder IDs,
    /// so each read of the same old file can give a different board until it is saved as v6.
    init(board data: Data) throws {
        let version = try Self.version(of: data, supported: 2...Self.currentVersion)
        self.data = data
        self.version = version
        board = try Self.reporting(version) {
            let object = try JSONSerialization.jsonObject(with: data)
            let board = switch version {
            case Self.currentVersion: try Self.decoded(object, from: data, version: version)
            case 5: try Self.convertingV5(object, from: data)
            default: try Self.convertingLegacy(object, version: version)
            }
            return try Self.validated(board, version: version)
        }
    }

    /// Reads a v1 `layout.json`. Only the normal profile is imported, and every key starts
    /// hidden while locked, because v1 has no per-key permission to carry over.
    init(layout data: Data) throws {
        let version = try Self.version(of: data, supported: 1...1)
        self.data = data
        self.version = version
        board = try Self.reporting(version) {
            let document = try JSONDecoder().decode(LayoutStore.Document.self, from: data)
            try Self.requireKnownFields(JSONSerialization.jsonObject(with: data), in: document, version: version)
            return try Self.validated(Board(first: document.layout.tiles(.normal)), version: version)
        }
    }

    /// Always writes the current version. `board` must be validated.
    static func encode(_ board: Board) throws -> Data {
        try JSONEncoder().encode(File(version: currentVersion, board: board))
    }

    // MARK: - Checks

    /// Checked before anything else, since other versions may use a different schema.
    private static func version(of data: Data, supported: ClosedRange<Int>) throws -> Int {
        guard let version = try? JSONDecoder().decode(Header.self, from: data).version else {
            throw BoardMigrationFailure(.damaged, .decode)
        }
        guard supported.contains(version) else {
            throw BoardMigrationFailure(.unsupportedVersion, .decode, version: version)
        }
        return version
    }

    /// Decodes a file whose fields are all known. `object` is the same file as parsed JSON.
    private static func decoded(_ object: Any, from data: Data, version: Int) throws -> Board {
        let file = try JSONDecoder().decode(File.self, from: data)
        // Optional only for older versions. Without them it is unknown what may appear while locked.
        guard version < currentVersion || file.board.hasPageSettings else {
            throw BoardMigrationFailure(.damaged, .decode, version: version)
        }
        try requireKnownFields(object, in: file, version: version)
        return file.board
    }

    private static func serialized(_ object: Any, version: Int) throws -> Data {
        // Serializing an invalid object raises an uncatchable Objective-C exception.
        guard JSONSerialization.isValidJSONObject(object) else {
            throw BoardMigrationFailure(.damaged, .decode, version: version)
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// Reports the position of an object with other fields, but never their names.
    private static func require(
        _ fields: [String: Any], only known: Set<String>, version: Int, at location: String? = nil
    ) throws {
        guard known.isSuperset(of: fields.keys) else {
            throw BoardMigrationFailure(.unknownField, .decode, version: version, location: location)
        }
    }

    private static func validated(_ board: Board, version: Int) throws -> Board {
        var location: String?
        do {
            return try board.validated(location: &location)
        } catch {
            throw BoardMigrationFailure(.invalidContent, .validate, version: version, location: location)
        }
    }

    /// Checks the old tree by its own rules, then turns its private folders and embedded
    /// climate presets into shared folders.
    private static func importLegacyFolders(into board: inout Board, version: Int) throws {
        var location: String?
        do {
            try board.importLegacyFolders(location: &location)
        } catch {
            throw BoardMigrationFailure(.invalidContent, .validate, version: version, location: location)
        }
    }

    /// Every stored key must survive re-encoding, or a later save would silently drop it.
    private static func requireKnownFields(_ stored: Any, in value: some Encodable, version: Int) throws {
        let known = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        if let place = unknownField(in: stored, known: known) {
            throw BoardMigrationFailure(.unknownField, .decode, version: version,
                                        location: place.isEmpty ? nil : place.joined(separator: "."))
        }
    }

    /// Returns the position of the object with an unknown field. Names in it come only from
    /// keys that also exist in `known`, so an unknown name is never reported.
    private static func unknownField(
        in stored: Any, known: Any, name: String = "", at place: [String] = []
    ) -> [String]? {
        if let stored = stored as? [String: Any] {
            guard let known = known as? [String: Any] else { return place }
            for (key, value) in stored.sorted(by: { $0.key < $1.key }) {
                guard let match = known[key] else { return place }
                if let found = unknownField(in: value, known: match, name: key, at: place) { return found }
            }
        } else if let stored = stored as? [Any] {
            guard let known = known as? [Any], known.count == stored.count else { return place }
            for index in stored.indices {
                let item = place + ["\(name)[\(index)]"]
                if let found = unknownField(in: stored[index], known: known[index], name: name, at: item) {
                    return found
                }
            }
        }
        return nil
    }

    // MARK: - Converting v5

    /// v5 already has shared folders and preset keys, so it only gains page settings, and the permission
    /// to go on telling the Home Assistant states that its lock screen told.
    /// None of the rules for v2 through v4 apply to it.
    private static func convertingV5(_ object: Any, from data: Data) throws -> Board {
        try requireV5Fields(in: object)
        let board = try decoded(object, from: data, version: 5)
        return try addingPageSettings(to: board, version: 5)
    }

    private static func addingPageSettings(to input: Board, version: Int) throws -> Board {
        var board = input
        var location: String?
        do {
            try board.migratePageSettings(location: &location)
            return board
        } catch {
            throw BoardMigrationFailure(.invalidContent, .validate, version: version, location: location)
        }
    }

    /// The current decoder also knows fields that came after v5, so those are rejected here.
    /// Unexpected shapes are left for the decoder to reject.
    private static func requireV5Fields(in object: Any) throws {
        guard let root = object as? [String: Any], let board = root["board"] as? [String: Any] else { return }
        try require(board, only: ["pages", "normalStart", "lockedStart", "usesCommonTiming", "timing",
                                  "panels", "multis"], version: 5)
        let entryFields: Set<String> = [
            "tile", "kind", "visible", "child", "action", "longAction", "suppressDefaultLong", "cancelOverride",
            "display", "serviceDisplay", "serviceLocked", "showStatus",
        ]
        for (panelIndex, panel) in (board["panels"] as? [Any] ?? []).enumerated() {
            guard let panel = panel as? [String: Any] else { continue }
            try require(panel, only: ["id", "slots", "name", "source"], version: 5, at: "panels[\(panelIndex)]")
            for (slotIndex, entry) in (panel["slots"] as? [Any] ?? []).enumerated() {
                guard let entry = entry as? [String: Any] else { continue }
                let location = "panels[\(panelIndex)].slots[\(slotIndex)]"
                try require(entry, only: entryFields, version: 5, at: location)
                try requireUndirectedPower(in: entry, version: 5, at: location)
                // v5 local actions predate identity-bound launches and termination.
                for field in ["action", "longAction"] {
                    if let action = entry[field] as? [String: Any],
                       let local = action["local"] as? [String: Any],
                       let payload = local["_0"] as? [String: Any] {
                        try require(payload, only: ["app", "file", "folder", "url", "media", "shortcut"],
                                    version: 5, at: location)
                    }
                }
                if let tile = entry["tile"] as? [String: Any] {
                    try require(tile, only: ["title", "symbol", "colorIndex", "subtitle"], version: 5, at: location)
                }
            }
        }
    }

    /// Fixed power directions came with v6. `entry` must hold its actions in the shape used since v3.
    private static func requireUndirectedPower(in entry: [String: Any], version: Int, at location: String) throws {
        for field in ["action", "longAction"] {
            guard let action = entry[field] as? [String: Any], let ha = action["ha"] as? [String: Any],
                  let binding = ha["_0"] as? [String: Any], binding["target"] != nil else { continue }
            throw BoardMigrationFailure(.unknownField, .decode, version: version, location: location)
        }
    }

    // MARK: - Converting v2 through v4

    private static func convertingLegacy(_ source: Any, version: Int) throws -> Board {
        let object = try upgradingEntries(in: source, version: version)
        var board = try decoded(object, from: serialized(object, version: version), version: version)
        try importLegacyFolders(into: &board, version: version)
        return try addingPageSettings(to: board, version: version)
    }

    /// Brings the board and each key to the current shape. The current decoder also knows fields and actions
    /// that did not exist in old versions, so those are rejected here.
    /// Unexpected shapes are left for the decoder to reject.
    private static func upgradingEntries(in object: Any, version: Int) throws -> Any {
        let entryFields: Set<String> = version == 2
            ? ["tile", "kind", "visible", "child", "ha", "discord", "launchOBS"]
            : ["tile", "kind", "visible", "child", "action"]

        guard var root = object as? [String: Any],
              var board = root["board"] as? [String: Any] else { return object }
        try require(board, only: ["pages", "normalStart", "lockedStart", "panels"], version: version)
        // Boards from before this setting keep their old timing. Only new boards start with it on.
        // `timing` and `cancelOverride` stay absent, which means the current defaults here.
        board["usesCommonTiming"] = false
        guard var panels = board["panels"] as? [Any] else { return object }
        for panelIndex in panels.indices {
            guard var panel = panels[panelIndex] as? [String: Any] else { continue }
            try require(panel, only: ["id", "slots"], version: version, at: "panels[\(panelIndex)]")
            guard var slots = panel["slots"] as? [Any] else { continue }
            for slotIndex in slots.indices {
                guard let entry = slots[slotIndex] as? [String: Any] else { continue }
                let location = "panels[\(panelIndex)].slots[\(slotIndex)]"
                try require(entry, only: entryFields, version: version, at: location)
                if let tile = entry["tile"] as? [String: Any] {
                    try require(tile, only: ["title", "symbol", "colorIndex"], version: version, at: location)
                }
                if let action = entry["action"] as? [String: Any] {
                    try require(action, only: ["ha", "discord", "obs"], version: version, at: location)
                }
                switch version {
                case 2: slots[slotIndex] = try upgradingV2(entry: entry, location: location)
                case 3: slots[slotIndex] = upgradingV3(entry: entry)
                default: break
                }
                if let upgraded = slots[slotIndex] as? [String: Any] {
                    try requireUndirectedPower(in: upgraded, version: version, at: location)
                }
            }
            panel["slots"] = slots
            panels[panelIndex] = panel
        }
        board["panels"] = panels
        root["board"] = board
        return root
    }

    /// Renames the retired OBS action. Only its value changes, so unknown fields around it
    /// are still found and rejected, and separate keys stay separate.
    private static func upgradingV3(entry source: [String: Any]) -> [String: Any] {
        guard var action = source["action"] as? [String: Any],
              var obs = action["obs"] as? [String: Any],
              obs["_0"] as? String == "saveReplay" else { return source }
        var entry = source
        obs["_0"] = OBSAction.buffer.rawValue
        action["obs"] = obs
        entry["action"] = action
        return entry
    }

    /// Moves each v2 action field into the single `action` used since v3.
    private static func upgradingV2(entry source: [String: Any], location: String) throws -> [String: Any] {
        func failure(_ code: BoardMigrationFailure.Code, _ stage: BoardMigrationFailure.Stage) -> BoardMigrationFailure {
            BoardMigrationFailure(code, stage, version: 2, location: location)
        }
        var entry = source
        // In v2, null in an optional field means the same as leaving it out.
        for key in ["child", "ha", "discord", "launchOBS"] where entry[key] is NSNull {
            entry[key] = nil
        }
        var actions: [[String: Any]] = []
        if let value = entry.removeValue(forKey: "ha") {
            var binding = value
            if var fields = value as? [String: Any], fields["presetPositions"] is NSNull {
                fields["presetPositions"] = nil
                binding = fields
            }
            actions.append(["ha": ["_0": binding] as [String: Any]])
        }
        if let value = entry.removeValue(forKey: "discord") {
            actions.append(["discord": ["_0": value] as [String: Any]])
        }
        if let value = entry.removeValue(forKey: "launchOBS") {
            // `as? Bool` alone would also accept the numbers 0 and 1.
            guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(), let launches = value as? Bool else {
                throw failure(.damaged, .decode)
            }
            if launches { actions.append(["obs": ["_0": "launch"]]) }
        }
        guard actions.count <= 1 else { throw failure(.invalidContent, .validate) }
        if let action = actions.first { entry["action"] = action }
        return entry
    }

    // MARK: - Error reporting

    /// Replaces system errors, whose descriptions may quote the file, with fixed codes.
    private static func reporting<T>(_ version: Int, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as BoardMigrationFailure {
            throw error
        } catch let error as UnknownEntryField {
            throw BoardMigrationFailure(.unknownField, .decode, version: version, location: location(at: error.codingPath))
        } catch let error as DecodingError {
            throw BoardMigrationFailure(.damaged, .decode, version: version, location: location(of: error))
        } catch is DeckError {
            // `Layout` validates its tiles while decoding.
            throw BoardMigrationFailure(.invalidContent, .validate, version: version)
        } catch {
            throw BoardMigrationFailure(.damaged, .decode, version: version)
        }
    }

    private static func location(of error: DecodingError) -> String? {
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context),
             .keyNotFound(_, let context), .dataCorrupted(let context):
            return location(at: context.codingPath)
        @unknown default:
            return nil
        }
    }

    /// Keeps only positions and known list names from a coding path.
    private static func location(at path: [any CodingKey]) -> String? {
        let lists: Set = ["pages", "panels", "slots", "presets", "presetPositions", "normal", "locked",
                          "multis", "steps", "pageSettings"]
        var parts: [String] = []
        var name = "item"
        for key in path {
            if let index = key.intValue {
                parts.append("\(name)[\(index)]")
            } else {
                name = lists.contains(key.stringValue) ? key.stringValue : "item"
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ".")
    }
}
