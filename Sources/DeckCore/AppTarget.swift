import AppKit
import CryptoKit
import Security

/// The application confirmed for a key or list step. A path or a bundle identifier alone
/// is insufficient: a different copy can later appear at the same location.
public struct AppTarget: Codable, Hashable, Sendable {
    public let path: String
    public let bundleID: String
    public let identity: String
    public let resolvedPath: String
    public let isWebApp: Bool

    public init(path: String, bundleID: String, identity: String, resolvedPath: String? = nil, isWebApp: Bool = false) {
        self.path = path
        self.bundleID = bundleID
        self.identity = identity
        self.resolvedPath = resolvedPath ?? path
        self.isWebApp = isWebApp
    }

    /// Syntax only. Board decoding must not look up, launch or rescan applications.
    public var isValid: Bool {
        Self.validPath(path) && Self.validPath(resolvedPath) && ShortcutTarget.validBundleID(bundleID)
            && !identity.isEmpty && identity.utf8.count <= 128
            && identity.utf8.allSatisfy { (33...126).contains($0) }
            // A forged flag must not bypass the UUID check or disguise a web identity as an app.
            && (isWebApp ? Self.webUUID(bundleID) != nil && identity != Self.webVersion
                         : !bundleID.hasPrefix(Self.webPrefix) && !identity.hasPrefix(Self.webVersion))
    }

    public func matchesDisk() -> Bool {
        // Build 18 pinned the exact plist bytes. Never infer consent for a changed
        // manifest from that opaque digest, even if the path and UUID still match.
        isValid && Self.inspect(path, legacyWebDigest: isWebApp && !identity.hasPrefix(Self.webVersion)) == self
    }

    /// Proposals only. Never pick an app by name, launch anything, or crawl the disk.
    public static func candidates(forBundleID id: String) -> [AppTarget] {
        guard ShortcutTarget.validBundleID(id) else { return [] }
        let urls = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
        var seen = Set<String>()
        var matches: [AppTarget] = []
        for url in urls where url.isFileURL && !Task.isCancelled {
            guard let candidate = inspect(url.path), candidate.bundleID == id,
                  seen.insert(candidate.resolvedPath).inserted else { continue }
            matches.append(candidate)
        }
        return matches.sorted { $0.path < $1.path }
    }

    /// Read fresh metadata rather than trusting a Bundle cached before an app was replaced.
    public static func inspect(_ path: String) -> AppTarget? {
        inspect(path, legacyWebDigest: false)
    }

    private static func inspect(_ path: String, legacyWebDigest: Bool) -> AppTarget? {
        let path = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard validPath(path), let real = canonical(path), validPath(real),
              let root = attributes(real, type: S_IFDIR), access(real, R_OK) == 0 else { return nil }
        let url = URL(fileURLWithPath: real, isDirectory: true)
        guard let values = try? url.resourceValues(forKeys: [.isAliasFileKey]), values.isAliasFile != true,
              let infoPath = infoLocation(real),
              let file = attributes(infoPath, type: S_IFREG), file.st_size > 0, file.st_size <= 4 * 1024 * 1024,
              let data = try? Data(contentsOf: URL(fileURLWithPath: infoPath)),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = info["CFBundleIdentifier"] as? String, ShortcutTarget.validBundleID(id) else { return nil }

        // Keep an identity across a rename but require fresh confirmation after replacement.
        // The saved layout never needs the web manifest or start address.
        let web = info["LSTemplateApplication"] != nil || id.hasPrefix(webPrefix)
        let metadata: Data
        if web {
            guard validWebTemplate(info, id: id), infoPath == real + "/Contents/Info.plist",
                  !FileManager.default.fileExists(atPath: real + "/Contents/MacOS"),
                  validSeal(url) else { return nil }
            if legacyWebDigest {
                metadata = data
            } else {
                guard let stable = webMetadata(info) else { return nil }
                metadata = stable
            }
        } else {
            metadata = data
        }
        var digest = SHA256()
        digest.update(data: metadata)
        digest.update(data: Data("\(root.st_ino):\(root.st_birthtimespec.tv_sec):\(root.st_birthtimespec.tv_nsec)".utf8))
        if !web {
            if let type = info["CFBundlePackageType"] as? String, type != "APPL" && type != "FNDR" { return nil }
            guard let executable = info["CFBundleExecutable"] as? String,
                  !executable.isEmpty, !executable.contains("/"), !executable.contains("\0"),
                  let (binary, code) = executableInside(url), binary.lastPathComponent == executable else { return nil }
            digest.update(data: Data("\(code.st_ino):\(code.st_size):\(code.st_mtimespec.tv_sec):\(code.st_mtimespec.tv_nsec)".utf8))
        }
        let prefix = web && !legacyWebDigest ? webVersion : ""
        return AppTarget(path: path, bundleID: id, identity: prefix + Data(digest.finalize()).base64EncodedString(),
                         resolvedPath: real, isWebApp: web)
    }

