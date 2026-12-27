import SwiftUI
import DeckCore

// MARK: - Links

/// Repoints existing folder links to one shared folder. Folders are never merged or deleted.
enum FolderLinks {
    /// A key gesture and the folder it opened when the link was listed.
    struct Link: Hashable, Identifiable, Sendable {
        let reference: FolderReference
        let folder: UUID
        var id: FolderReference { reference }
    }

    enum Failure: Error, Equatable {
        case stale
        case incompatible
        case opensMoreWhileLocked
    }

    /// Links to other folders that may open `target` instead, in board order. Both folders must
    /// have the same climate source, or none, and the key may not be inside `target`, not even by way
    /// of a multi-action.
    static func candidates(in board: Board, for target: UUID) -> [Link] {
        guard board.folderName(target) != nil else { return [] }
        let source = board.climateSource(target)
        let inside = panels(from: target, in: board)
        let links = board.folderIDs
            .filter { $0 != target && board.climateSource($0) == source }
            .flatMap { folder in
                board.references(to: folder)
                    .filter { !inside.contains($0.page) }
                    .map { Link(reference: $0, folder: folder) }
            }
        let order = Dictionary(uniqueKeysWithValues: (board.pages + board.folderIDs).enumerated().map { ($1, $0) })
        func rank(_ link: Link) -> (Int, Int, Int) {
            (order[link.reference.page] ?? .max, link.reference.index, link.reference.isLong ? 1 : 0)
        }
        return links.sorted { rank($0) < rank($1) }
    }

    /// Changes only where the given links lead. The board is unchanged if this throws.
    static func repoint(_ links: [Link], to target: UUID, in board: inout Board) throws {
        guard board.folderName(target) != nil,
              links.allSatisfy({ self.target(of: $0.reference, in: board) == $0.folder })
        else { throw Failure.stale }
        let allowed = Set(candidates(in: board, for: target))
        guard links.allSatisfy(allowed.contains) else { throw Failure.incompatible }

        var next = board
        for link in links {
            let place = link.reference
            guard var entry = next.slots(place.page)[place.index] else { throw Failure.stale }
            if entry.kind == .folder {
                entry.child = target
            } else if place.isLong {
                entry.longAction = .folder(target)
            } else {
                entry.action = .folder(target)
            }
            try next.set(entry, at: place.index, on: place.page)
        }
        guard !opensMoreWhileLocked(next, than: board) else { throw Failure.opensMoreWhileLocked }
        board = next
    }

    /// Display names of all pages and folders. Folders with equal names also show the first key
    /// that opens them, and a number if that is not enough.
    static func names(in board: Board) -> [UUID: String] {
        var names: [UUID: String] = [:]
        for page in board.pages { names[page] = BoardPlace.label(for: page, in: board) }
        for (name, folders) in Dictionary(grouping: board.folderIDs, by: { BoardPlace.label(for: $0, in: board) }) {
            var uses: [String: Int] = [:]
            for folder in folders {
                guard folders.count > 1 else {
                    names[folder] = name
                    continue
                }
                let origin = board.references(to: folder).first.map {
                    "\(BoardPlace.label(for: $0.page, in: board)) \($0.index + 1)번에서 열림"
                } ?? board.multis(opening: folder).first.map { "다중 동작 ‘\($0.name)’에서 열림" } ?? "연결 없음"
                let count = uses[origin, default: 0] + 1
                uses[origin] = count
                names[folder] = count > 1 ? "\(name) (\(origin), \(count))" : "\(name) (\(origin))"
            }
        }
        return names
    }

    static func message(for error: any Error) -> String {
        switch error {
        case Failure.stale:
            return "그사이 키나 폴더가 바뀌었습니다. 목록을 새로 고치세요."
        case Failure.incompatible:
            return "이 폴더와 호환되지 않는 연결이 있어 아무것도 바꾸지 않았습니다."
        case Failure.opensMoreWhileLocked:
            return "잠금 화면에서 새로 열리는 키가 생겨 아무것도 바꾸지 않았습니다. 폴더 안 키의 잠금 표시를 확인하세요."
        case BoardError.depthLimitExceeded:
            return "폴더가 너무 깊어져 아무것도 바꾸지 않았습니다."
        default:
            return "연결을 바꿀 수 없습니다. 이전 배치를 유지합니다."
        }
    }

    // MARK: Helpers

    private static func target(of place: FolderReference, in board: Board) -> UUID? {
        let slots = board.slots(place.page)
        guard slots.indices.contains(place.index), let entry = slots[place.index] else { return nil }
        return target(of: entry, isLong: place.isLong)
    }

