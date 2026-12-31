import CryptoKit
import Foundation

public enum BoardStoreError: LocalizedError, Equatable, Sendable {
    /// The file on disk is not the one the caller started from, or still needs `load()` to convert it.
    case conflict
    /// Written bytes could not be read back unchanged.
    case unverifiedWrite
    /// Symbolic links, folders and special files are never followed or replaced.
    case notRegularFile
    case tooLarge

    public var errorDescription: String? {
        switch self {
        case .conflict: "다른 곳에서 보드가 변경되었습니다. 다시 불러온 후 시도해 주세요."
        case .unverifiedWrite: "저장한 내용을 확인할 수 없어 변경하지 않았습니다."
        case .notRegularFile: "보드 파일이 일반 파일이 아니어서 사용할 수 없습니다."
        case .tooLarge: "보드가 허용된 크기를 넘었습니다."
        }
    }
}

/// Stores a board as v6 JSON. Older files are input only, and only `load()` converts them:
/// `board.json` v2 through v5 is replaced in place, and v1 `layout.json` is imported when there is
/// no `board.json` on MK.2. D200 uses only its marked v6 file. The v1 file itself is left untouched.
///
/// Edges worth knowing:
/// - A `board.json` that exists but cannot be used is an error, never a reason to import v1.
///   If it is deleted, however, a remaining `layout.json` is imported again.
/// - ColaDeck processes exclude each other with a folder lock. Other programs do not take it,
///   so the bytes are compared again right before the rename. A write that lands between
///   those two calls cannot be detected.
/// - Ordinary writes don't roll back after rename. A confirmed repair keeps the original
///   inode available to undo its exchange if verification fails without another write.
public struct BoardStore: Sendable {
    private struct Source {
        let url: URL
        let stored: StoredBoard
    }

    private struct Header: Decodable {
        let version: Int
    }

    /// For v6 files. Twice the v5 limit, so a v5 file of any accepted size has room for the page
    /// settings it gains.
    static let sizeLimit = 2 * v5SizeLimit

    /// Use the same representation and budget as writeStaged, including inline icon pixels.
    public static func fitsStorage(_ board: Board) -> Bool {
        guard let data = try? StoredBoard.encode(board) else { return false }
        return data.count <= sizeLimit
    }

    /// Converting a board from before v5 repeats the climate and title for every preset, so
    /// the result can be several times larger than its source.
    private static let v5SizeLimit = 8 * 1024 * 1024
    /// For v1 through v4, and for files whose version cannot be read or is not supported.
    private static let legacySizeLimit = 512 * 1024
    /// Serializes writers in this process, across all store values.
    private static let lock = NSLock()

    public let grid: DeckGrid
    private let url: URL
    private let legacyURL: URL
    /// Lets tests interfere at the last moment before the file is replaced.
    private let beforeCommit: @Sendable () throws -> Void

    public init(url: URL, grid: DeckGrid = .mk2) {
        self.init(url: url, grid: grid, beforeCommit: {})
    }

    init(url: URL, grid: DeckGrid = .mk2, beforeCommit: @escaping @Sendable () throws -> Void) {
        self.grid = grid
        self.url = url
        self.legacyURL = url.deletingLastPathComponent().appending(path: "layout.json")
        self.beforeCommit = beforeCommit
    }

    /// Returns the stored board, first converting an older file, or the model’s initial board if absent.
    /// Every failure is a `BoardMigrationFailure`.
    public func load() throws -> Board {
        do {
            try checkLocation()
        } catch {
            throw BoardMigrationFailure(.invalidLocation, .read)
        }
        guard let source = try readSource() else { return fresh }
        guard source.stored.version < StoredBoard.currentVersion else { return source.stored.board }
        return try migrate(from: source.stored.version)
    }

    /// Replaces any valid v6 board. Unreadable or unconverted files are never overwritten.
    public func save(_ board: Board) throws {
        try write(board, replacing: nil)
    }

    /// Saves only if the stored board, or the model’s initial board if absent, still equals `expected`.
    public func save(_ board: Board, replacing expected: Board) throws {
        try write(board, replacing: expected)
    }

    /// Recheck the clipboard source without converting a legacy file or writing anything.
    public func isCurrent(_ board: Board) throws -> Bool {
        try checkLocation()
        guard let stored = try readSource()?.stored else { return board == fresh }
        return stored.version == StoredBoard.currentVersion && stored.board == board
    }

