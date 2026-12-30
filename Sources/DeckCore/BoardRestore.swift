import Foundation

/// A preview and the exact board to install after confirmation. Planning never runs an action.
/// AC-058. The caller establishes trust independently of any identifiers in the backup.
public struct BoardRestore: Sendable {
    public let board: Board
    public let summary: String
    public let warnings: [String]
    public let displayChanges: [String]
    public let dynamicChanges: [String]
    public let executionChanges: [String]

    /// nil replaces the board, an empty set leaves it alone, other sets append in backup order.
    public static func plan(current: Board, backup: Board, pages: Set<UUID>?, trusted: Bool,
                            allowDisplay: Bool = false, allowDynamic: Bool = false,
                            allowExecution: Bool = false) throws -> BoardRestore {
        let current = try current.validated(), source = try backup.validated()
        if let pages, pages.isEmpty {
            return BoardRestore(board: current, summary: "현재 배치를 유지합니다.", warnings: [],
                                displayChanges: [], dynamicChanges: [], executionChanges: [])
        }
        // AC-071. Build the selected graph from the stored 15 slots, then
        // validate it for the target. A nonselected page must not block import.
        let appending = pages != nil
        let crossModel = current.grid != source.grid
        let backup = try appending ? source : source.forGrid(current.grid)
        let roots = backup.pages.filter { pages?.contains($0) ?? true }
        guard pages == nil || roots.count == pages?.count else { throw BoardError.unknownPage }
        var warnings: [String] = []
        if appending {
            warnings.append("현재 시작 페이지와 공통 롱클릭 시간을 유지합니다. 추가 페이지는 잠금 중 숨기며 이전·다음 이동은 새 순서를 따릅니다.")
            if current.timing != backup.timing || current.usesCommonTiming != backup.usesCommonTiming {
                warnings.append("백업의 롱클릭 인식·취소 설정이 현재와 달라 누르는 시간이 달라질 수 있습니다.")
            }
        }
        if !trusted { warnings.append("출처를 확인할 수 없어 잠금 권한을 끕니다. 외부 대상은 다시 지정해야 합니다.") }

        let graph = RestoreGraph(backup, pages: pages)
        var lists: [MultiAction] = []
        var listIDs: [UUID: UUID] = [:]
        for list in backup.multis where graph.lists.contains(list.id) {
            if let target = list.destination, graph.panels[target] == nil {
                warnings.append("다중 동작 ‘\(list.name)’ 전체 제외 · 목적지 ‘\(backup.pageLabel(target))’ 미선택")
                continue
            }
            if !trusted && list.steps.contains(where: { $0.command.requiresTrust }) {
                warnings.append("다중 동작 ‘\(list.name)’ 전체 제외 · 대상 재지정 필요")
                continue
            }
            let copy = appending ? try list.restoredCopy(graph.panels) : list
            lists.append(copy)
            listIDs[list.id] = copy.id
        }

        var names: [UUID: String] = [:]
        var used = Set(current.pages.compactMap(current.pageName).map(Board.comparable))
        for id in roots {
            guard let name = backup.pageName(id), let copy = graph.panels[id] else { continue }
            var unique = name
            if appending {
                var index = 1
                while !used.insert(Board.comparable(unique)).inserted {
                    index += 1
                    let suffix = " (\(index))"
                    var base = name.prefix(64 - suffix.count)
                    while base.utf8.count + suffix.utf8.count > Tile.maxTitleBytes { base = base.dropLast() }
                    unique = base + suffix
                }
                if unique != name { warnings.append("페이지 이름 중복 · \(name) → \(unique)") }
            }
            names[copy] = unique
        }

        var locks = RestoreLocks(current: current, backup: backup, copying: appending, trusted: trusted,
                                 crossModel: crossModel, display: allowDisplay, dynamic: allowDynamic, execution: allowExecution)
        var panels: [Board.Panel] = []
        for panel in backup.restorePanels {
            guard let copy = graph.panels[panel.id] else { continue }
            let label = names[copy] ?? backup.pageLabel(panel.id)
            var slots = panel.slots
            for (index, slot) in slots.enumerated() {
                guard var entry = slot else { continue }
                let place = "\(label) · \(index + 1)번"
                // Trusted storage is dormant. Restoring it to a live slot
                // (including a shared folder) must recheck all lock grants.
                if !trusted || index < current.grid.keyCount {
                    locks.filter(&entry, panel: panel.id, index: index, place: place)
                }
                let lost = try entry.relink(panels: graph.panels, lists: listIDs, trusted: trusted)
                if !lost.isEmpty { warnings.append("\(place) · 다시 지정 필요 (\(lost.joined(separator: ", ")))") }
                slots[index] = entry
            }
            panels.append(Board.Panel(id: copy, slots: slots, name: panel.name, source: trusted ? panel.source : nil))
        }

        let order = roots.compactMap { graph.panels[$0] }
        var board = try (appending ? current : backup).restoring(
            panels, pages: order, names: names, locked: locks.lockedPages, start: locks.start,
            lists: lists, appending: appending)
        // Hiding an intermediate page can make a relative navigation key skip
        // straight to a page outside both compared routes. Never activate it.
        if !appending, !board.reachableLockedPages.isSubset(of: backup.reachableLockedPages) {
            try board.setLockedStart(nil)
            warnings.append("잠금 페이지 순서가 바뀌어 예상하지 못한 페이지가 열릴 수 있어 잠금 시작을 껐습니다.")
        }
        let summary: String
        if appending {
            let titles = order.map(board.pageLabel).joined(separator: ", ")
            summary = "페이지 \(order.count)개 추가 (\(titles)) · 폴더 \(panels.count - order.count)개와 다중 동작 \(lists.count)개 독립 복사 · 기존 항목 삭제 없음"
        } else {
            let removed = Set(current.pages).subtracting(order).count
            let removedFolders = Set(current.folderIDs).subtracting(board.folderIDs).count
            let removedLists = Set(current.multis.map(\.id)).subtracting(listIDs.keys).count
            let oldPanels = Dictionary(uniqueKeysWithValues: current.restorePanels.map { ($0.id, $0.slots) })
            let newPanels = Dictionary(uniqueKeysWithValues: board.restorePanels.map { ($0.id, $0.slots) })
            var deleted = 0, updated = 0, added = 0
            for id in Set(oldPanels.keys).union(newPanels.keys) {
                for index in (oldPanels[id] ?? newPanels[id] ?? []).indices {
                    let previous = oldPanels[id]?[index], next = newPanels[id]?[index]
                    if previous == next { continue }
                    if previous == nil { added += 1 }
                    else if next == nil { deleted += 1 }
                    else { updated += 1 }
                }
            }
            summary = """
            배치 전체 교체 · 페이지 \(current.pages.count) → \(order.count)개 · 폴더 \(current.folderIDs.count) → \(board.folderIDs.count)개 · 다중 동작 \(current.multis.count) → \(lists.count)개
            사라지는 페이지 \(removed)개 · 폴더 \(removedFolders)개 · 다중 동작 \(removedLists)개
            키 추가 \(added)개 · 변경 \(updated)개 · 삭제 \(deleted)개
            잠금 페이지 \(current.lockedPages.count) → \(board.lockedPages.count)개 · 잠금 중 도달 \(current.reachableLockedPages.count) → \(board.reachableLockedPages.count)개
            시작 페이지 \(board.pageLabel(board.normalStart)) · 잠금 시작 \(board.activeLockedStart.map(board.pageLabel) ?? "없음")
            """
        }
        return BoardRestore(board: board, summary: summary, warnings: warnings, displayChanges: locks.displayChanges,
                            dynamicChanges: locks.dynamicChanges, executionChanges: locks.executionChanges)
    }
}

