import CryptoKit
import Foundation

/// A read-only preview bound to one damaged file. A missing board requires an explicit key choice.
public struct BoardRepair: Equatable, Sendable {
    public struct Source: Hashable, Sendable {
        public let panel: UUID
        public let index: Int

        public init(panel: UUID, index: Int) {
            self.panel = panel
            self.index = index
        }
    }

    struct Original: Equatable, Sendable {
        let url: URL
        let data: Data
        let proof: Data?
        let version: Int
        let location: String?
    }

    let original: Original
    public let summary: String
    public let board: Board?
    public let source: Source?
    public let destination: Source?
    public let isFull: Bool
    public let requiresExpandedConsent: Bool
    public var requiresSource: Bool { board == nil }

    // Keep the fingerprint on the staged inode. A failed save can't change the previous proof.
    // This is evidence of matching contents, never evidence that a backup is trusted.
    private static let attribute = "com.cola.ColaDeck.board-sha256"

    private static func fingerprint(_ object: Any) throws -> Data {
        let bytes = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
        return Data(SHA256.hash(data: bytes))
    }

    static func recordProof(of data: Data, at url: URL) {
        guard let digest = try? fingerprint(JSONSerialization.jsonObject(with: data)) else { return }
        _ = digest.withUnsafeBytes {
            setxattr(url.path(percentEncoded: false), attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
    }

    static func proof(at url: URL) -> Data? {
        var digest = Data(count: SHA256.byteCount)
        let length = digest.withUnsafeMutableBytes {
            getxattr(url.path(percentEncoded: false), attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        return length == digest.count ? digest : nil
    }

    static func plan(original: Original, backup: Board, trusted: Bool, source: Source?, full: Bool) throws -> Self {
        let repair = Planner(original: original, backup: backup, trusted: trusted)
        if !full, original.version == StoredBoard.currentVersion,
           let document = try JSONSerialization.jsonObject(with: original.data) as? Object,
           let body = document["board"] as? Object,
           let narrow = try repair.narrow(document, body: body, source: source) {
            return narrow
        }
        guard source == nil else { throw BoardStoreError.conflict }
        let result = try repair.safeBackup()
        let location = original.location ?? "위치 미확인"
        let message = "v\(original.version) · \(location) · 전체 교체 시 정상 키와 이후 변경도 사라질 수 있습니다. "
            + "백업의 페이지 \(result.pages.count)개, 공용 폴더 \(result.folderIDs.count)개로 교체합니다. "
            + repair.permissions
        return Self(original: original, summary: message, board: result, source: nil, destination: nil,
                    isFull: true, requiresExpandedConsent: true)
    }

    private typealias Object = [String: Any]

    private struct Planner {
        let original: Original
        let backup: Board
        let trusted: Bool

        var permissions: String {
            "확인되지 않은 실행 대상과 잠금 권한은 비활성화합니다."
        }

        /// AC-071. A stored D200 key can be chosen for a live slot. Filter all fifteen
        /// positions as active MK.2 keys, so none of them carries a dormant lock grant.
        func safeBackup() throws -> Board {
            try BoardRestore.plan(current: Board(first: []), backup: backup.forGrid(.mk2), pages: nil, trusted: trusted)
                .board.forGrid(backup.grid)
        }

        /// Decode with the same strict field, reference, permission and cycle checks as a normal load.
        func candidate(_ document: Object, _ body: Object) throws -> Board {
            var edited = document
            edited["board"] = body
            guard JSONSerialization.isValidJSONObject(edited) else { throw BoardStoreError.conflict }
            return try StoredBoard(board: JSONSerialization.data(withJSONObject: edited)).board
        }

        func proven(_ document: Object, _ body: Object) -> Bool {
            guard trusted, let proof = original.proof else { return false }
            var edited = document
            edited["board"] = body
            return JSONSerialization.isValidJSONObject(edited) && (try? fingerprint(edited)) == proof
        }

        func narrow(_ document: Object, body: Object, source: Source?) throws -> BoardRepair? {
            guard let pages = body["pages"] as? [String], let panels = body["panels"] as? [Object] else { return nil }
            let roots = pages.compactMap(UUID.init(uuidString:))
            let ids = panels.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) }
            guard Set(roots).count == pages.count, Set(ids).count == panels.count else { return nil }
            let path = original.location?.split(separator: ".") ?? []
            guard let first = path.first else {
                return try setting(document, body: body)
            }
            guard let offset = ids.indices.first(where: { first == "panels[\($0)]" }) else {
                return try pageSetting(document, body: body, location: first)
            }
            let id = ids[offset]
            let isPage = roots.contains(id)
            let label = roots.firstIndex(of: id).map { "페이지 \($0 + 1)" } ?? "공용 폴더 \(panels[offset]["name"] as? String ?? id.uuidString)"
            func replacing(_ panel: Object) -> Object {
                var changed = panels
                changed[offset] = panel
                var result = body
                result["panels"] = changed
                return result
            }
            if path.count > 1, let slots = panels[offset]["slots"] as? [Any], slots.count == 15,
               let index = slots.indices.first(where: { path[1] == "slots[\($0)]" }) {
                return try key(document, destination: Source(panel: id, index: index), label: label,
                               source: source) { entry in
                    var changed = slots
                    changed[index] = entry
                    var panel = panels[offset]
                    panel["slots"] = changed
                    return replacing(panel)
                }
            }
            guard path.count == 1, source == nil, backup.contains(id), backup.pages.contains(id) == isPage,
                  let panel = try panel(id, in: backup) else { return nil }
            let verified = proven(document, replacing(panel))
            let selected = try verified ? backup : safeBackup()
            guard let restored = try self.panel(id, in: selected),
                  let result = try? candidate(document, replacing(restored)),
                  referencesMatch(selected.slots(id), in: result, from: selected),
                  verified || result.slots(id, locked: true).allSatisfy({ $0 == nil }) else { return nil }
            let summary = "\(label) 전체를 교체하면 안의 정상 키도 바뀔 수 있습니다. "
                + (verified ? "마지막 정상 저장본과 일치합니다." : permissions) + usage(id, in: result)
            return BoardRepair(original: original, summary: summary, board: result, source: nil, destination: nil,
                               isFull: false, requiresExpandedConsent: true)
        }

        func panel(_ id: UUID, in board: Board) throws -> Object? {
            guard let panel = board.restorePanels.first(where: { $0.id == id }) else { return nil }
            return try JSONSerialization.jsonObject(with: JSONEncoder().encode(panel)) as? Object
        }

        func key(_ document: Object, destination: Source, label: String, source: Source?,
                 replacing: (Any) -> Object) throws -> BoardRepair? {
            let place = "\(label) \(destination.index + 1)번"
            func patch(_ entry: Entry) throws -> Object {
                try replacing(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)))
            }
            if source == nil, let same = backup.slots(destination.panel)[destination.index] {
                let body = try patch(same)
                if proven(document, body), let result = try? candidate(document, body),
                   referencesMatch([same], in: result, from: backup) {
                    let uses = usage(destination.panel, in: result)
                    let summary = "\(place) · 마지막 정상 저장본과 일치하는 ‘\(same.tile.title)’ 키를 복구합니다." + uses
                    return BoardRepair(original: original, summary: summary, board: result, source: destination,
                                       destination: destination, isFull: false, requiresExpandedConsent: !uses.isEmpty)
                }
            }
            let warning = "\(place) · 동일 키인지 확인할 수 없습니다. "
            guard let source else {
                // A second independent fault rules out single-key repair.
                for kind in [KeyKind.regular, .back] {
                    let blank = Entry(tile: Tile(title: "확인", symbol: "circle", colorIndex: 0), kind: kind)
                    if let result = try? candidate(document, patch(blank)) {
                        let summary = warning + "백업에서 버튼을 직접 선택하세요." + usage(destination.panel, in: result)
                        return BoardRepair(original: original, summary: summary, board: nil, source: nil,
                                           destination: destination, isFull: false, requiresExpandedConsent: false)
                    }
                }
                return nil
            }
            let safe = try safeBackup()
            let slots = safe.slots(source.panel)
            guard slots.indices.contains(source.index), let entry = slots[source.index] else { throw BoardStoreError.conflict }
            let result = try candidate(document, patch(entry))
            // Navigation keys derive visibility from their destination even if the copied
            // slot is hidden. Never open a new route through an already unlocked permission.
            guard referencesMatch([entry], in: result, from: safe),
                  result.slots(destination.panel, locked: true)[destination.index] == nil else {
                throw BoardStoreError.conflict
            }
            let uses = usage(destination.panel, in: result)
            let message = warning + "\(safe.pageLabel(source.panel)) \(source.index + 1)번 ‘\(entry.tile.title)’ 키로 교체합니다. "
                + permissions + uses
            return BoardRepair(original: original, summary: message, board: result, source: source,
                               destination: destination, isFull: false, requiresExpandedConsent: !uses.isEmpty)
        }

        /// The same ID in a different board may point to a different command or folder.
        func referencesMatch(_ entries: [Entry?], in result: Board, from safe: Board) -> Bool {
            var pending = entries.compactMap { $0 }
            var seen = Set<UUID>()
            while let entry = pending.popLast() {
                var folders = [entry.child].compactMap { $0 }
                for action in [entry.action, entry.longAction] {
                    switch action {
                    case .multi(let id):
                        guard let list = safe.multi(id), result.multi(id) == list else { return false }
                        if let folder = list.folder { folders.append(folder) }
                    case .folder(let id): folders.append(id)
                    default: break
                    }
                }
                for id in folders where seen.insert(id).inserted {
                    guard result.folderName(id) == safe.folderName(id), result.climateSource(id) == safe.climateSource(id),
                          result.slots(id) == safe.slots(id) else { return false }
                    pending += safe.slots(id).compactMap { $0 }
                }
            }
            return true
        }

        func usage(_ id: UUID, in board: Board) -> String {
            let keys = board.references(to: id).map { "\(board.pageLabel($0.page)) \($0.index + 1)번" }
            let lists = (board.multis(opening: id) + board.multis(toPage: id)).map { "다중 동작 ‘\($0.name)’" }
            return keys.isEmpty && lists.isEmpty ? "" : "\n연결된 항목 · " + (keys + lists).joined(separator: ", ")
        }

        func setting(_ document: Object, body: Object) throws -> BoardRepair? {
            let settings: [(String, String, Any)] = [
                ("timing", "롱클릭 시간", try JSONSerialization.jsonObject(with: JSONEncoder().encode(backup.timing))),
                ("usesCommonTiming", "공통 시간 사용", backup.usesCommonTiming),
                ("normalStart", "시작 페이지", backup.normalStart.uuidString),
                ("lockedStart", "잠금 시작 페이지", backup.lockedStart.uuidString)
            ]
            for (field, name, value) in settings {
                var edited = body
                edited[field] = value
                guard field != "lockedStart" || proven(document, edited),
                      let result = try? candidate(document, edited) else { continue }
                return BoardRepair(original: original, summary: "\(name) 설정을 백업 값으로 복구합니다.", board: result,
                                   source: nil, destination: nil, isFull: false, requiresExpandedConsent: true)
            }
            return nil
        }

        func pageSetting(_ document: Object, body: Object, location: Substring) throws -> BoardRepair? {
            guard var settings = body["pageSettings"] as? Object, var pages = settings["pages"] as? [Object],
                  let index = pages.indices.first(where: { location == "pages[\($0)]" }),
                  let rawID = pages[index]["id"] as? String, let id = UUID(uuidString: rawID), backup.pages.contains(id)
            else { return nil }
            var edited = body
            pages[index]["name"] = backup.pageName(id) ?? ""
            pages[index]["locked"] = backup.lockedPages.contains(id)
            settings["pages"] = pages
            edited["pageSettings"] = settings
            if !proven(document, edited) {
                pages[index]["locked"] = false
                settings["pages"] = pages
                if body["lockedStart"] as? String == rawID { settings["hasLockedStart"] = false }
                edited["pageSettings"] = settings
            }
            guard let result = try? candidate(document, edited) else { return nil }
            return BoardRepair(original: original, summary: "페이지 \(index + 1) 이름과 잠금 설정을 복구합니다. " + permissions,
                               board: result, source: nil, destination: nil, isFull: false, requiresExpandedConsent: true)
        }
    }
}
