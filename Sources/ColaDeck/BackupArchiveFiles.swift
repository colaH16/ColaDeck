import CryptoKit
import Foundation

/// Pin the directory while accessing its children. Only generated names are used
/// for writes. Neither a link nor a pre-existing foreign file can redirect an export.
final class BackupDirectory {
    private let descriptor: Int32

    init(_ url: URL, create: Bool = false) throws {
        guard url.isFileURL else { throw BackupArchiveError.storage }
        if create {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let original = url.path(percentEncoded: false)
        // The system temporary directory uses the macOS aliases /var and /tmp.
        let path = original.hasPrefix("/var/") || original.hasPrefix("/tmp/") ? "/private" + original : original
        descriptor = Darwin.open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw BackupArchiveError.storage }
    }

    private init(child: String, parent: Int32) throws {
        guard mkdirat(parent, child, 0o700) == 0 || errno == EEXIST else { throw BackupArchiveError.storage }
        descriptor = openat(parent, child, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw BackupArchiveError.storage }
    }

    deinit { close(descriptor) }

    func device(_ id: UUID) throws -> BackupDirectory {
        try BackupDirectory(child: "ColaDeck-" + id.uuidString, parent: descriptor)
    }

    func lock() throws {
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw BackupArchiveError.storage }
    }

    func bytes(_ name: String) throws -> Data? {
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw BackupArchiveError.storage
        }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let limit = BackupDocument.limit
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count == info.st_size
        else { throw BackupArchiveError.invalid }
        return data
    }

    func write(_ data: Data, name: String, replace: Bool = false) throws {
        guard data.count <= BackupDocument.limit else { throw BackupArchiveError.invalid }
        let temp = ".\(UUID().uuidString).tmp"
        let file = openat(descriptor, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw BackupArchiveError.storage }
        defer { unlinkat(descriptor, temp, 0) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard try bytes(temp) == data,
              renameatx_np(descriptor, temp, descriptor, name, replace ? 0 : UInt32(RENAME_EXCL)) == 0,
              try bytes(name) == data else { throw BackupArchiveError.storage }
    }

    /// A missing, replaced or unreadable file never authorizes deletion.
    func prune(_ name: String, digest: Data) throws {
        guard let data = try bytes(name), SHA256.hash(data: data).elementsEqual(digest) else { return }
        guard unlinkat(descriptor, name, 0) == 0 else { throw BackupArchiveError.storage }
    }
}