/// Panel and list IDs live in separate namespaces. A fixed page destination never pulls
/// in an unselected root, even if the current board happens to use the very same ID.
private struct RestoreGraph {
    var panels: [UUID: UUID] = [:]
    var lists = Set<UUID>()

    init(_ backup: Board, pages: Set<UUID>?) {
        guard let pages else {
            for panel in backup.restorePanels { panels[panel.id] = panel.id }
            lists = Set(backup.multis.map(\.id))
            return
        }
        let byID = Dictionary(uniqueKeysWithValues: backup.restorePanels.map { ($0.id, $0) })
        let actions = Dictionary(uniqueKeysWithValues: backup.multis.map { ($0.id, $0) })
        var queue = Array(pages)
        while let id = queue.popLast() {
            guard panels[id] == nil, let panel = byID[id] else { continue }
            panels[id] = UUID()
            queue += panel.links
            for case let entry? in panel.slots {
                for case let .multi(list)? in [entry.action, entry.longAction] where lists.insert(list).inserted {
                    if let folder = actions[list]?.folder { queue.append(folder) }
                }
            }
        }
    }
}

private extension MultiCommand {
    var requiresTrust: Bool {
        switch self {
        case .delay, .page, .folder: false
        case .local, .shortcut, .ha, .discord, .obs: true
        }
    }
}

