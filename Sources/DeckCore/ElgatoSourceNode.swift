import Foundation

/// An open file or folder. Children are opened relative to it and links are never followed, so
/// renaming or replacing a parent cannot redirect a read.
final class ElgatoSourceNode {
    private static let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    private static let nameLimit = 4096

    private let descriptor: Int32
    private let info: stat

    var isFolder: Bool { info.st_mode & S_IFMT == S_IFDIR }
    var isFile: Bool { info.st_mode & S_IFMT == S_IFREG }
    var isSingleFile: Bool { isFile && info.st_nlink == 1 }
    var size: Int { Int(info.st_size) }

    private init(_ descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            _ = close(descriptor)
            throw ElgatoSourceError.unreadable
        }
        self.descriptor = descriptor
        self.info = info
    }

    deinit {
        _ = close(descriptor)
    }

    /// Returns nil if nothing exists there.
    static func at(_ url: URL) throws -> ElgatoSourceNode? {
        guard url.isFileURL else { throw ElgatoSourceError.unsupported }
        var path = url.standardizedFileURL.path(percentEncoded: false)
        // A trailing slash would make open() follow a link despite O_NOFOLLOW.
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return try node(open(path, flags))
    }

    /// `name` is a single path component. Returns nil if nothing exists there.
    func child(_ name: String) throws -> ElgatoSourceNode? {
        defer { withExtendedLifetime(self) {} }
        return try Self.node(openat(descriptor, name, Self.flags))
    }

    private static func node(_ descriptor: Int32) throws -> ElgatoSourceNode? {
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT: return nil
            case ELOOP: throw ElgatoSourceError.unsafeItem
            default: throw ElgatoSourceError.unreadable
            }
        }
        return try ElgatoSourceNode(descriptor)
    }

    func requireFolder() throws {
        guard isFolder else { throw ElgatoSourceError.unsafeItem }
    }

    /// Names in this folder only, in no particular order.
    func names() throws -> [String] {
        defer { withExtendedLifetime(self) {} }
        // The stream takes over its descriptor and moves the offset, so it gets its own.
        let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw ElgatoSourceError.unreadable }
        guard let stream = fdopendir(copy) else {
            _ = close(copy)
            throw ElgatoSourceError.unreadable
        }
        defer { _ = closedir(stream) }
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name) else {
            throw ElgatoSourceError.unreadable
        }

        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw ElgatoSourceError.unreadable }
                return names
            }
            // Records are shorter than `dirent`, so only the used part of the name is read.
            let bytes = UnsafeRawBufferPointer(
                start: UnsafeRawPointer(entry) + nameOffset, count: Int(entry.pointee.d_namlen)
            )
            let name = String(decoding: bytes, as: UTF8.self)
            if name == "." || name == ".." { continue }
            guard names.count < Self.nameLimit else { throw ElgatoSourceError.tooLarge }
            names.append(name)
        }
    }

    /// The whole file. Callers check `size` against a limit first.
    func contents() throws -> Data {
        defer { withExtendedLifetime(self) {} }
        let data = Data(try bytes(at: 0, count: size))
        var now = stat()
        guard fstat(descriptor, &now) == 0 else { throw ElgatoSourceError.unreadable }
        guard now.st_size == info.st_size,
              now.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              now.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
        else { throw ElgatoSourceError.changed }
        return data
    }

    func bytes(at offset: Int, count: Int) throws -> [UInt8] {
        defer { withExtendedLifetime(self) {} }
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let got = bytes.withUnsafeMutableBytes { buffer in
                pread(descriptor, buffer.baseAddress! + done, count - done, off_t(offset + done))
            }
            if got < 0, errno == EINTR { continue }
            guard got >= 0 else { throw ElgatoSourceError.unreadable }
            guard got > 0 else { throw ElgatoSourceError.changed }
            done += got
        }
        return bytes
    }
}
