import Foundation

/// Never carries file names or contents, so it is safe to show and log.
public enum ElgatoSourceError: LocalizedError, Equatable, Sendable {
    case notFound
    case unreadable
    /// A link, a special file, or a path that could lead outside the profile.
    case unsafeItem
    case corrupt
    case tooLarge
    case unsupported
    case multipleProfiles
    case changed

    public var errorDescription: String? {
        switch self {
        case .notFound: "Stream Deck 프로필을 찾을 수 없습니다."
        case .unreadable: "프로필을 읽을 수 없습니다. 접근 권한을 확인해 주세요."
        case .unsafeItem: "링크나 안전하지 않은 항목이 있어 프로필을 가져올 수 없습니다."
        case .corrupt: "프로필 파일이 손상되었거나 올바른 형식이 아닙니다."
        case .tooLarge: "프로필이 허용된 크기를 넘었습니다."
        case .unsupported: "지원하지 않는 형식의 프로필입니다."
        case .multipleProfiles: "프로필이 여러 개 있습니다. 하나만 선택해 주세요."
        case .changed: "읽는 동안 프로필이 변경되었습니다. 다시 시도해 주세요."
        }
    }
}

/// Reads the manifests and referenced images of one Elgato profile. The source is only ever opened for reading.
public enum ElgatoSource {
    static let manifestName = "manifest.json"
    static let pagesName = "Profiles"

    /// Profiles of the installed Stream Deck app, or none if it has no profile folder.
    public static func localProfiles() throws -> [URL] {
        try localProfiles(in: .applicationSupportDirectory)
    }

    static func localProfiles(in support: URL) throws -> [URL] {
        guard var node = try ElgatoSourceNode.at(support) else { return [] }
        var folder = support
        for name in ["com.elgato.StreamDeck", "ProfilesV3"] {
            guard let next = try node.child(name) else { return [] }
            try next.requireFolder()
            node = next
            folder = folder.appending(path: name, directoryHint: .isDirectory)
        }
        // One unusable profile must not hide the others.
        return try node.names().filter(isProfile).sorted().compactMap { name in
            guard let profile = try? node.child(name), profile.isFolder,
                  let manifest = try? profile.child(manifestName), manifest.isFile
            else { return nil }
            return folder.appending(path: name, directoryHint: .isDirectory)
        }
    }

    /// Accepts a profile folder, a folder holding exactly one profile, or an exported
    /// `.streamDeckProfile` archive. Keys are relative to the profile, such as `manifest.json`
    /// and `Profiles/<UUID>/manifest.json`, with the UUID spelled as in the source.
    public static func read(_ url: URL) throws -> [String: Data] {
        guard let node = try ElgatoSourceNode.at(url) else { throw ElgatoSourceError.notFound }
        if node.isFolder { return try readFolder(node) }
        guard node.isFile else { throw ElgatoSourceError.unsafeItem }
        return try ElgatoSourceArchive.read(node)
    }

    static func isProfile(_ name: String) -> Bool {
        !name.hasPrefix(".") && name.lowercased().hasSuffix(".sdprofile")
    }

    // MARK: - Folders

    private static func readFolder(_ selected: ElgatoSourceNode) throws -> [String: Data] {
        let root = try profileRoot(in: selected)
        var budget = ElgatoSourceBudget()
        func contents(_ node: ElgatoSourceNode) throws -> Data {
            guard node.isFile else { throw ElgatoSourceError.unsafeItem }
            try budget.take(node.size)
            return try node.contents()
        }

        guard let manifest = try root.child(manifestName) else { throw ElgatoSourceError.notFound }
        var result = [manifestName: try contents(manifest)]
        guard let pages = try root.child(pagesName) else { return result }
        try pages.requireFolder()
        var seen = Set<String>()
        for name in try pages.names() where !name.hasPrefix(".") {
            guard let page = try pages.child(name) else { throw ElgatoSourceError.changed }
            guard UUID(uuidString: name) != nil else {
                // Skipping a page in an older layout would lose it silently.
                if page.isFolder, try page.child(manifestName) != nil { throw ElgatoSourceError.unsupported }
                continue
            }
            // Possible on case-sensitive volumes.
            guard seen.insert(name.lowercased()).inserted else { throw ElgatoSourceError.corrupt }
            try page.requireFolder()
            guard let manifest = try page.child(manifestName) else { continue }
            result["\(pagesName)/\(name)/\(manifestName)"] = try contents(manifest)
        }
        return includingImages(in: result, budget: budget) { path, budget in
            var node = root
            for part in path {
                guard node.isFolder else { throw ElgatoSourceError.unsafeItem }
                guard let next = try node.child(part) else { return nil }
                node = next
            }
            guard node.isSingleFile else { throw ElgatoSourceError.unsafeItem }
            try budget.take(node.size)
            return try node.contents()
        }
    }

    private static func profileRoot(in selected: ElgatoSourceNode) throws -> ElgatoSourceNode {
        var root: ElgatoSourceNode?
        func add(_ node: ElgatoSourceNode) throws {
            guard root == nil else { throw ElgatoSourceError.multipleProfiles }
            root = node
        }
        func addProfiles(in folder: ElgatoSourceNode) throws {
            for name in try folder.names() where isProfile(name) {
                guard let node = try folder.child(name), node.isFolder,
                      try node.child(manifestName) != nil else { continue }
                try add(node)
            }
        }

        let isRoot = try selected.child(manifestName) != nil
        if isRoot { try add(selected) }
        try addProfiles(in: selected)
        // Unpacked exports of newer versions keep the profile in `Profiles`.
        if !isRoot, let package = try selected.child(pagesName), package.isFolder {
            try addProfiles(in: package)
        }
        guard let root else { throw ElgatoSourceError.notFound }
        return root
    }
}

/// Limits what one import may load, whatever the source claims.
struct ElgatoSourceBudget {
    static let manifestLimit = 4 * 1024 * 1024
    static let totalLimit = 32 * 1024 * 1024
    static let countLimit = 512

    private var total = 0
    private var count = 0

    mutating func take(_ size: Int) throws {
        guard size >= 0, size <= Self.manifestLimit,
              total + size <= Self.totalLimit, count < Self.countLimit
        else { throw ElgatoSourceError.tooLarge }
        total += size
        count += 1
    }
}