extension MultiAction {
    func restoredCopy(_ panels: [UUID: UUID]) throws -> MultiAction {
        var ids: [UUID: UUID] = [:]
        let steps = try steps.map { source -> MultiStep in
            var step = source
            step.id = UUID()
            ids[source.id] = step.id
            switch source.command {
            case .page(let id):
                guard let target = panels[id] else { throw BoardError.unknownPage }
                step.command = .page(target)
            case .folder(let id):
                guard let target = panels[id] else { throw BoardError.unknownPage }
                step.command = .folder(target)
            case .shortcut(let chord, let id):
                guard let target = ids[id] else { throw BoardError.invalidStructure }
                step.command = .shortcut(chord, openedBy: target)
            default: break
            }
            return step
        }
        var copy = MultiAction(name: name, steps: steps)
        copy.requiresTargetPreflight = requiresTargetPreflight
        return copy
    }
}

extension Entry {
    mutating func relink(panels: [UUID: UUID], lists: [UUID: UUID], trusted: Bool) throws -> [String] {
        func remap(_ action: KeyAction?) throws -> KeyAction? {
            switch action {
            case .folder(let id)?:
                guard let target = panels[id] else { throw BoardError.unknownPage }
                return .folder(target)
            case .multi(let id)?: return lists[id].map(KeyAction.multi)
            case .previousPage?, .nextPage?, nil: return action
            default: return trusted ? action : nil
            }
        }
        var lost: [String] = []
        if let child {
            guard let target = panels[child] else { throw BoardError.unknownPage }
            self.child = target
        }
        let tap = try remap(action), hold = try remap(longAction)
        if tap == nil, action != nil { lost.append("짧게") }
        if hold == nil, longAction != nil {
            lost.append("길게")
            if obs != nil { suppressDefaultLong = true }
        }
        action = tap
        longAction = hold
        if !lost.isEmpty, tap == nil, hold == nil { importIssue = .unapproved }
        if !trusted, let draft = importDraft {
            switch draft {
            case .media: importDraft = .media(nil)
            case .multi(let steps):
                importDraft = .multi(steps.map { step in
                    let safe = step.kind == .delay ? step.command : nil
                    return ImportDraftStep(id: step.id, kind: step.kind, command: safe)
                })
            }
            importIssue = .unsupported
            lost.append("가져온 초안의 동작 재지정")
        }
        if !trusted, battery != nil {
            battery = nil
            lost.append("배터리")
        }
        if !trusted, appBackground != nil {
            appBackground = nil
            lost.append("앱 배경")
        }
        if !trusted, display != nil || (serviceDisplay != nil && serviceDisplay != .fixed) {
            display = nil
            serviceDisplay = .fixed
            serviceLocked = nil
            lost.append("동적 정보")
        }
        return lost
    }
}