    private static func target(of entry: Entry, isLong: Bool) -> UUID? {
        switch entry.kind {
        case .folder:
            return isLong ? nil : entry.child
        case .regular:
            if case .folder(let id)? = isLong ? entry.longAction : entry.action { return id }
            return nil
        case .next, .previous, .back:
            return nil
        }
    }

    /// The folder that an action opens, directly or at the end of a multi-action.
    private static func destination(of action: KeyAction?, in board: Board) -> UUID? {
        switch action {
        case .folder(let id)?:
            return id
        case .multi(let id)?:
            if case .folder(let end)? = board.multi(id)?.steps.last?.command { return end }
            return nil
        default:
            return nil
        }
    }

    /// The folders that a saved key opens, directly or through multi-actions.
    private static func destinations(of entry: Entry, in board: Board) -> [UUID] {
        [false, true].compactMap { isLong in
            target(of: entry, isLong: isLong)
                ?? destination(of: isLong ? entry.longAction : entry.action, in: board)
        }
    }

    /// The folder itself and every folder reachable from it.
    private static func panels(from folder: UUID, in board: Board) -> Set<UUID> {
        var seen: Set = [folder]
        var queue = [folder]
        while let next = queue.popLast() {
            for entry in board.slots(next).compactMap({ $0 }) {
                for id in destinations(of: entry, in: board) where seen.insert(id).inserted { queue.append(id) }
            }
        }
        return seen
    }

    /// `target` and every page and folder with a route into it. A key on `target` that opened one of
    /// these would form a cycle. Unsaved links count in addition to the saved ones they may replace,
    /// because keys can be saved in any order.
    /// Set requireEdge to include the target itself only if a non-empty path returns to it.
    static func panels(leadingTo target: UUID, in board: Board, drafts: [FolderUsage.DraftEntry],
                       requireEdge: Bool = false) -> Set<UUID> {
        var origins: [UUID: [UUID]] = [:]
        for panel in board.pages + board.folderIDs {
            for entry in board.slots(panel).compactMap({ $0 }) {
                for id in destinations(of: entry, in: board) { origins[id, default: []].append(panel) }
            }
        }
        for item in drafts {
            for longPress in [false, true] {
                let action = FolderUsage.action(of: item, longPress: longPress, in: board)
                if let id = destination(of: action, in: board) { origins[id, default: []].append(item.page) }
            }
        }
        var seen: Set<UUID> = requireEdge ? [] : [target]
        var queue = [target]
        while let next = queue.popLast() {
            for panel in origins[next] ?? [] where seen.insert(panel).inserted { queue.append(panel) }
        }
        return seen
    }

    /// Whether a regular key becomes available while locked that had no equal available before.
    /// Folder keys are not compared: they only lead to keys that are.
    private static func opensMoreWhileLocked(_ new: Board, than old: Board) -> Bool {
        let panels = old.pages + old.folderIDs
        let before: [Entry?] = panels.flatMap { old.slots($0, locked: true) }
        let after: [Entry?] = panels.flatMap { new.slots($0, locked: true) }
        let placeholder = UUID()
        let known = before.compactMap { $0.map { withTargets($0, replacedBy: placeholder) } }
        return zip(before, after).contains { old, new in
            guard old == nil, let new, new.kind == .regular else { return false }
            return !known.contains(withTargets(new, replacedBy: placeholder))
        }
    }

    /// Makes a regular key comparable with its copy in a duplicated folder.
    private static func withTargets(_ entry: Entry, replacedBy id: UUID) -> Entry {
        var entry = entry
        if case .folder? = entry.action { entry.action = .folder(id) }
        if case .folder? = entry.longAction { entry.longAction = .folder(id) }
        return entry
    }
}

// MARK: - Views

/// Opens a sheet for pointing existing folder links at `folder`.
struct FolderLinksButton: View {
    @ObservedObject var model: EditorModel
    let folder: UUID
    @State private var isPresented = false

    var body: some View {
        Button("기존 키 연결…") { isPresented = true }
            .controlSize(.small)
            .disabled(model.readOnly || model.layout.folderName(folder) == nil)
            .help("이미 다른 폴더를 여는 키를 골라 이 폴더를 함께 쓰게 합니다.")
            .sheet(isPresented: $isPresented) {
                FolderLinksSheet(model: model, folder: folder)
            }
    }
}

private struct FolderLinksSheet: View {
    /// The list stays tied to one board, so a change made elsewhere cannot be overwritten.
    private struct Snapshot {
        let board: Board
        let links: [FolderLinks.Link]
        let names: [UUID: String]

        init(board: Board, folder: UUID) {
            self.board = board
            links = FolderLinks.candidates(in: board, for: folder)
            names = FolderLinks.names(in: board)
        }

        func tile(_ link: FolderLinks.Link) -> Tile? {
            board.slots(link.reference.page)[link.reference.index]?.tile
        }

