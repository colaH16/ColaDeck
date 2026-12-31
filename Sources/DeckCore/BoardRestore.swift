import Foundation

/// A key whose backup definition could not be restored completely.
public struct RestoreIssue: Sendable, Equatable {
    /// The page or folder in the planned board.
    public let panel: UUID
    /// Zero-based.
    public let index: Int
    /// Whether the current key stays as it is. Otherwise what is safe of the backup's key is restored.
    public let retained: Bool
    /// What the backup's key lost.
    public let fields: [String]
}

/// A full replacement would lose or expose current keys. Adding the backup's pages instead is safe.
public enum RestoreConflict: Error {
    case unsafeReplacement
}

/// A preview and the exact board to install after confirmation. Planning never runs an action.
/// AC-058. The caller establishes trust independently of any identifiers in the backup.
public struct BoardRestore: Sendable {
    public let board: Board
    public let summary: String
    public var warnings: [String] { generalWarnings + keyWarnings }
    public let generalWarnings: [String]
    public private(set) var keyWarnings: [String] = []
    public let displayChanges: [String]
    public let dynamicChanges: [String]
    public let executionChanges: [String]
    public private(set) var issues: [RestoreIssue] = []

    /// nil replaces the board, an empty set leaves it alone, other sets append in backup order.
    ///
    /// When replacing, a key that would lose part of its definition leaves the whole current key in the same
    /// slot of the same panel. Throws `RestoreConflict` if that is ambiguous or cannot be done safely.
    ///
    /// `trusted` means a receipt on this Mac, and is the only way to restore lock grants.
    /// `allowPersonalActions` means that the user proved or claimed ownership of the backup. It restores
    /// every definition, but never a lock grant, whatever the `allow` flags say.
    /// `homeMapping` replaces Home Assistant servers in the imported content only. A key it changes loses
    /// all of its lock grants, even in a trusted backup. It has no effect unless definitions are restored.
    public static func plan(current: Board, backup: Board, pages: Set<UUID>?, trusted: Bool,
                            allowDisplay: Bool = false, allowDynamic: Bool = false,
                            allowExecution: Bool = false, allowPersonalActions: Bool = false,
                            homeMapping: [UUID: UUID] = [:]) throws -> BoardRestore {
        let keepsActions = trusted || allowPersonalActions
        let current = try current.validated(), source = try backup.validated()
        if let pages, pages.isEmpty {
            return BoardRestore(board: current, summary: "현재 배치를 유지합니다.", generalWarnings: [],
                                displayChanges: [], dynamicChanges: [], executionChanges: [])
        }
        // AC-071. Build the selected graph from the stored 15 slots, then
        // validate it for the target. A nonselected page must not block import.
        let appending = pages != nil
        let crossModel = current.grid != source.grid
        let original = try appending ? source : source.forGrid(current.grid)
        // Map before comparing locks: a new server can turn a dead link into an entrance.
        let (backup, remapped) = try original.remappingHome(keepsActions ? homeMapping : [:])
        let roots = backup.pages.filter { pages?.contains($0) ?? true }
        guard pages == nil || roots.count == pages?.count else { throw BoardError.unknownPage }
        var warnings: [String] = []
        if appending {
            warnings.append("현재 시작 페이지와 공통 롱클릭 시간을 유지합니다. 추가 페이지는 잠금 중 숨기며 이전·다음 이동은 새 순서를 따릅니다.")
            if current.timing != backup.timing || current.usesCommonTiming != backup.usesCommonTiming {
                warnings.append("백업의 롱클릭 인식·취소 설정이 현재와 달라 누르는 시간이 달라질 수 있습니다.")
            }
        }
        if !keepsActions {
            warnings.append("내 백업으로 확인되지 않아 잠금 권한을 끕니다. "
                + "Home Assistant·Discord·OBS·앱·파일·웹 주소·단축키·사용량·배터리 연결은 제외하므로 다시 지정해야 합니다.")
        } else if !trusted {
            warnings.append("키의 동작과 상태 표시는 복원하지만 잠금 권한은 모두 끕니다. 필요한 키에서 다시 켜세요.")
        }

        let graph = RestoreGraph(backup, pages: pages, keepsUnused: keepsActions)
        if trusted, remapped.contains(where: { graph.panels[$0] != nil }) {
            warnings.append("Home Assistant 서버를 바꾼 키의 잠금 권한을 껐습니다. 필요한 키에서 다시 켜세요.")
        }
        let unusedLists = backup.multis.filter {
            !graph.lists.contains($0.id) && backup.multiReferences(to: $0.id).isEmpty
        }
        if !unusedLists.isEmpty {
            warnings.append("키에 연결되지 않은 다중 동작 제외 · " + unusedLists.map { "‘\($0.name)’" }.joined(separator: ", "))
        }
        let unusedFolders = backup.folderIDs.filter {
            graph.panels[$0] == nil && backup.references(to: $0).isEmpty && backup.multis(opening: $0).isEmpty
        }
        if !unusedFolders.isEmpty {
            warnings.append("키에 연결되지 않은 폴더 제외 · "
                + unusedFolders.map { "‘\(backup.pageLabel($0))’" }.joined(separator: ", "))
        }
        var lists: [MultiAction] = []
        var listIDs: [UUID: UUID] = [:]
        var excluded: [UUID: String] = [:]
        for list in backup.multis where graph.lists.contains(list.id) {
            if let target = list.destination, graph.panels[target] == nil {
                warnings.append("다중 동작 ‘\(list.name)’ 전체 제외 · 목적지 ‘\(backup.pageLabel(target))’ 미선택")
                continue
            }
            if !keepsActions {
                var targets: [String] = []
                for case let label? in list.steps.map(\.command.restoreLabel) where !targets.contains(label) {
                    targets.append(label)
                }
                if !targets.isEmpty {
                    let warning = "다중 동작 ‘\(list.name)’ 전체 제외 · 다시 지정 필요 (\(targets.joined(separator: ", ")))"
                    warnings.append(warning)
                    excluded[list.id] = warning
                    continue
                }
            }
            let copy = appending ? try list.restoredCopy(graph.panels) : list
            lists.append(copy)
            listIDs[list.id] = copy.id
        }
        if keepsActions && !trusted {
            // Nothing tells whether this Mac knows a server that the user did not map, not even its ID.
            let sources = Board.homeSources(panels: original.restorePanels.filter { graph.panels[$0.id] != nil },
                                            lists: original.multis.filter { listIDs[$0.id] != nil })
            let entities = sources.filter { homeMapping[$0.key] == nil }.values.reduce(into: Set<String>()) { $0.formUnion($1) }
            if !entities.isEmpty {
                let more = entities.count > 3 ? " 외 \(entities.count - 3)개" : ""
                warnings.append("Home Assistant 서버를 지정하지 않은 연결이 있습니다 · "
                    + entities.sorted().prefix(3).joined(separator: ", ") + more + " · 원래 서버로 유지합니다.")
            }
        }
        let listNames = Dictionary(uniqueKeysWithValues: backup.multis.map { ($0.id, $0.name) })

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
        var issues: [RestoreIssue] = []
        var keyWarnings: [String] = []
        let existing: [UUID: Board.Panel] = appending ? [:] : Dictionary(uniqueKeysWithValues: current.restorePanels.map { ($0.id, $0) })
        var retained: [UUID: [Int: Entry]] = [:]
        var incomplete: [Entry] = []
        for panel in backup.restorePanels {
            guard let copy = graph.panels[panel.id] else { continue }
            let label = names[copy] ?? backup.pageLabel(panel.id)
            var slots = panel.slots
            for (index, slot) in slots.enumerated() {
                guard let original = slot else { continue }
                var entry = original
                let place = "\(label) · \(index + 1)번"
                if let key = existing[panel.id]?.slots[index] {
                    var probe = original
                    let lost = try probe.relink(panels: graph.panels, lists: listIDs, trusted: keepsActions, listNames: listNames)
                    if !lost.isEmpty {
                        // A page is not the folder with its ID, and a folder needs exactly one back key.
                        guard current.pages.contains(panel.id) == backup.pages.contains(panel.id),
                              (key.kind == .back) == (original.kind == .back) else {
                            throw RestoreConflict.unsafeReplacement
                        }
                        slots[index] = key
                        incomplete.append(original.withoutLockGrants)
                        retained[panel.id, default: [:]][index] = key
                        issues.append(RestoreIssue(panel: copy, index: index, retained: true, fields: lost))
                        let title = key.tile.firstCaption.map { " ‘\($0)’" } ?? ""
                        keyWarnings.append("\(place)\(title) · 현재 키 유지 · 백업 키 제외 (\(lost.joined(separator: ", ")))")
                        continue
                    }
                }
                // Trusted storage is dormant. Restoring it to a live slot
                // (including a shared folder) must recheck all lock grants.
                if !trusted || index < current.grid.keyCount {
                    locks.filter(&entry, panel: panel.id, index: index, place: place)
                }
                let lost = try entry.relink(panels: graph.panels, lists: listIDs, trusted: keepsActions, listNames: listNames)
                if !lost.isEmpty {
                    let title = entry.tile.firstCaption.map { " ‘\($0)’" } ?? ""
                    keyWarnings.append("\(place)\(title) · 다시 지정 필요 (\(lost.joined(separator: ", ")))")
                    issues.append(RestoreIssue(panel: copy, index: index, retained: false, fields: lost))
                    if !appending { incomplete.append(original.withoutLockGrants) }
                }
                slots[index] = entry
            }
            // Retained presets need the climate that they were made for.
            let climate = keepsActions ? panel.source : retained[panel.id].flatMap { _ in existing[panel.id]?.source }
            panels.append(Board.Panel(id: copy, slots: slots, name: panel.name, source: climate))
        }

        var needed = Set<UUID>()
        for key in retained.values.flatMap(\.values) {
            for case let .multi(id)? in [key.action, key.longAction] { needed.insert(id) }
        }
        for list in current.multis where needed.contains(list.id) {
            if listIDs[list.id] != nil {
                // Keys from the backup run the list with this ID, so it must not turn into another one.
                guard lists.contains(list) else { throw RestoreConflict.unsafeReplacement }
                continue
            }
            lists.append(list)
            if let warning = excluded[list.id], let index = warnings.firstIndex(of: warning) { warnings.remove(at: index) }
            warnings.append("다중 동작 ‘\(list.name)’ · 유지하는 키에 필요하여 현재 내용을 유지합니다.")
        }
        if !retained.isEmpty {
            warnings.append("유지하는 키는 현재의 동작과 권한을 그대로 둡니다. 잠금 페이지는 모두 꺼지므로 필요하면 다시 켜세요.")
        }

        let order = roots.compactMap { graph.panels[$0] }
        var board: Board
        do {
            board = try (appending ? current : backup).restoring(
                panels, pages: order, names: names, locked: locks.lockedPages, start: locks.start,
                lists: lists, appending: appending)
        } catch {
            // Such as a retained key that opens a folder missing from the backup, or closes a cycle.
            if retained.isEmpty { throw error }
            throw RestoreConflict.unsafeReplacement
        }
        if !retained.isEmpty {
            guard !board.opensNewRoute(since: current, to: retained) else { throw RestoreConflict.unsafeReplacement }
            try board.checkRetainedReferences(retained, against: current, original: existing)
        }
        // The same key elsewhere was probably moved. It must not vanish while only its remains are restored.
        if !incomplete.isEmpty {
            for panel in existing.values {
                for (index, slot) in panel.slots.enumerated() where retained[panel.id]?[index] == nil {
                    if let key = slot, incomplete.contains(key.withoutLockGrants) { throw RestoreConflict.unsafeReplacement }
                }
            }
        }
        // Hiding an intermediate page can make a relative navigation key skip
        // straight to a page outside both compared routes. Never activate it.
        // Mapping servers hides keys too, so compare with the routes from before it.
        if !appending, !board.reachableLockedPages.isSubset(of: original.reachableLockedPages) {
            try board.setLockedStart(nil)
            warnings.append("잠금 페이지 순서가 바뀌어 예상하지 못한 페이지가 열릴 수 있어 잠금 시작을 껐습니다.")
        }
        var summary: String
        if appending {
            let titles = order.map(board.pageLabel).joined(separator: ", ")
            summary = "페이지 \(order.count)개 추가 (\(titles)) · 폴더 \(panels.count - order.count)개와 다중 동작 \(lists.count)개 독립 복사 · 기존 항목 삭제 없음"
        } else {
            let removed = Set(current.pages).subtracting(order).count
            let removedFolders = Set(current.folderIDs).subtracting(board.folderIDs).count
            let removedLists = Set(current.multis.map(\.id)).subtracting(lists.map(\.id)).count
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
            if !issues.isEmpty {
                let kept = issues.filter(\.retained).count
                summary += "\n현재 키 유지 \(kept)개 · 다시 지정 필요 \(issues.count - kept)개"
            }
        }
        return BoardRestore(board: board, summary: summary, generalWarnings: warnings, keyWarnings: keyWarnings, displayChanges: locks.displayChanges,
                            dynamicChanges: locks.dynamicChanges, executionChanges: locks.executionChanges,
                            issues: issues)
    }
}

