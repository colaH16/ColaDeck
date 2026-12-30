import CryptoKit
import Foundation

/// A preview of a Stream Deck profile that can be appended to a board as new pages and folders.
/// Runs nothing. Creating it checks whether local targets exist, which can block on a slow volume,
/// so keep it off the main thread.
public struct ElgatoImport: Sendable {
    public enum Status: String, Sendable {
        /// Imported without asking.
        case ready
        /// Behaves differently from the original or opens something, so it needs approval.
        case review
        case unsupported
    }

    /// A preview detail, independent of whether the key requires approval.
    public struct Reason: Sendable {
        public enum Kind: CaseIterable, Hashable, Sendable {
            case unsupported
            case behaviorChange
            /// Part of the original action is lost even if the key is approved.
            case actionLoss
            case targetCheck
            case appearance
            /// A service must be connected separately.
            case connection
        }

        public let kind: Kind
        public let message: String
        /// Zero-based when this reason describes a single step.
        public let stepIndex: Int?

        enum LegacyField: Sendable { case difference, missing }
        let legacyField: LegacyField?

        init(_ kind: Kind, _ message: String, legacy: LegacyField? = nil, stepIndex: Int? = nil) {
            self.kind = kind
            self.message = message
            legacyField = legacy
            self.stepIndex = stepIndex
        }
    }

    /// One key of the profile.
    public struct Row: Identifiable, Sendable {
        public let id: Int
        public let location: String
        public let title: String
        /// What the key does in Stream Deck. Never contains its settings, which may hold secrets.
        public let before: String
        /// What the key does here, once approved if it needs approval.
        public let after: String
        public let reasons: [Reason]
        /// Original text fields for existing clients. Use reasons for classification.
        public var difference: String { legacyText(.difference) }
        public var missing: String { legacyText(.missing) }

        private func legacyText(_ field: Reason.LegacyField) -> String {
            reasons.filter { $0.legacyField == field }.map(\.message).joined(separator: " ")
        }

        public let status: Status
        public let canApprove: Bool
        /// Compared in memory even when the visible path and bundle ID did not change.
        public let appTarget: AppTarget?
        public let draft: ImportDraft?
        public let icon: AppIcon?
    }

    /// Never carries anything from the profile.
    public enum Failure: LocalizedError, Equatable, Sendable {
        case malformed, unsupportedVersion, unsupportedDevice, tooLarge
        case missingReference, cycle, tooDeep, protectedBack
        case invalidApproval, noRoom, notApplied

        public var errorDescription: String? {
            switch self {
            case .malformed: "프로필 형식이 올바르지 않아 가져올 수 없습니다."
            case .unsupportedVersion: "지원하지 않는 버전의 Stream Deck 프로필입니다."
            case .unsupportedDevice: "키 15개(5×3) 배치의 프로필만 가져올 수 있습니다."
            case .tooLarge: "프로필이 가져올 수 있는 크기나 개수를 넘었습니다."
            case .missingReference: "프로필에 필요한 페이지나 폴더가 빠져 있습니다."
            case .cycle: "프로필의 폴더 연결이 순환하거나 페이지를 가리켜 가져올 수 없습니다."
            case .tooDeep: "프로필의 폴더가 너무 깊게 중첩되어 있습니다."
            case .protectedBack: "폴더의 뒤로 키 자리에 다른 동작이 있어 가져올 수 없습니다."
            case .invalidApproval: "승인할 수 없는 항목이 포함되어 있습니다. 미리보기를 다시 확인해 주세요."
            case .noRoom: "페이지와 폴더를 추가할 자리가 부족합니다. 사용하지 않는 폴더를 지운 뒤 다시 시도해 주세요."
            case .notApplied: "가져온 배치를 확인할 수 없어 변경하지 않았습니다."
            }
        }
    }

    struct Key: Sendable {
        let index: Int
        let row: Int
        let title: String
        let mapping: Mapping
    }

    struct Panel: Sendable {
        let name: String
        let keys: [Key]
    }

    public let rows: [Row]
    public let pageCount: Int
    public let folderCount: Int
    /// Identifies the exact manifests, to notice a change after the review. Not reversible, and never stored.
    public let fingerprint: Data
    private let environment: Environment
    private let grid: DeckGrid
    private let pages: [Panel]
    private let folders: [Panel]

    /// `grid` is the model of the board to import to. It limits the pixels of the icons.
    public init(manifests: [String: Data], keepingIcons: Bool = true, grid: DeckGrid = .mk2) throws {
        try self.init(manifests: manifests, environment: .live, keepingIcons: keepingIcons, grid: grid)
    }

