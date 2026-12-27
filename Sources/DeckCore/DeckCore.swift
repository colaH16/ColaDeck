// DeckCore.swift
import Foundation

public enum Profile: String, Codable, CaseIterable, Sendable {
    case normal
    case locked
}

public enum DeckError: Error, Equatable, Sendable {
    case indexOutOfBounds(Int)
    case emptySource(Int)
    case occupiedDestination(Int)
    case invalidTitle
    case invalidSymbol
    /// Neither a caption nor an icon.
    case emptyTile
    case invalidColorIndex(Int)
    case invalidSlotCount(profile: Profile, count: Int)
    case unsupportedVersion(Int)
    case corruptData(String)
    case notAFileURL
}

extension DeckError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .indexOutOfBounds(let index):
            return "Slot index \(index) is out of bounds."
        case .emptySource(let index):
            return "Slot \(index) is empty and cannot be moved."
        case .occupiedDestination(let index):
            return "Slot \(index) is already occupied."
        case .invalidTitle:
            return "The title is too long, or missing where one is required."
        case .invalidSymbol:
            return "The symbol is not made of up to 64 ASCII letters, digits or dots, or missing where one is required."
        case .emptyTile:
            return "A key needs a caption or an icon."
        case .invalidColorIndex(let index):
            return "Color index \(index) is not in 0...5."
        case .invalidSlotCount(let profile, let count):
            return "Profile \(profile.rawValue) has \(count) slots instead of 15."
        case .unsupportedVersion(let version):
            return "Layout file version \(version) is not supported."
        case .corruptData(let reason):
            return "The layout file is corrupt: \(reason)"
        case .notAFileURL:
            return "The layout location must be a file URL."
        }
    }
}

/// A plain value. Its contents are validated whenever it enters a `Layout` or `Board`.
public struct Tile: Codable, Hashable, Sendable {
    public static let maxTitleBytes = 1024
    /// Empty for a key without a name. Files from before v5 always have one.
    public var title: String
    /// Empty for a key without an icon, which then needs a caption. Files from before v5 always have one.
    public var symbol: String
    public var colorIndex: Int
    /// An optional second caption with the same limits as the title. Stored since v5.
    public var subtitle: String? = nil
    public var appIcon: AppIcon? = nil

    public init(title: String, symbol: String, colorIndex: Int) {
        self.title = title
        self.symbol = symbol
        self.colorIndex = colorIndex
    }

    /// The first caption that is not blank, for naming things after a key. Nil if it has none.
    public var firstCaption: String? {
        [title, subtitle ?? ""].map(Self.trimmed).first { !$0.isEmpty }
    }

    /// Returns a copy with trimmed captions, or throws if any field is invalid or nothing would be left to see.
    /// A blank second caption becomes nil. It may also stand alone, and is then not moved to the first line.
    func validated() throws -> Tile {
        let first = Self.trimmed(title), second = Self.trimmed(subtitle ?? "")
        guard [first, second].allSatisfy({ $0.utf8.count <= Self.maxTitleBytes && $0.count <= 16 }) else {
            throw DeckError.invalidTitle
        }
        guard symbol.utf8.count <= 64, symbol.utf8.allSatisfy(Self.isSymbolByte) else {
            throw DeckError.invalidSymbol
        }
        guard (0...5).contains(colorIndex) else {
            throw DeckError.invalidColorIndex(colorIndex)
        }
        var tile = Tile(title: first, symbol: appIcon == nil ? symbol : "app.fill", colorIndex: colorIndex)
        tile.appIcon = appIcon
        tile.subtitle = second.isEmpty ? nil : second
        guard !tile.symbol.isEmpty || tile.firstCaption != nil else { throw DeckError.emptyTile }
        return tile
    }

    /// The rule from before v5, when every key had both a title and an icon.
    func legacyValidated() throws -> Tile {
        guard !Self.trimmed(title).isEmpty else { throw DeckError.invalidTitle }
        guard !symbol.isEmpty else { throw DeckError.invalidSymbol }
        return try validated()
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isSymbolByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "."):
            return true
        default:
            return false
        }
    }
}

/// Two independent 15-slot profiles. Every instance holds only valid tiles.
public struct Layout: Codable, Equatable, Sendable {
    private static let slotCount = 15

    private var normal: [Tile?]
    private var locked: [Tile?]

    private enum CodingKeys: String, CodingKey {
        case normal
        case locked
    }