        func name(_ id: UUID) -> String { names[id] ?? "폴더" }

        func location(_ link: FolderLinks.Link) -> String {
            let place = link.reference
            return "\(name(place.page)) · \(place.index + 1)번 키 · \(place.isLong ? "길게 누르기" : "짧게 누르기")"
        }

        func matches(_ link: FolderLinks.Link, _ query: String) -> Bool {
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
            guard !needle.isEmpty else { return true }
            let key = tile(link)
            return [key?.listName ?? "", key?.subtitle ?? "", location(link), name(link.folder)].contains {
                $0.precomposedStringWithCanonicalMapping.range(of: needle, options: .caseInsensitive) != nil
            }
        }
    }

    @ObservedObject var model: EditorModel
    let folder: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: Snapshot?
    @State private var selected: Set<FolderLinks.Link> = []
    @State private var query = ""
    @State private var failure: String?

    private var isStale: Bool {
        snapshot.map { $0.board != model.layout } ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let snapshot { content(snapshot) }
        }
        .padding(20)
        .frame(width: 520, height: 540)
        .onAppear { if snapshot == nil { refresh() } }
    }

    @ViewBuilder
    private func content(_ snapshot: Snapshot) -> some View {
        let shown = snapshot.links.filter { snapshot.matches($0, query) }
        // Listed separately, because the search can hide selected links.
        let chosen = snapshot.links.filter(selected.contains)

        Text("‘\(snapshot.name(folder))’ 폴더에 기존 키 연결").font(.headline)
        Text("고른 키가 이 폴더를 함께 엽니다. 폴더 안을 고치면 연결된 모든 키에 반영되며, 이전 폴더는 지우지 않습니다.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        TextField("키 이름, 페이지 또는 폴더 검색", text: $query)
            .textFieldStyle(.roundedBorder)

        if shown.isEmpty {
            Text(snapshot.links.isEmpty ? "이 폴더로 바꿀 수 있는 연결이 없습니다." : "검색 결과가 없습니다.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(shown) { link in
                Toggle(isOn: selection(of: link)) { row(link, in: snapshot) }
                    .toggleStyle(.checkbox)
            }
        }

        if !chosen.isEmpty {
            Text("바뀔 위치 \(chosen.count)곳").font(.subheadline.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(chosen) { link in
                        Text("\(snapshot.location(link)): \(snapshot.name(link.folder)) → \(snapshot.name(folder))")
                            .font(.caption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 90)
        }

        if isStale {
            HStack {
                Text("배치가 바뀌었습니다. 다시 확인하고 고르세요.").foregroundStyle(.orange)
                Button("새로 고침", action: refresh).controlSize(.small)
            }
        } else if let failure {
            Text(failure)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }

        HStack {
            Spacer()
            Button("취소", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("\(chosen.count)개 연결 바꾸기", action: apply)
                .disabled(chosen.isEmpty || isStale || model.readOnly)
                .help(isStale ? "배치가 바뀌었습니다. 먼저 새로 고치세요."
                      : chosen.isEmpty ? "바꿀 키를 먼저 고르세요." : "고른 키가 이 폴더를 열게 합니다.")
        }
    }

    private func row(_ link: FolderLinks.Link, in snapshot: Snapshot) -> some View {
        let symbol = snapshot.tile(link)?.symbol ?? "questionmark"
        return HStack(spacing: 8) {
            Image(systemName: symbol.isEmpty ? "textformat" : symbol)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(snapshot.tile(link)?.listName ?? "")
                Text(snapshot.location(link)).font(.caption).foregroundStyle(.secondary)
                Text("현재 폴더: \(snapshot.name(link.folder))").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func selection(of link: FolderLinks.Link) -> Binding<Bool> {
        Binding {
            selected.contains(link)
        } set: { isOn in
            failure = nil
            if isOn { selected.insert(link) } else { selected.remove(link) }
        }
    }

    private func refresh() {
        snapshot = Snapshot(board: model.layout, folder: folder)
        selected = []
        failure = nil
    }

    private func apply() {
        guard let snapshot else { return }
        let chosen = snapshot.links.filter(selected.contains)
        // The model reports only a general failure, so find the exact reason first.
        do {
            var trial = snapshot.board
            try FolderLinks.repoint(chosen, to: folder, in: &trial)
        } catch {
            let reason = FolderLinks.message(for: error)
            failure = reason
            return Spoken.say(reason)
        }
        let applied = model.applyFolderLinks(expected: snapshot.board) { board in
            try FolderLinks.repoint(chosen, to: folder, in: &board)
        }
        if applied {
            dismiss()
        } else {
            failure = model.status.text
        }
        Spoken.status(of: model)
    }
}
