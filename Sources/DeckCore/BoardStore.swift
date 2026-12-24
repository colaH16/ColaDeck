import Foundation

public enum BoardStoreError: LocalizedError, Equatable, Sendable {
    /// The file on disk is not the one the caller started from.
    case conflict
    /// Written bytes could not be read back unchanged.
    case unverifiedWrite

    public var errorDescription: String? {
        switch self {
        case .conflict: "다른 곳에서 보드가 변경되었습니다. 다시 불러온 후 시도해 주세요."
        case .unverifiedWrite: "저장한 내용을 확인할 수 없어 변경하지 않았습니다."
        }
    }
}

/// v1 files are read only for migration. No previous lock visibility is inferred.
/// v2 files stay v2 until a board needs v3, and v3 files are never downgraded.
public struct BoardStore: Sendable {
    private struct Header: Decodable {
        let version: Int
    }

    private struct File: Codable {
        let version: Int
        let board: Board
    }

    private struct Snapshot {
        let data: Data
        let version: Int
        let board: Board
    }

    private static let sizeLimit = 512 * 1024
    /// Serializes writers in this process, across all store values.
    private static let lock = NSLock()

    private let url: URL
    private let legacyURL: URL

    public init(url: URL) {
        self.url = url
        self.legacyURL = url.deletingLastPathComponent().appending(path: "layout.json")
    }

    public func load() throws -> Board {
        try checkLocation()
        return try snapshot()?.board ?? legacyBoard()
    }

    /// Used before committing a draft so the editor can explain the first migration.
    public func usesV3() throws -> Bool {
        try checkLocation()
        guard let data = try Self.bytes(at: url) else { return false }
        return try JSONDecoder().decode(Header.self, from: data).version == 3
    }

    /// Replaces any valid stored board. Unreadable or unsupported files are never overwritten.
    public func save(_ board: Board) throws {
        try write(board, replacing: nil)
    }

    /// Saves only if the stored board, or its v1 fallback, still equals `expected`.
    public func save(_ board: Board, replacing expected: Board) throws {
        try write(board, replacing: expected)
    }

    // MARK: - Reading

    private func checkLocation() throws {
        guard url.isFileURL, url != legacyURL else { throw DeckError.notAFileURL }
    }

    private func legacyBoard() throws -> Board {
        Board(first: try LayoutStore(url: legacyURL).load().tiles(.normal))
    }

    private func snapshot() throws -> Snapshot? {
        guard let data = try Self.bytes(at: url) else { return nil }
        return try Self.decode(data)
    }

    /// Returns nil only if the file does not exist. Symlinks and special files are rejected.
    private static func bytes(at url: URL) throws -> Data? {
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            if code == ELOOP { throw DeckError.corruptData("Invalid board file") }
            throw posixError(code)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw DeckError.corruptData("Invalid board file")
        }
        let data = try handle.read(upToCount: sizeLimit + 1) ?? Data()
        guard data.count <= sizeLimit else { throw DeckError.corruptData("Board too large") }
        return data
    }

    private static func decode(_ data: Data) throws -> Snapshot {
        let version = try JSONDecoder().decode(Header.self, from: data).version
        guard version == 2 || version == 3 else { throw DeckError.unsupportedVersion(version) }
        let decoder = JSONDecoder()
        decoder.userInfo[.boardVersion] = version
        let file = try decoder.decode(File.self, from: data)
        let stored = try JSONSerialization.jsonObject(with: data)
        let known = try JSONSerialization.jsonObject(with: encode(file))
        guard covers(known, stored, version: version) else {
            throw DeckError.corruptData("Unknown board field")
        }
        return Snapshot(data: data, version: version, board: try file.board.validated())
    }

    private static func encode(_ file: File) throws -> Data {
        let encoder = JSONEncoder()
        encoder.userInfo[.boardVersion] = file.version
        return try encoder.encode(file)
    }

    /// Every stored key must survive re-encoding, or a later save would silently drop it.
    /// In v2, nulls and `launchOBS: false` carry no information and may disappear.
    private static func covers(_ known: Any, _ stored: Any, version: Int) -> Bool {
        if let stored = stored as? [String: Any] {
            guard let known = known as? [String: Any] else { return false }
            return stored.allSatisfy { key, value in
                if let match = known[key] { return covers(match, value, version: version) }
                return version == 2
                    && (value is NSNull || (key == "launchOBS" && (value as? Bool) == false))
            }
        }
        if let stored = stored as? [Any] {
            guard let known = known as? [Any], known.count == stored.count else { return false }
            return zip(known, stored).allSatisfy { covers($0, $1, version: version) }
        }
        return true
    }

    // MARK: - Writing

    private func write(_ board: Board, replacing expected: Board?) throws {
        try checkLocation()
        let board = try board.validated()
        try Self.lock.withLock {
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Lock the directory, not the inode about to be replaced. Older writers do
            // not cooperate, so also compare the bytes immediately before rename.
            let directory = open(folder.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directory >= 0 else { throw Self.posixError(errno) }
            defer { _ = close(directory) }
            guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw BoardStoreError.conflict }
            let current = try snapshot()
            if let expected {
                let stored = try current?.board ?? legacyBoard()
                guard stored == expected else {
                    throw BoardStoreError.conflict
                }
            }

            let version = board.requiresV3 ? 3 : (current?.version ?? 2)
            let data = try Self.encode(File(version: version, board: board))
            guard data.count <= Self.sizeLimit else { throw DeckError.corruptData("Board too large") }
            guard try Self.decode(data).board == board else { throw BoardStoreError.unverifiedWrite }

            let name = url.lastPathComponent
            let staged = folder.appending(path: ".\(name).\(UUID().uuidString).tmp")
            try Self.create(data, at: staged)
            defer { try? FileManager.default.removeItem(at: staged) }

            if let current, current.version < version {
                let backup = folder.appending(path: "\(name).v\(current.version)-\(UUID().uuidString).backup")
                try Self.create(current.data, at: backup)
            }
            // Catches other processes that wrote after the snapshot was taken.
            guard try Self.bytes(at: url) == current?.data else { throw BoardStoreError.conflict }
            let flags = current == nil ? UInt32(RENAME_EXCL) : 0
            guard renamex_np(staged.path(percentEncoded: false), url.path(percentEncoded: false), flags) == 0 else {
                throw Self.posixError(errno)
            }
        }
    }

    /// Creates a private file, never replacing an existing one, and verifies its contents.
    private static func create(_ data: Data, at url: URL) throws {
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let descriptor = open(url.path(percentEncoded: false), flags, 0o600)
        guard descriptor >= 0 else { throw posixError(errno) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard try bytes(at: url) == data else { throw BoardStoreError.unverifiedWrite }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