    /// Only the board already saved as v6 in `board.json`, or nil if that file does not exist.
    /// Never looks at `layout.json`, converts an older file, supplies an initial board or writes anything.
    public func savedBoard() throws -> Board? {
        try checkLocation()
        guard let stored = try readBoardFile()?.stored else { return nil }
        guard stored.version == StoredBoard.currentVersion else {
            throw BoardMigrationFailure(.conflict, .read, version: stored.version)
        }
        return stored.board
    }

    /// Whether anything was ever saved here, including a damaged or an older file. The initial board that
    /// `load()` supplies does not count. Reads no contents and writes nothing.
    public var hasStoredFile: Bool {
        [url, grid == .mk2 ? legacyURL : url].contains { file in
            var info = stat()
            // A file that cannot be examined may still be there.
            return lstat(file.path(percentEncoded: false), &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
        }
    }

    // MARK: - Reading

    private var fresh: Board {
        Board(first: grid == .mk2 ? Layout.sample.tiles(.normal) : [], grid: grid)
    }

    private func checkLocation() throws {
        guard url.isFileURL, url != legacyURL else { throw DeckError.notAFileURL }
    }

    private static func sourceBytes(at url: URL, limit: Int) throws -> Data? {
        do {
            return try bytes(at: url, limit: limit)
        } catch {
            throw failure(error, at: .read)
        }
    }

    private func readBoardFile() throws -> Source? {
        guard let data = try Self.sourceBytes(at: url, limit: Self.sizeLimit) else { return nil }
        // Checked before converting anything.
        guard data.count <= Self.legacySizeLimit || data.count <= Self.limit(for: data) else {
            throw BoardMigrationFailure(.tooLarge, .read)
        }
        let stored = try StoredBoard(board: data)
        guard stored.board.grid == grid else {
            throw BoardMigrationFailure(.conflict, .read, version: stored.version)
        }
        return Source(url: url, stored: stored)
    }

    private func readSource() throws -> Source? {
        if let source = try readBoardFile() { return source }
        if grid == .mk2, let data = try Self.sourceBytes(at: legacyURL, limit: Self.legacySizeLimit) {
            return Source(url: legacyURL, stored: try StoredBoard(layout: data))
        }
        return nil
    }

    /// The limit for the version that `board.json` says it has.
    private static func limit(for data: Data) -> Int {
        switch (try? JSONDecoder().decode(Header.self, from: data))?.version {
        case StoredBoard.currentVersion: sizeLimit
        case 5: v5SizeLimit
        default: legacySizeLimit
        }
    }

    /// Returns nil only if the file does not exist. Never reads more than one byte past `limit`.
    /// `inspect` gets the still open descriptor, its status from before reading, and the contents.
    private static func bytes(
        at url: URL, limit: Int = BoardStore.sizeLimit,
        inspect: (Int32, stat, Data) throws -> Void = { _, _, _ in }
    ) throws -> Data? {
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            if code == ELOOP { throw BoardStoreError.notRegularFile }
            throw posixError(code)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw BoardStoreError.notRegularFile
        }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw BoardStoreError.tooLarge }
        try inspect(descriptor, info, data)
        return data
    }

    // MARK: - Migrating

    private func migrate(from knownVersion: Int) throws -> Board {
        var version = knownVersion
        var stage = BoardMigrationFailure.Stage.lock
        var backupVerified = false
        do {
            return try exclusively { folder in
                guard let source = try readSource() else { throw BoardStoreError.conflict }
                version = source.stored.version
                let board = source.stored.board
                // Another reader may have converted the file before this one got the lock.
                guard version < StoredBoard.currentVersion else { return board }

                stage = .backup
                let backup = try backUp(source, folder: folder)
                backupVerified = true

                stage = .staging
                let staged = try writeStaged(board)
                defer { try? FileManager.default.removeItem(at: staged.url) }

                stage = .commit
                try beforeCommit()
                guard try Self.bytes(at: source.url) == source.stored.data else {
                    throw BoardStoreError.conflict
                }
                // The backup may have been changed or removed since it was made.
                (stage, backupVerified) = (.backup, false)
                try Self.verifyBackup(at: backup, matches: source.stored.data)
                (stage, backupVerified) = (.commit, true)
                try commit(staged.url, replacing: source.url == url ? source.stored.data : nil)

                stage = .verify
                guard try Self.bytes(at: url) == staged.data else { throw BoardStoreError.unverifiedWrite }
                return board
            }
        } catch {
            throw Self.failure(error, at: stage, version: version, backupVerified: backupVerified)
        }
    }

    /// The name is derived from the contents, so retrying a failed migration reuses the backup
    /// instead of adding another. A file with that name but other contents is an error.
    private func backUp(_ source: Source, folder: Int32) throws -> URL {
        try preserve(source.stored.data, name: "\(source.url.lastPathComponent).v\(source.stored.version)", folder: folder)
    }

    private func preserve(_ data: Data, name: String, folder: Int32) throws -> URL {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let name = "\(name)-\(digest).backup"
        let backup = url.deletingLastPathComponent().appending(path: name)
        if try Self.bytes(at: backup) == nil {
            // Written elsewhere first, so a crash cannot leave a partial file under this name.
            let staged = temporaryURL()
            try Self.create(data, at: staged)
            defer { try? FileManager.default.removeItem(at: staged) }
            try Self.rename(staged, to: backup, flags: UInt32(RENAME_EXCL))
        }
        try Self.verifyBackup(at: backup, matches: data)
        // The backup's name must be on disk before the original can go away.
        guard fsync(folder) == 0 else { throw Self.posixError(errno) }
        return backup
    }

    /// Makes a matching backup private. A file that does not match, or that has other hard links,
    /// is not ours to change, so its permissions are left alone.
    private static func verifyBackup(at url: URL, matches data: Data) throws {
        let found = try bytes(at: url) { descriptor, info, contents in
            guard info.st_nlink == 1, contents == data else { throw BoardStoreError.unverifiedWrite }
            guard fchmod(descriptor, 0o600) == 0 else { throw posixError(errno) }
            // The name must still lead to the file that was just checked.
            var current = stat()
            guard lstat(url.path(percentEncoded: false), &current) == 0,
                  current.st_dev == info.st_dev, current.st_ino == info.st_ino, current.st_nlink == 1
            else { throw BoardStoreError.unverifiedWrite }
        }
        guard found != nil else { throw BoardStoreError.unverifiedWrite }
    }

    private static func failure(
        _ error: any Error, at stage: BoardMigrationFailure.Stage,
        version: Int? = nil, backupVerified: Bool = false
    ) -> BoardMigrationFailure {
        // Already specific. These come only from reading the source, before any backup.
        if let error = error as? BoardMigrationFailure { return error }
        let code: BoardMigrationFailure.Code = switch error as? BoardStoreError {
        case .conflict?: .conflict
        case .unverifiedWrite?: .unverified
        case .notRegularFile?: .notRegularFile
        case .tooLarge?: .tooLarge
        case nil: .ioFailed
        }
        return BoardMigrationFailure(code, stage, version: version, backupVerified: backupVerified)
    }

    // MARK: - Writing

    private func write(_ board: Board, replacing expected: Board?) throws {
        try checkLocation()
        guard board.grid == grid else { throw BoardStoreError.conflict }
        let board = try board.validated()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try exclusively { _ in
            let current = try readSource()?.stored
            if let current, current.version < StoredBoard.currentVersion { throw BoardStoreError.conflict }
            if let expected, (current?.board ?? fresh) != expected {
                throw BoardStoreError.conflict
            }
            let staged = try writeStaged(board)
            defer { try? FileManager.default.removeItem(at: staged.url) }
            try beforeCommit()
            try commit(staged.url, replacing: current?.data)
        }
    }

    /// Locks the folder, not the inode about to be replaced.
    private func exclusively<T>(_ body: (Int32) throws -> T) throws -> T {
        try Self.lock.withLock {
            let path = url.deletingLastPathComponent().path(percentEncoded: false)
            let folder = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard folder >= 0 else { throw Self.posixError(errno) }
            defer { _ = close(folder) }
            guard flock(folder, LOCK_EX | LOCK_NB) == 0 else { throw BoardStoreError.conflict }
            return try body(folder)
        }
    }

    private func temporaryURL() -> URL {
        url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    }

    /// Writes a complete v6 file next to the board, then reads it back and validates it.
    private func writeStaged(_ board: Board) throws -> (url: URL, data: Data) {
        guard board.grid == grid else { throw BoardStoreError.conflict }
        let data = try StoredBoard.encode(board)
        guard data.count <= Self.sizeLimit else { throw BoardStoreError.tooLarge }
        let staged = temporaryURL()
        try Self.create(data, at: staged)
        guard let reread = try? Self.bytes(at: staged),
              (try? StoredBoard(board: reread))?.board == board else {
            try? FileManager.default.removeItem(at: staged)
            throw BoardStoreError.unverifiedWrite
        }
        BoardRepair.recordProof(of: data, at: staged)
        return (staged, data)
    }

    /// Atomically moves a staged file into place if the board still has the given contents.
    private func commit(_ staged: URL, replacing old: Data?) throws {
        guard try Self.bytes(at: url) == old else { throw BoardStoreError.conflict }
        try Self.rename(staged, to: url, flags: old == nil ? UInt32(RENAME_EXCL) : 0)
    }

    private static func rename(_ source: URL, to destination: URL, flags: UInt32) throws {
        let from = source.path(percentEncoded: false), to = destination.path(percentEncoded: false)
        guard renamex_np(from, to, flags) == 0 else {
            let code = errno
            if code == EEXIST { throw BoardStoreError.conflict }
            throw posixError(code)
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

extension BoardStore {
    /// Inspection only. In particular, don't call load(), which could migrate a file.
    public func planRepair(
        from backup: Board, trusted: Bool, source: BoardRepair.Source? = nil, full: Bool = false
    ) throws -> BoardRepair {
        try checkLocation()
        let original = try damagedFile()
        return try BoardRepair.plan(
            original: original, backup: backup.forGrid(grid), trusted: trusted, source: source, full: full
        )
    }

    private func damagedFile() throws -> BoardRepair.Original {
        let file: URL
        let data: Data
        if let bytes = try Self.bytes(at: url) {
            file = url
            data = bytes
        } else if grid == .mk2, let bytes = try Self.bytes(at: legacyURL, limit: Self.legacySizeLimit) {
            file = legacyURL
            data = bytes
        } else {
            throw BoardStoreError.conflict
        }
        do {
            _ = try file == url ? StoredBoard(board: data) : StoredBoard(layout: data)
            throw BoardStoreError.conflict
        } catch let failure as BoardMigrationFailure {
            guard let version = failure.sourceVersion, ["damaged", "invalidContent"].contains(failure.code),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (root["version"] as? Int) == version else { throw failure }
            if file == url {
                let marker = (root["board"] as? [String: Any])?["grid"]
                guard grid == .mk2 ? marker == nil : (marker as? String) == grid.rawValue else {
                    throw BoardStoreError.conflict
                }
            }
            return BoardRepair.Original(url: file, data: data, proof: BoardRepair.proof(at: file),
                                        version: version, location: failure.location)
        }
    }

    /// Called only after confirmation. The caller keeps the editor stopped until this returns,
    /// then starts a new editing session without the damaged file in its history.
    public func applyRepair(_ plan: BoardRepair, check: () throws -> Void) throws -> Board {
        try checkLocation()
        guard let board = plan.board else { throw BoardStoreError.conflict }
        return try exclusively { folder in
            try check()
            let original = plan.original
            guard try damagedFile() == original else { throw BoardStoreError.conflict }
            let copy = try preserve(original.data, name: "\(original.url.lastPathComponent).damaged", folder: folder)
            let staged = try writeStaged(board.validated())
            var cleanup = true
            defer { if cleanup { try? FileManager.default.removeItem(at: staged.url) } }
            try beforeCommit()
            try Self.verifyBackup(at: copy, matches: original.data)
            guard try Self.bytes(at: staged.url) == staged.data,
                  BoardRepair.proof(at: original.url) == original.proof else { throw BoardStoreError.conflict }
            let swap = original.url == url
            try check()
            guard try Self.bytes(at: original.url) == original.data else { throw BoardStoreError.conflict }
            // v1 remains in layout.json. For board.json the original inode stays available
            // until we have re-read the replacement and rechecked the unlocked session.
            try Self.rename(staged.url, to: url, flags: UInt32(swap ? RENAME_SWAP : RENAME_EXCL))
            cleanup = false
            do {
                guard try Self.bytes(at: swap ? staged.url : legacyURL) == original.data,
                      let data = try Self.bytes(at: url), data == staged.data,
                      let loaded = try? StoredBoard(board: data), loaded.board == board else {
                    throw BoardStoreError.unverifiedWrite
                }
                try check()
                cleanup = swap
                return loaded.board
            } catch {
                // Never overwrite another writer's data. If rollback itself cannot run,
                // keep both the protected copy and the original inode.
                guard try Self.bytes(at: url) == staged.data,
                      try !swap || Self.bytes(at: staged.url) == original.data else {
                    throw BoardStoreError.conflict
                }
                try Self.rename(url, to: staged.url, flags: UInt32(swap ? RENAME_SWAP : RENAME_EXCL))
                cleanup = true
                throw error
            }
        }
    }
}
