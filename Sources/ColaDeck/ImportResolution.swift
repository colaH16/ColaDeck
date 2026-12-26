import DeckCore

// AC-053

/// A saved key that an import left without an action. Read from the board every time and never stored,
/// so the list follows every edit, undo and restart.
struct UnresolvedImport: Identifiable, Equatable, Sendable {
    let slot: EditorSlot
    /// The key as it was listed. A key that differs by now is not the one the user chose.
    let entry: Entry
    let issue: ImportIssue

    var id: EditorSlot { slot }
}

extension Board {
    /// In page order, then all folders, including those that no key opens. A shared folder counts once.
    var unresolvedImports: [UnresolvedImport] {
        (pages + folderIDs).flatMap { page in
            slots(page).enumerated().compactMap { index, entry in
                guard let entry, let issue = entry.importIssue else { return nil }
                return UnresolvedImport(slot: EditorSlot(page: page, index: index), entry: entry, issue: issue)
            }
        }
    }
}

extension ImportIssue {
    var title: String {
        switch self {
        case .unsupported: "지원하지 않는 동작"
        case .unapproved: "승인하지 않은 동작"
        }
    }

    var symbol: String {
        switch self {
        case .unsupported: "nosign"
        case .unapproved: "hourglass"
        }
    }
}

struct ImportCounts: Equatable {
    let total: Int
    let inFolders: Int
    let unsupported: Int

    init(_ keys: [UnresolvedImport], in board: Board) {
        let pages = Set(board.pages)
        total = keys.count
        inFolders = keys.filter { !pages.contains($0.slot.page) }.count
        unsupported = keys.filter { $0.issue == .unsupported }.count
    }

    var places: String { "페이지 \(total - inFolders)곳 · 폴더 \(inFolders)곳" }
    var reasons: String {
        "\(ImportIssue.unsupported.title) \(unsupported)곳 · \(ImportIssue.unapproved.title) \(total - unsupported)곳"
    }
}

/// The chosen row. Holds the key itself, so another key in the same slot never takes over the choice.
struct ImportSelection: Equatable {
    private(set) var key: UnresolvedImport?

    mutating func select(_ slot: EditorSlot?, in keys: [UnresolvedImport]) {
        key = keys.first { $0.slot == slot }
    }

    /// Drops a key that was moved, changed or resolved.
    mutating func refresh(_ keys: [UnresolvedImport]) {
        if let key, !keys.contains(key) { self.key = nil }
    }

    /// Continues with the row that took the place of a resolved one.
    mutating func advance(to position: Int, in keys: [UnresolvedImport]) {
        key = keys.isEmpty ? nil : keys[min(max(position, 0), keys.count - 1)]
    }
}