    /// Keep the path-only behavior of keys created before app identities were stored,
    /// as well as shortcuts and legacy multi steps. Those never had a web app identity.
    public static func ordinaryApplication(at path: String) -> URL? {
        guard !path.utf8.contains(0), let real = canonical(path),
              attributes(real, type: S_IFDIR) != nil, access(real, R_OK) == 0 else { return nil }
        let url = URL(fileURLWithPath: real, isDirectory: true)
        guard url.pathExtension.lowercased() == "app",
              let values = try? url.resourceValues(forKeys: [.isAliasFileKey]), values.isAliasFile != true,
              executableInside(url) != nil else { return nil }
        if let type = Bundle(url: url)?.infoDictionary?["CFBundlePackageType"] as? String,
           type != "APPL" && type != "FNDR" { return nil }
        return url
    }

    private static func executableInside(_ url: URL) -> (URL, stat)? {
        guard let binary = Bundle(url: url)?.executableURL,
              let resolved = canonical(binary.path), resolved.hasPrefix(url.path + "/"),
              let code = attributes(resolved, type: S_IFREG), access(resolved, X_OK) == 0 else { return nil }
        return (binary, code)
    }

    private static func infoLocation(_ root: String) -> String? {
        // An iPhone/iPad app installed on this Mac can have its actual bundle in Wrapper.
        // Bind to its outer app, never to an arbitrary target of the WrappedBundle link.
        for suffix in ["/Contents/Info.plist", "/WrappedBundle/Info.plist"] {
            if let path = canonical(root + suffix), path.hasPrefix(root + "/") { return path }
        }
        return nil
    }

    private static let webVersion = "web2:"

    /// Ignore serialization order/format and refreshable presentation fields only.
    /// Keep all URLs (including the entire start URL), scope, template, and unknown keys.
    /// The unmodified bundle must still pass strict signature validation on every check.
    private static func webMetadata(_ info: [String: Any]) -> Data? {
        guard var manifest = info["Manifest"] as? [String: Any] else { return nil }
        var stable = info
        for key in ["name", "short_name", "description", "theme_color", "background_color"] {
            if manifest[key] is String { manifest.removeValue(forKey: key) }
        }
        stable["Manifest"] = manifest
        return try? PropertyListSerialization.data(fromPropertyList: stable, format: .xml, options: 0)
    }

    static let webPrefix = "com.apple.Safari.WebApp."

    private static func webUUID(_ id: String) -> UUID? {
        guard id.hasPrefix(webPrefix) else { return nil }
        return UUID(uuidString: String(id.dropFirst(webPrefix.count)))
    }

    static func validWebTemplate(_ info: [String: Any], id: String) -> Bool {
        guard let uuid = webUUID(id),
              info["CFBundleIdentifier"] as? String == id,
              info["CFBundlePackageType"] as? String == "AAPL",
              info["CFBundleExecutable"] == nil,
              isTrue(info["LSTemplateApplication"]),
              let template = info["LSTemplateApplicationParameters"] as? [String: Any],
              Set(template.keys) == ["CFBundleIdentifier", "TemplateAppUUID", "defaultarguments", "teamIdentifier"],
              template["CFBundleIdentifier"] as? String == "com.apple.Safari.WebApp",
              template["teamIdentifier"] as? String == "0000000000",
              isTrue(template["defaultarguments"]),
              let identifier = template["TemplateAppUUID"] as? String, UUID(uuidString: identifier) == uuid,
              let manifest = info["Manifest"] as? [String: Any], let start = manifest["start_url"] as? String,
              let parts = URLComponents(string: start), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil else { return false }
        return true
    }

    private static func isTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID() && number.boolValue
    }

    /// Safari's generated app has a local resource seal and no executable of its own.
    private static func validSeal(_ url: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
    }

    private static func validPath(_ path: String) -> Bool {
        guard LocalAction.app(path).isValid else { return false }
        let lower = path.lowercased()
        return !["/net/", "/network/", "/home/"].contains {
            lower.hasPrefix($0) || lower.hasPrefix("/system/volumes/data" + $0)
        }
    }

    private static func attributes(_ path: String, type: mode_t) -> stat? {
        var value = stat()
        guard lstat(path, &value) == 0, value.st_mode & S_IFMT == type else { return nil }
        return value
    }

    private static func canonical(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}
