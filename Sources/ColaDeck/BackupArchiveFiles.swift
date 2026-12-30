import CryptoKit
import DeckCore
import Foundation
import SystemConfiguration

/// Names export folders for people browsing in Finder. A name is a label only:
/// trust and pruning rights still come from receipts in the private catalog.
enum BackupOrigin {
    /// Measured in the larger of the composed and decomposed forms. Some volumes
    /// decompose Hangul, tripling its size, and the whole component must fit 255 bytes.
    static let limit = 180
    private static let fallback = "Mac"

    static func computerName() -> String? { SCDynamicStoreCopyComputerName(nil, nil) as String? }

    /// Idempotent, so a stored value is valid exactly when this leaves it unchanged.
    static func sanitized(_ name: String?) -> String {
        let source = String((name ?? "").unicodeScalars.prefix(1024)).precomposedStringWithCanonicalMapping
        var clean = String.UnicodeScalarView()
        for scalar in source.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                if clean.last != " " { clean.append(" ") }
            case .format, .privateUse, .surrogate, .unassigned:
                continue
            default:
                if scalar.properties.isDefaultIgnorableCodePoint { continue }
                clean.append("/\\:*?\"<>|".unicodeScalars.contains(scalar) ? "-" : scalar)
            }
        }
        var result = "", size = 0
        for character in trimmed(String(clean).precomposedStringWithCanonicalMapping) {
            let text = String(character)
            size += max(text.utf8.count, text.decomposedStringWithCanonicalMapping.utf8.count)
            guard size <= limit else { break }
            result.append(character)
        }
        result = trimmed(result)
        return result.isEmpty ? fallback : result
    }

    /// `nil` is a record written before computer names were stored.
    static func folder(computer: String?, grid: DeckGrid, device: UUID) throws -> String {
        guard let computer else { return "ColaDeck-" + device.uuidString }
        // Compare bytes. String equality would accept a differently normalized value.
        guard computer.utf8.count <= limit, sanitized(computer).utf8.elementsEqual(computer.utf8) else {
            throw BackupArchiveError.storage
        }
        let model = switch grid {
        case .mk2: "MK.2"
        case .d200: "D200"
        }
        return "\(computer) - \(model) - \(device.uuidString)"
    }

    static func isComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255
            && !name.utf8.contains { $0 < 0x20 || $0 == 0x7F || $0 == UInt8(ascii: "/") }
    }

    private static func trimmed(_ text: String) -> String {
        func edge(_ scalar: Unicode.Scalar) -> Bool { scalar == " " || scalar == "." || scalar == "-" }
        var part = text.unicodeScalars[...]
        while let first = part.first, edge(first) { part.removeFirst() }
        while let last = part.last, edge(last) { part.removeLast() }
        return String(part)
    }
}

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

    private init(child: String, parent: Int32, create: Bool) throws {
        guard BackupOrigin.isComponent(child) else { throw BackupArchiveError.storage }
        if create {
            guard mkdirat(parent, child, 0o700) == 0 || errno == EEXIST else { throw BackupArchiveError.storage }
        }
        descriptor = openat(parent, child, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw BackupArchiveError.storage }
    }

    deinit { close(descriptor) }

    func device(_ id: UUID) throws -> BackupDirectory {
        try child("ColaDeck-" + id.uuidString, create: true)
    }

    /// Cleanup passes `create: false`, so a folder the user removed stays removed.
    func child(_ name: String, create: Bool) throws -> BackupDirectory {
        try BackupDirectory(child: name, parent: descriptor, create: create)
    }

    func lock() throws {
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw BackupArchiveError.storage }
    }

    func bytes(_ name: String, limit: Int = BackupDocument.limit) throws -> Data? {
        guard BackupOrigin.isComponent(name) else { throw BackupArchiveError.invalid }
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw BackupArchiveError.storage
        }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count == info.st_size
        else { throw BackupArchiveError.invalid }
        return data
    }

    /// The first bytes of a regular file of any size.
    func head(_ name: String, count: Int) throws -> Data? {
        guard BackupOrigin.isComponent(name) else { throw BackupArchiveError.invalid }
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw BackupArchiveError.storage
        }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw BackupArchiveError.invalid }
        return try handle.read(upToCount: count) ?? Data()
    }

    /// Every entry, hidden ones included. Throws rather than returning an incomplete list.
    func names() throws -> [String] {
        let copy = openat(descriptor, ".", O_DIRECTORY | O_RDONLY | O_CLOEXEC)
        guard copy >= 0 else { throw BackupArchiveError.storage }
        guard let stream = fdopendir(copy) else {
            close(copy)
            throw BackupArchiveError.storage
        }
        defer { closedir(stream) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw BackupArchiveError.storage }
                return result
            }
            let length = Int(entry.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: &entry.pointee.d_name) { Array($0.prefix(length)) }
            guard let name = String(bytes: bytes, encoding: .utf8), result.count < 100_000 else {
                throw BackupArchiveError.storage
            }
            if name != "." && name != ".." { result.append(name) }
        }
    }

    func write(_ data: Data, name: String, replace: Bool = false) throws {
        guard BackupOrigin.isComponent(name), data.count <= BackupDocument.limit else { throw BackupArchiveError.invalid }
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