/// Panel and list IDs live in separate namespaces. A fixed page destination never pulls
/// in an unselected root, even if the current board happens to use the very same ID.
private struct RestoreGraph {
    var panels: [UUID: UUID] = [:]
    var lists = Set<UUID>()

    /// With `keepsUnused`, selecting every page also copies the folders and lists that no key uses.
    init(_ backup: Board, pages: Set<UUID>?, keepsUnused: Bool) {
        guard let pages else {
            for panel in backup.restorePanels { panels[panel.id] = panel.id }
            lists = Set(backup.multis.map(\.id))
            return
        }
        if keepsUnused, pages.isSuperset(of: backup.pages) {
            for panel in backup.restorePanels { panels[panel.id] = UUID() }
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

extension Board {
    /// A matching ID alone cannot guarantee that a retained key still opens the same contents.
    /// Follow both gestures and multi destinations once, including shared or cyclic page routes.
    fileprivate func checkRetainedReferences(_ retained: [UUID: [Int: Entry]], against current: Board,
                                              original: [UUID: Panel]) throws {
        let restored = Dictionary(uniqueKeysWithValues: restorePanels.map { ($0.id, $0) })
        var pending = retained.values.flatMap { $0.values }
        var seenPanels = Set<UUID>()
        var seenLists = Set<UUID>()
        while let entry = pending.popLast() {
            if entry.kind == .next || entry.kind == .previous {
                guard current.pages == pages else { throw RestoreConflict.unsafeReplacement }
            }
            var destinations = entry.child.map { [$0] } ?? []
            for action in [entry.action, entry.longAction] {
                switch action {
                case .previousPage, .nextPage:
                    // Shared folders can resolve the same relative key from multiple roots.
                    guard current.pages == pages else { throw RestoreConflict.unsafeReplacement }
                case .folder(let id): destinations.append(id)
                case .multi(let id) where seenLists.insert(id).inserted:
                    guard let list = current.multi(id), multi(id) == list else { throw RestoreConflict.unsafeReplacement }
                    if let destination = list.destination { destinations.append(destination) }
                default: break
                }
            }
            for id in destinations where seenPanels.insert(id).inserted {
                guard let prior = original[id], restored[id] == prior else { throw RestoreConflict.unsafeReplacement }
                pending.append(contentsOf: prior.slots.compactMap { $0 })
            }
        }
    }

    /// The entities used on each Home Assistant server: by actions, presets, displayed values, preset
    /// folders and multi-action steps, including those that no key leads to. For choosing a `homeMapping`.
    public var restoreHomeSources: [UUID: Set<String>] {
        Self.homeSources(panels: restorePanels, lists: multis)
    }

    fileprivate static func homeSources(panels: [Panel], lists: [MultiAction]) -> [UUID: Set<String>] {
        var result: [UUID: Set<String>] = [:]
        func add(_ server: UUID, _ entity: String) { result[server, default: []].insert(entity) }
        func add(_ binding: HABinding) {
            add(binding.serverID, binding.entityID)
            for case let preset? in binding.presets { add(binding.serverID, preset.entityID) }
        }
        for panel in panels {
            if let source = panel.source { add(source) }
            for case let entry? in panel.slots {
                if let display = entry.display { add(display.serverID, display.entityID) }
                for case let action? in [entry.action, entry.longAction] {
                    switch action {
                    case .ha(let binding): add(binding)
                    case .preset(let preset):
                        add(preset.serverID, preset.climateID)
                        add(preset.serverID, preset.item.entityID)
                    case .discord, .obs, .folder, .previousPage, .nextPage, .local, .quota, .multi: break
                    }
                }
            }
        }
        for list in lists {
            for case .ha(let server, let entity, _) in list.steps.map(\.command) { add(server, entity) }
        }
        return result
    }

    /// Replaces each server once, so servers can also be exchanged. Returns the panels with changed keys,
    /// which lost all their lock grants. Mapping a server to itself changes nothing.
    fileprivate func remappingHome(_ mapping: [UUID: UUID]) throws -> (board: Board, changed: Set<UUID>) {
        let mapping = mapping.filter { $0.key != $0.value }
        guard !mapping.isEmpty else { return (self, []) }
        var changed: Set<UUID> = []
        let panels = restorePanels.map { panel -> Panel in
            var panel = panel
            if let server = panel.source?.serverID, let target = mapping[server] { panel.source?.serverID = target }
            for index in panel.slots.indices {
                guard var entry = panel.slots[index], entry.remapHome(mapping) else { continue }
                panel.slots[index] = entry
                changed.insert(panel.id)
            }
            return panel
        }
        let lists = multis.map { list -> MultiAction in
            var list = list
            for index in list.steps.indices {
                guard case .ha(let server, let entity, let power) = list.steps[index].command,
                      let target = mapping[server] else { continue }
                list.steps[index].command = .ha(target, entity, power)
            }
            return list
        }
        var names: [UUID: String] = [:]
        for id in pages { names[id] = pageName(id) }
        let board = try restoring(panels, pages: pages, names: names, locked: Set(lockedPages),
                                  start: activeLockedStart, lists: lists, appending: false)
        return (board, changed)
    }
}

private extension Entry {
    /// Returns whether anything changed.
    mutating func remapHome(_ mapping: [UUID: UUID]) -> Bool {
        func remap(_ action: KeyAction?) -> KeyAction? {
            switch action {
            case .ha(var binding)?:
                binding.serverID = mapping[binding.serverID] ?? binding.serverID
                return .ha(binding)
            case .preset(var preset)?:
                preset.serverID = mapping[preset.serverID] ?? preset.serverID
                return .preset(preset)
            default: return action
            }
        }
        let original = self
        action = remap(original.action)
        longAction = remap(original.longAction)
        if let server = original.display?.serverID, let target = mapping[server] { display?.serverID = target }
        guard self != original else { return false }
        revokeLockGrants()
        return true
    }
}

// MARK: - Labels for what is left out

private extension LocalAction {
    var restoreLabel: String {
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        func app(_ path: String) -> String { (name(path) as NSString).deletingPathExtension }
        switch self {
        case .app(let path): return "앱 ‘\(app(path))’"
        case .openApp(let target): return "앱 ‘\(app(target.path))’"
        case .quit(let target): return "앱 종료 ‘\(app(target.path))’"
        case .file(let path): return "파일 ‘\(name(path))’"
        case .folder(let path): return "Mac 폴더 ‘\(name(path))’"
        case .url(let text): return "웹 주소 ‘\(URL(string: text)?.host() ?? text)’"
        case .media: return "미디어 키"
        case .shortcut: return "단축키"
        }
    }
}

private extension MultiCommand {
    /// Nil for commands that stay inside the board, which any backup may restore.
    var restoreLabel: String? {
        switch self {
        case .delay, .page, .folder: nil
        case .local(let action, _): action.restoreLabel
        case .shortcut: "단축키"
        case .ha(_, let entity, _): "Home Assistant \(entity)"
        case .discord: "Discord"
        case .obs: "OBS"
        }
    }
}

private extension KeyAction {
    func restoreLabel(_ lists: [UUID: String]) -> String {
        switch self {
        case .ha(let binding): "Home Assistant \(binding.directedLabel)"
        case .preset(let preset): "Home Assistant 프리셋 \(preset.item.entityID)"
        case .discord: "Discord"
        case .obs: "OBS"
        case .local(let action): action.restoreLabel
        case .quota: "사용량 갱신"
        case .multi(let id): lists[id].map { "다중 동작 ‘\($0)’" } ?? "다중 동작"
        case .folder: "폴더"
        case .previousPage: "이전 페이지"
        case .nextPage: "다음 페이지"
        }
    }
}

private extension ServiceDisplay {
    var restoreLabel: String {
        switch self {
        case .fixed: "고정 표시"
        case .microphone, .deafen: "Discord 상태 표시"
        case .recording, .replay: "OBS 상태 표시"
        case .claudeMax, .claudePro: "Claude 사용량 표시"
        case .codex: "Codex 사용량 표시"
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
    /// Without `trusted`, drops everything that reaches beyond the board. Returns labels of what was dropped.
    mutating func relink(panels: [UUID: UUID], lists: [UUID: UUID], trusted: Bool,
                         listNames: [UUID: String] = [:]) throws -> [String] {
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
        if tap == nil, let action { lost.append("짧게 · \(action.restoreLabel(listNames))") }
        if hold == nil, let longAction {
            lost.append("길게 · \(longAction.restoreLabel(listNames))")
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
        if !trusted, let rule = battery {
            battery = nil
            lost.append(rule.target.map { "\($0.kind.title) 배터리" } ?? "배터리")
        }
        if !trusted, let background = appBackground {
            appBackground = nil
            lost.append("앱 배경 · \(LocalAction.openApp(background.target).restoreLabel)")
        }
        if !trusted, display != nil || (serviceDisplay != nil && serviceDisplay != .fixed) {
            let label = display.map { "Home Assistant 값 표시 \($0.entityID)" } ?? serviceDisplay?.restoreLabel
            display = nil
            serviceDisplay = .fixed
            serviceLocked = nil
            if let label { lost.append(label) }
        }
        return lost
    }
}