    init(manifests: [String: Data], environment: Environment, keepingIcons: Bool = true,
         grid: DeckGrid = .mk2) throws {
        self.environment = environment
        self.grid = grid
        let source = try Source(manifests, grid: grid)
        let ordinals = Dictionary(uniqueKeysWithValues: source.folders.enumerated().map { ($1, $0) })
        let names = source.folders.map { id in
            [source.panels[id]?.name, source.openers[id]].lazy
                .map { Text.clean($0 ?? "", limit: 64) }.first { !$0.isEmpty } ?? "가져온 폴더"
        }
        var rows: [Row] = []

        func panel(_ id: UUID, name: String, label: String, place: Mapping.Place) -> Panel {
            let heading = name.isEmpty ? label : "\(label) ‘\(name)’"
            var keys: [Key] = []
            for raw in source.panels[id]?.keys ?? [] {
                let folder = raw.child.flatMap { ordinals[$0] }.map { (ordinal: $0, name: names[$0]) }
                let mapping = Mapping(raw, place: place, folder: folder, environment: environment)
                let title = [raw.title, mapping.label ?? "", raw.name].lazy
                    .map { Text.clean($0, limit: 64) }.first { !$0.isEmpty } ?? "이름 없음"
                let caption = Text.clean(title, limit: 16)
                let row = rows.count
                var reasons = mapping.reasons
                if caption != title {
                    reasons.append(Reason(.appearance, "제목은 16자로 줄입니다.", legacy: .difference))
                }
                if raw.multipleStates {
                    reasons.append(Reason(.appearance, "현재 상태만 표시하며 상태 전환은 가져오지 않습니다.", legacy: .difference))
                }
                let icon = keepingIcons ? raw.icon : nil
                if let issue = raw.imageIssue {
                    reasons.append(Reason(.appearance, issue, legacy: .missing))
                } else if raw.hasImage && icon == nil {
                    reasons.append(Reason(.appearance, "저장 용량 제한으로 원본 아이콘 대신 기본 표시를 사용합니다.", legacy: .missing))
                }
                rows.append(Row(
                    id: row, location: "\(heading) · \(raw.index + 1)번 키", title: title,
                    before: Mapping.original(raw, environment: environment), after: mapping.after,
                    reasons: reasons,
                    status: mapping.status, canApprove: mapping.status == .review,
                    appTarget: mapping.appLink?.target, draft: mapping.draft, icon: icon
                ))
                keys.append(Key(index: raw.index, row: row, title: caption, mapping: mapping))
            }
            return Panel(name: name, keys: keys)
        }

        pages = source.pages.enumerated().map { index, id in
            panel(id, name: Text.clean(source.panels[id]?.name ?? "", limit: 64), label: "원본 페이지 \(index + 1)",
                  place: .page(isFirst: index == 0, isLast: index == source.pages.count - 1))
        }
        folders = source.folders.enumerated().map { index, id in
            panel(id, name: names[index], label: "원본 폴더 \(index + 1)", place: .folder)
        }
        self.rows = rows
        pageCount = pages.count
        folderCount = folders.count
        fingerprint = Self.fingerprint(of: manifests)
    }

    private static func fingerprint(of manifests: [String: Data]) -> Data {
        var hash = SHA256()
        for (path, data) in manifests.sorted(by: { $0.key < $1.key }) {
            // With their lengths, no two sets of files run together into the same bytes.
            for part in [Data(path.utf8), data] {
                hash.update(data: Data("\(part.count):".utf8))
                hash.update(data: part)
            }
        }
        return Data(hash.finalize())
    }