    public static let sample: Layout = {
        var normal = [Tile?](repeating: nil, count: slotCount)
        normal[0] = Tile(title: "음소거", symbol: "mic.slash.fill", colorIndex: 0)
        normal[1] = Tile(title: "녹화", symbol: "record.circle", colorIndex: 1)
        normal[2] = Tile(title: "사용량", symbol: "chart.bar.fill", colorIndex: 2)
        normal[5] = Tile(title: "에어컨", symbol: "air.conditioner.horizontal.fill", colorIndex: 3)
        normal[6] = Tile(title: "선풍기", symbol: "fan.fill", colorIndex: 4)

        var locked = [Tile?](repeating: nil, count: slotCount)
        locked[0] = Tile(title: "에어컨", symbol: "air.conditioner.horizontal.fill", colorIndex: 3)
        locked[1] = Tile(title: "선풍기", symbol: "fan.fill", colorIndex: 4)

        return Layout(uncheckedNormal: normal, locked: locked)
    }()

    private init(uncheckedNormal normal: [Tile?], locked: [Tile?]) {
        self.normal = normal
        self.locked = locked
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let normal = try container.decode([Tile?].self, forKey: .normal)
        let locked = try container.decode([Tile?].self, forKey: .locked)
        self.normal = try Self.validated(normal, profile: .normal)
        self.locked = try Self.validated(locked, profile: .locked)
    }

    /// Always returns exactly 15 slots; empty slots are `nil`.
    public func tiles(_ profile: Profile) -> [Tile?] {
        self[profile]
    }

    /// Replaces a slot, or clears it when `tile` is `nil`.
    /// The layout is unchanged if this throws.
    public mutating func set(_ tile: Tile?, at index: Int, in profile: Profile) throws {
        try Self.checkBounds(index)
        let validTile = try tile.map(Self.singleCaption)
        self[profile][index] = validTile
    }

    /// Moves an occupied slot into an empty slot of the same profile.
    /// The layout is unchanged if this throws.
    public mutating func move(
        from source: Int,
        to destination: Int,
        in profile: Profile
    ) throws {
        try Self.checkBounds(source)
        try Self.checkBounds(destination)

        var slots = self[profile]
        guard let tile = slots[source] else {
            throw DeckError.emptySource(source)
        }
        guard slots[destination] == nil else {
            throw DeckError.occupiedDestination(destination)
        }
        slots[destination] = tile
        slots[source] = nil
        self[profile] = slots
    }

    fileprivate func validated() throws -> Layout {
        Layout(
            uncheckedNormal: try Self.validated(normal, profile: .normal),
            locked: try Self.validated(locked, profile: .locked)
        )
    }

    private subscript(profile: Profile) -> [Tile?] {
        get {
            switch profile {
            case .normal: return normal
            case .locked: return locked
            }
        }
        set {
            switch profile {
            case .normal: normal = newValue
            case .locked: locked = newValue
            }
        }
    }

    private static func checkBounds(_ index: Int) throws {
        guard index >= 0, index < slotCount else {
            throw DeckError.indexOutOfBounds(index)
        }
    }

    private static func validated(_ slots: [Tile?], profile: Profile) throws -> [Tile?] {
        guard slots.count == slotCount else {
            throw DeckError.invalidSlotCount(profile: profile, count: slots.count)
        }
        return try slots.map { try $0.map(singleCaption) }
    }

    /// Remove newer fields so the v1 importer reports them as unknown.
    private static func singleCaption(_ tile: Tile) throws -> Tile {
        var tile = tile
        tile.subtitle = nil
        tile.appIcon = nil
        return try tile.legacyValidated()
    }
}

/// Stores a layout as versioned JSON at a file URL.
public struct LayoutStore: Sendable {
    private static let currentVersion = 1

    private struct Header: Decodable {
        let version: Int
    }

    /// Also decoded by board migration, which reads the file itself.
    struct Document: Codable {
        let version: Int
        let layout: Layout
    }

    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Returns the sample only when the file does not exist.
    /// Unreadable or invalid files throw. This method never writes.
    public func load() throws -> Layout {
        guard url.isFileURL else { throw DeckError.notAFileURL }

        let data: Data
        do {
            var currentURL = url
            currentURL.removeAllCachedResourceValues()
            let info = try currentURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, size <= 512 * 1024 else {
                throw DeckError.corruptData("Expected a regular layout file up to 512 KiB.")
            }
            data = try Data(contentsOf: url)
        } catch let error as CocoaError
            where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .sample
        }

        do {
            let decoder = JSONDecoder()
            // Check the version first: other versions may use a different schema.
            let header = try decoder.decode(Header.self, from: data)
            guard header.version == Self.currentVersion else {
                throw DeckError.unsupportedVersion(header.version)
            }
            return try decoder.decode(Document.self, from: data).layout
        } catch let error as DeckError {
            throw error
        } catch {
            throw DeckError.corruptData(String(describing: error))
        }
    }

    /// Validates and encodes before touching the disk, then replaces the file
    /// atomically so that a failed save leaves the previous file in place.
    public func save(_ layout: Layout) throws {
        guard url.isFileURL else { throw DeckError.notAFileURL }

        let document = Document(
            version: Self.currentVersion,
            layout: try layout.validated()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}
