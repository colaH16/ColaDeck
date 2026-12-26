import Foundation
import UniformTypeIdentifiers

extension ElgatoImport {
    /// Text from a profile, made safe to show.
    enum Text {
        /// One line without control or invisible formatting characters, shortened to `limit`.
        /// Bounding the scalars keeps piled-up combining marks within the byte limits of `Tile`.
        static func clean(_ text: String, limit: Int) -> String {
            var scalars = String.UnicodeScalarView()
            for scalar in text.unicodeScalars.prefix(200) {
                switch scalar.properties.generalCategory {
                case .control, .spaceSeparator, .lineSeparator, .paragraphSeparator: scalars.append(" ")
                case .format, .privateUse, .surrogate, .unassigned:
                    if scalar == joiner { scalars.append(scalar) }
                default: scalars.append(scalar)
                }
            }
            let line = String(scalars).split(separator: " ").joined(separator: " ")
            return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
        }

        /// Whether a path looks like what it is, so that approving it means something.
        static func isPlain(_ text: String) -> Bool {
            text.unicodeScalars.allSatisfy { scalar in
                switch scalar.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: false
                case .format: scalar == joiner
                default: true
                }
            }
        }

        /// Holds emoji such as families together.
        private static let joiner: Unicode.Scalar = "\u{200D}"
    }

    /// Follows the rules a key press applies later, which stay the ones that count.
    enum PathKind: Sendable {
        case app, file, folder

        /// Files that run code, install something or redirect elsewhere.
        private static let blocked: Set<String> = [
            "app", "command", "tool", "sh", "bash", "zsh", "csh", "ksh", "fish", "py", "pyw", "pyc", "rb", "pl",
            "php", "js", "jar", "jnlp", "scpt", "scptd", "applescript", "workflow", "action", "shortcut", "terminal",
            "pkg", "mpkg", "mobileconfig", "webloc", "inetloc", "fileloc", "ftploc", "afploc", "url", "exe", "bat",
            "cmd", "ps1", "dylib", "osax", "saver", "prefpane"
        ]
        private static let blockedTypes: [UTType] = [
            .executable, .script, .internetLocation, .aliasFile, .symbolicLink
        ]

        /// Reads only metadata, never contents. `path` must be absolute and already checked.
        static func inspect(_ path: String) -> PathKind? {
            var text = path
            while text.count > 1, text.hasSuffix("/") { text.removeLast() }
            guard !mayMount(text), let leaf = fileMode(text), let real = realPath(text), !mayMount(real),
                  let mode = fileMode(real), access(real, R_OK) == 0 else { return nil }
            let isFolder = mode & S_IFMT == S_IFDIR
            let url = URL(fileURLWithPath: real, isDirectory: isFolder)
            let suffix = url.pathExtension.lowercased()
            if isFolder, suffix == "app" { return .app }

            // Only an app may be a link, as Safari is on some systems.
            guard leaf & S_IFMT != S_IFLNK, let values = try? url.resourceValues(
                forKeys: [.isAliasFileKey, .isPackageKey, .contentTypeKey]
            ), values.isAliasFile != true else { return nil }
            if isFolder { return values.isPackage != true && access(real, X_OK) == 0 ? .folder : nil }
            guard mode & S_IFMT == S_IFREG, mode & 0o111 == 0, !blocked.contains(suffix),
                  let type = values.contentType, !blockedTypes.contains(where: { type.conforms(to: $0) })
            else { return nil }
            return .file
        }

        /// Merely looking at a path in these folders can make macOS contact the server it names.
        private static func mayMount(_ path: String) -> Bool {
            let path = path.lowercased() + "/"
            return ["/net/", "/network/", "/home/"].contains {
                path.hasPrefix($0) || path.hasPrefix("/system/volumes/data" + $0)
            }
        }

        private static func fileMode(_ path: String) -> mode_t? {
            var info = stat()
            return lstat(path, &info) == 0 ? info.st_mode : nil
        }

        private static func realPath(_ path: String) -> String? {
            guard let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            return String(cString: real)
        }
    }
}
