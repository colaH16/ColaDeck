import DeckCore
import Foundation

/// One place that opens a folder, or an unsaved edit that would be lost with it.
enum FolderUsage: Hashable, Sendable {
    /// Unsaved input, as listed by `EditorModel.draftEntries`.
    typealias DraftEntry = (page: UUID, index: Int, draft: TileDraft)

    /// One gesture of a key.
    struct Key: Hashable, Sendable {
        let page: UUID
        let index: Int
        let isLong: Bool
    }

    /// The step of a multi-action that opens the folder.
    struct Step: Hashable, Sendable {
        let list: UUID
        let name: String
        /// Starts at one.
        let number: Int

        var title: String { "다중 동작 ‘\(name)’ \(number)단계" }
    }

    /// Without a step, the key opens the folder directly.
    case key(Key, through: Step?, isDraft: Bool)
    /// No saved key runs the multi-action, but it still needs the folder.
    case unassigned(Step)
    /// An unsaved key inside the folder.
    case inside(index: Int)

    var isDraft: Bool {
        switch self {
        case .key(_, _, let isDraft): isDraft
        case .unassigned: false
        case .inside: true
        }
    }

    /// `names` comes from `FolderLinks.names(in:)`, which tells folders with equal names apart.
    func text(names: [UUID: String]) -> String {
        switch self {
        case .key(let key, let step, let isDraft):
            let gesture = key.isLong ? "길게 누르기" : "짧게 누르기"
            var parts = [names[key.page] ?? "폴더", "\(key.index + 1)번 키", gesture]
            if isDraft { parts.insert("저장 안 됨", at: 0) }
            if let step { parts.append(step.title) }
            return parts.joined(separator: " · ")
        case .unassigned(let step):
            return "\(step.title) · 할당된 키 없음"
        case .inside(let index):
            return "저장 안 됨 · 이 폴더 안 \(index + 1)번 키"
        }
    }

    // MARK: Search

    /// Keys that open the folder directly, followed by every multi-action that does and the keys that run it.
    static func saved(of folder: UUID, in board: Board) -> [FolderUsage] {
        let direct = board.references(to: folder).map { reference -> FolderUsage in
            .key(Key(page: reference.page, index: reference.index, isLong: reference.isLong),
                 through: nil, isDraft: false)
        }
        let indirect = steps(opening: folder, in: board).flatMap { step -> [FolderUsage] in
            let runs = board.multiReferences(to: step.list)
            guard !runs.isEmpty else { return [.unassigned(step)] }
            return runs.map {
                .key(Key(page: $0.page, index: $0.index, isLong: $0.isLong), through: step, isDraft: false)
            }
        }
        return direct + indirect
    }

    /// The same without keys in the storage of D200, which keep the folder from being deleted but open nothing.
    static func active(of folder: UUID, in board: Board) -> [FolderUsage] {
        saved(of: folder, in: board).filter { usage in
            guard case .key(let key, _, _) = usage else { return true }
            return board.grid.position(of: key.index) != nil
        }
    }

    /// Unsaved input that opens the folder, or belongs to a key inside it. Input that only keeps the
    /// saved link counts too, since it could not be saved without the folder.
    static func drafts(of folder: UUID, in board: Board, drafts: [DraftEntry]) -> [FolderUsage] {
        let steps = steps(opening: folder, in: board)
        let order = Dictionary(uniqueKeysWithValues: (board.pages + board.folderIDs).enumerated().map { ($1, $0) })
        let sorted = drafts.sorted {
            (order[$0.page] ?? Int.max, $0.index) < (order[$1.page] ?? Int.max, $1.index)
        }
        return sorted.flatMap { item -> [FolderUsage] in
            var found: [FolderUsage] = []
            for longPress in [false, true] {
                let key = Key(page: item.page, index: item.index, isLong: longPress)
                switch action(of: item, longPress: longPress, in: board) {
                case .folder(folder)?:
                    found.append(.key(key, through: nil, isDraft: true))
                case .multi(let list)?:
                    for step in steps where step.list == list {
                        found.append(.key(key, through: step, isDraft: true))
                    }
                default:
                    break
                }
            }
            if item.page == folder { found.append(.inside(index: item.index)) }
            return found
        }
    }

    /// What a gesture will do once the draft is saved. A folder key without a chosen folder keeps the saved one.
    static func action(of item: DraftEntry, longPress: Bool, in board: Board) -> KeyAction? {
        if let action = item.draft.shownAction(longPress: longPress) { return action }
        guard item.draft.kind == .folder, !longPress else { return nil }
        let slots = board.slots(item.page)
        guard slots.indices.contains(item.index) else { return nil }
        return slots[item.index]?.child.map(KeyAction.folder)
    }

    private static func steps(opening folder: UUID, in board: Board) -> [Step] {
        board.multis.flatMap { list in
            list.steps.enumerated().compactMap { index, step in
                guard step.command == .folder(folder) else { return nil }
                return Step(list: list.id, name: list.name, number: index + 1)
            }
        }
    }

    // MARK: Deletion

    /// Why the folder must stay, or nil if nothing uses it.
    static func deletionBlock(for usage: [FolderUsage]) -> String? {
        if usage.contains(where: { !$0.isDraft }) {
            return "이 폴더를 여는 키나 다중 동작이 있어 삭제할 수 없습니다. 연결을 먼저 해제하세요."
        }
        if usage.contains(where: \.isDraft) {
            return "저장하지 않은 편집이 이 폴더를 쓰거나 폴더 안에 있어 삭제할 수 없습니다. 먼저 저장하거나 되돌리세요."
        }
        return nil
    }
}

extension EditorModel {
    /// Every saved place that uses the folder, followed by unsaved edits. Empty for pages.
    func folderUsage(_ id: UUID) -> [FolderUsage] {
        guard layout.folderName(id) != nil else { return [] }
        return FolderUsage.saved(of: id, in: layout) + FolderUsage.drafts(of: id, in: layout, drafts: draftEntries)
    }

    /// Whether unsaved input opens the folder, directly or through a multi-action, or is inside it.
    /// Deleting the folder would drop that input.
    func hasDraftReference(to folder: UUID) -> Bool {
        guard layout.folderName(folder) != nil else { return false }
        return !FolderUsage.drafts(of: folder, in: layout, drafts: draftEntries).isEmpty
    }

    /// Why the folder cannot be deleted right now.
    func folderDeletionBlock(_ id: UUID) -> String? {
        FolderUsage.deletionBlock(for: folderUsage(id))
    }
}