    /// Returns a copy of `board` with the profile appended, or throws without a partial result.
    /// Every call creates new pages and folders. Keys that are unsupported or not approved keep
    /// their place, do nothing, and say why in the second caption and in `Entry.importIssue`.
    /// Checks approved app targets on disk, so call off the main thread.
    public func applying(to board: Board, approved: Set<Int>, edits: [Int: ImportDraft] = [:]) throws -> Board {
        // Icons read for MK.2 are small enough for any model, but not the other way around.
        guard grid == .mk2 || grid == board.grid else { throw Failure.notApplied }
        for (id, edit) in edits {
            guard rows.indices.contains(id), let source = rows[id].draft,
                  edit.isValid, edit.matchesShape(of: source) else { throw Failure.invalidApproval }
        }
        guard approved.allSatisfy(rows.indices.contains) else { throw Failure.invalidApproval }
        var lists: [MultiAction] = []
        var actions: [Int: KeyAction] = [:]
        for panel in pages + folders {
            for key in panel.keys where approved.contains(key.row) {
                let row = rows[key.row]
                if let draft = edits[key.row] ?? row.draft {
                    guard draft.isValid, draft.isComplete, draft.validatesTargets() else { throw Failure.invalidApproval }
                    switch draft {
                    case .media(let action?):
                        actions[key.row] = .local(.media(action))
                    case .multi:
                        guard let list = draft.multiAction(name: key.title) else { throw Failure.invalidApproval }
                        lists.append(list)
                        actions[key.row] = .multi(list.id)
                    case .media(nil):
                        throw Failure.invalidApproval
                    }
                } else {
                    guard row.canApprove else { throw Failure.invalidApproval }
                    if let app = key.mapping.appLink, !app.isCurrent(in: environment) { throw Failure.invalidApproval }
                }
            }
        }
        // Chosen up front, so keys can link to folders before the board has them.
        let folderIDs = folders.map { _ in UUID() }
        func filled(_ panel: Panel, id: UUID, name: String?) -> Board.NewPanel {
            (id: id, name: name, keys: panel.keys.map { key in
                var entry = Self.entry(for: key, isApproved: approved.contains(key.row), folders: folderIDs,
                                       draft: edits[key.row] ?? rows[key.row].draft, action: actions[key.row])
                entry.tile.appIcon = rows[key.row].icon
                return (index: key.index, entry: entry)
            })
        }
        var added = pages.map { filled($0, id: UUID(), name: nil) }
        added += zip(folders, folderIDs).map { folder, id in filled(folder, id: id, name: folder.name) }

        var draft = board
        do {
            try draft.append(added, lists: lists)
        } catch BoardError.panelLimitExceeded {
            throw Failure.noRoom
        } catch BoardError.depthLimitExceeded {
            throw Failure.tooDeep
        } catch {
            throw Failure.notApplied
        }
        guard Self.isKept(board, in: draft, adding: lists) else { throw Failure.notApplied }
        return draft
    }

    /// Always a hidden regular key, since folder and page keys would show while locked by themselves.
    /// The one exception is a folder's back key, which differs from the board's own only in its caption.
    private static func entry(for key: Key, isApproved: Bool, folders: [UUID],
                              draft: ImportDraft?, action: KeyAction?) -> Entry {
        let mapping = key.mapping
        if let action {
            var entry = Entry(tile: Tile(title: key.title, symbol: mapping.symbol, colorIndex: 0))
            entry.action = action
            return entry
        }
        guard mapping.status == .ready || (mapping.status == .review && isApproved) else {
            let canApprove = draft?.isComplete ?? (mapping.status == .review)
            let issue: ImportIssue = canApprove ? .unapproved : .unsupported
            var tile = Tile(title: key.title, symbol: issue == .unapproved ? "hourglass" : "nosign", colorIndex: 0)
            switch draft {
            case .media: tile.subtitle = canApprove ? "미승인: 미디어 키" : "미지원: 미디어 키"
            case .multi: tile.subtitle = canApprove ? "미승인: 다중 동작" : "미지원: 다중 동작"
            case nil: tile.subtitle = mapping.caption
            }
            var entry = Entry(tile: tile)
            entry.importIssue = issue
            entry.importDraft = draft
            return entry
        }
        var entry = Entry(tile: Tile(title: key.title, symbol: mapping.symbol, colorIndex: 0))
        switch mapping.plan {
        case .folder(let ordinal):
            entry.action = .folder(folders[ordinal])
        case .action(let action, let suppressesLong):
            entry.action = action
            entry.suppressDefaultLong = suppressesLong
        case .app(let link):
            entry.action = .local(.openApp(link.target))
            if link.quit { entry.longAction = .local(.quit(link.target)) }
        case .back:
            entry.kind = .back
        case .nothing, .draft:
            break
        }
        return entry
    }

    /// Whether everything that was on the old board is still there unchanged. Equal `lockedPages`
    /// also mean that no added page is switched on for the lock screen.
    private static func isKept(_ old: Board, in new: Board, adding lists: [MultiAction]) -> Bool {
        guard new.pages.starts(with: old.pages), Set(old.folderIDs).isSubset(of: new.folderIDs),
              new.normalStart == old.normalStart, new.lockedStart == old.lockedStart,
              new.activeLockedStart == old.activeLockedStart, new.lockedPages == old.lockedPages,
              new.usesCommonTiming == old.usesCommonTiming, new.timing == old.timing,
              new.multis == old.multis + lists else { return false }
        for id in old.pages + old.folderIDs {
            guard new.slots(id) == old.slots(id), new.folderName(id) == old.folderName(id),
                  new.pageName(id) == old.pageName(id),
                  new.climateSource(id) == old.climateSource(id) else { return false }
        }
        return true
    }
}
