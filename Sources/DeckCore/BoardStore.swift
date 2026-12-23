import Foundation

/// v1 files are read only for migration. No previous lock visibility is inferred.
public struct BoardStore: Sendable {
    private struct File: Codable {
        let version: Int
        let board: Board
    }

    private let url: URL
    private let legacyURL: URL
    public init(url: URL) {
        self.url = url
        self.legacyURL = url.deletingLastPathComponent().appending(path: "layout.json")
    }

    public func load() throws -> Board {
        guard url.isFileURL, url != legacyURL else { throw DeckError.notAFileURL }
        var source = url
        source.removeAllCachedResourceValues()
        do {
            let meta = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard meta.isRegularFile == true, meta.isSymbolicLink != true,
                  let size = meta.fileSize, size <= 512 * 1024 else {
                throw DeckError.corruptData("Invalid board file")
            }
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: source))
            guard file.version == 2 else { throw DeckError.unsupportedVersion(file.version) }
            return try file.board.validated()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            let tiles = try LayoutStore(url: legacyURL).load().tiles(.normal)
            return Board(first: tiles)
        }
    }

    public func save(_ board: Board) throws {
        guard url.isFileURL, url != legacyURL else { throw DeckError.notAFileURL }
        let data = try JSONEncoder().encode(File(version: 2, board: board.validated()))
        guard data.count <= 512 * 1024 else { throw DeckError.corruptData("Board too large") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
