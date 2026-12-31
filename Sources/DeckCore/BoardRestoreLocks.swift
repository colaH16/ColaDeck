import Foundation

/// AC-058. A new path into a shared folder can expose every descendant. Compare
/// the entrances as edges, then propagate that risk once down the acyclic graph.
struct RestoreLocks {
    private let old: [UUID: Board.Panel]
    private let entrances: [UUID: Set<FolderReference>]
    private let changedPaths: Set<UUID>
    private var hiddenAncestors = Set<UUID>()
    private let allowDisplay: Bool
    private let allowDynamic: Bool
    private let allowExecution: Bool
    private let newAccounts: Set<QuotaTarget>
    private(set) var start: UUID?
    private(set) var lockedPages = Set<UUID>()
    private(set) var displayChanges: [String] = []
    private(set) var dynamicChanges: [String] = []
    private(set) var executionChanges: [String] = []

    init(current: Board, backup: Board, copying: Bool, trusted: Bool,
         crossModel: Bool = false, display: Bool, dynamic: Bool, execution: Bool) {
        let compare = trusted && !copying && !crossModel
        old = compare ? Dictionary(uniqueKeysWithValues: current.restorePanels.map { ($0.id, $0) }) : [:]
        entrances = backup.restoreEntrances
        allowDisplay = trusted && display
        allowDynamic = trusted && dynamic
        allowExecution = trusted && execution
        newAccounts = backup.quotaAccounts(locked: true).subtracting(current.quotaAccounts(locked: true))

        let previous = current.restoreEntrances
        var changed = backup.reachableLockedPages.subtracting(current.reachableLockedPages)
        if backup.activeLockedStart != current.activeLockedStart {
            changed.formUnion(backup.reachableLockedPages)
        }
        var children: [UUID: [UUID]] = [:]
        for (folder, links) in entrances {
            if !links.isSubset(of: previous[folder] ?? []) { changed.insert(folder) }
            for link in links { children[link.page, default: []].append(folder) }
        }
        var queue = Array(changed)
        while let id = queue.popLast() {
            for child in children[id] ?? [] where changed.insert(child).inserted { queue.append(child) }
        }
        changedPaths = changed

        // Imported pages are initially switched off (AC-048), including when the
        // individual key permissions are explicitly approved.
        guard !copying else { return }
        let previousPages = Set(current.lockedPages)
        for id in backup.lockedPages {
            let added = !compare || !previousPages.contains(id) || changed.contains(id)
            if added { displayChanges.append("\(backup.pageLabel(id)) · 잠금 페이지") }
            if !added || allowDisplay { lockedPages.insert(id) }
        }
        if let id = backup.activeLockedStart, lockedPages.contains(id) { start = id }
    }

    mutating func filter(_ entry: inout Entry, panel: UUID, index: Int, place: String) {
        let prior = changedPaths.contains(panel) ? nil : old[panel]?.slots[index]
        let sameDisplay = prior?.visible == true && prior?.tile == entry.tile && prior?.kind == entry.kind
            && prior?.child == entry.child && prior?.showStatus == entry.showStatus
            && prior?.action?.navigation == entry.action?.navigation
            && prior?.longAction?.navigation == entry.longAction?.navigation
        if entry.visible && !sameDisplay {
            displayChanges.append(place)
            if !allowDisplay {
                if entry.kind == .regular {
                    entry.visible = false
                } else {
                    // Navigation keys derive visibility. A denied change here must
                    // instead close the affected root pages.
                    hideRoots(through: panel)
                }
            }
        }
        let hidden = !entry.visible && entry.kind == .regular
        if entry.display?.showLocked == true {
            let added = prior?.display != entry.display || (entry.visible && prior?.visible != true)
            if added { dynamicChanges.append("\(place) · 센서") }
            if added && (!allowDynamic || hidden) { entry.display?.showLocked = false }
        }
        if entry.appBackground?.showLocked == true {
            let added = prior?.visible != true || prior?.appBackground?.showLocked != true
                || prior?.appBackground?.target != entry.appBackground?.target
            if added { dynamicChanges.append("\(place) · 앱 실행 상태") }
            if hidden || (added && !allowDynamic) { entry.appBackground?.showLocked = false }
        }
        if entry.battery?.showLocked == true {
            let added = prior?.visible != true || prior?.battery?.showLocked != true
                || prior?.battery?.target != entry.battery?.target
            if added { dynamicChanges.append("\(place) · 주변 기기 배터리 잔량") }
            if hidden || (added && !allowDynamic) { entry.battery?.showLocked = false }
        }
        if entry.serviceLocked == true {
            let added = prior?.serviceLocked != true || prior?.serviceDisplay != entry.serviceDisplay
            if added { dynamicChanges.append("\(place) · 서비스 상태") }
            if hidden || (added && !allowDynamic) { entry.serviceLocked = nil }
        }
        for hold in [false, true] {
            let action = hold ? entry.longAction : entry.action
            let before = hold ? prior?.longAction : prior?.action
            let label = "\(place) · \(hold ? "길게" : "짧게")"
            if hold ? entry.longHomeStatusLocked : entry.homeStatusLocked {
                let previouslyAllowed = hold ? prior?.longHomeStatusLocked : prior?.homeStatusLocked
                let added = previouslyAllowed != true || before?.homeTarget != action?.homeTarget
                    || (entry.homeStatusAllowed(longPress: hold) && prior?.homeStatusAllowed(longPress: hold) != true)
                if added { dynamicChanges.append("\(label) · 기기 상태") }
                if hidden || (added && !allowDynamic) {
                    if hold { entry.longHomeStatusLocked = false } else { entry.homeStatusLocked = false }
                }
            }
            guard let action, let revoked = action.withoutLockedExecution else { continue }
            var added = before != action
            if case .quota(let binding) = action {
                added = added || (binding.target == .all ? !newAccounts.isEmpty : newAccounts.contains(binding.target))
            }
            if added { executionChanges.append("\(label) · \(action.lockedTarget)") }
            // A mute grant can also reveal Discord state automatically.
            let revealsState = action.isDiscord && (added || prior?.serviceDisplay != entry.serviceDisplay)
            if revealsState { dynamicChanges.append("\(label) · Discord 상태") }
            if hidden || (added && !allowExecution) || (revealsState && !allowDynamic) {
                if hold { entry.longAction = revoked } else { entry.action = revoked }
            }
        }
        if case .preset(var preset)? = entry.action {
            preset.item.visible = entry.visible
            entry.action = .preset(preset)
        }
    }

    private mutating func hideRoots(through panel: UUID) {
        var queue = [panel]
        while let id = queue.popLast() {
            guard hiddenAncestors.insert(id).inserted else { continue }
            lockedPages.remove(id)
            if start == id { start = nil }
            for link in entrances[id] ?? [] { queue.append(link.page) }
        }
    }
}

extension Board {
    /// Guard the normal route to previously dormant keys as well as the lock-screen route.
    func opensNewRoute(since previous: Board, to keys: [UUID: [Int: Entry]]) -> Bool {
        guard !keys.isEmpty else { return false }
        return [false, true].contains { locked in
            let protected = Set(keys.compactMap { id, entries in
                !locked || entries.values.contains(where: { $0.hasLockGrant }) ? id : nil
            })
            guard !protected.isEmpty else { return false }
            return addsRoute(since: previous, to: protected, locked: locked)
        }
    }

    private func addsRoute(since previous: Board, to protected: Set<UUID>, locked: Bool) -> Bool {
        let known = previous.restoreRoutes(locked: locked)
        var changed = Set<UUID>()
        var children: [UUID: [UUID]] = [:]
        for (folder, links) in restoreRoutes(locked: locked) {
            if !links.isSubset(of: known[folder] ?? []) { changed.insert(folder) }
            for link in links { children[link.page, default: []].append(folder) }
        }
        var queue = Array(changed)
        while let id = queue.popLast() {
            for child in children[id] ?? [] where changed.insert(child).inserted { queue.append(child) }
        }
        return !changed.isDisjoint(with: protected)
    }
}

extension Entry {
    /// For comparing definitions. The visibility of navigation keys is derived, so it does not count.
    var withoutLockGrants: Entry {
        var entry = self
        entry.revokeLockGrants()
        entry.visible = false
        return entry
    }

    var hasLockGrant: Bool {
        var entry = self
        if entry.serviceLocked == false { entry.serviceLocked = nil } // Same as absent.
        var revoked = entry
        revoked.revokeLockGrants()
        return revoked != entry
    }

    /// Ends every permission for the lock screen. `Board` derives the visibility of navigation keys.
    mutating func revokeLockGrants() {
        if kind == .regular { visible = false }
        homeStatusLocked = false
        longHomeStatusLocked = false
        serviceLocked = nil
        display?.showLocked = false
        appBackground?.showLocked = false
        battery?.showLocked = false
        if let safe = action?.withoutLockedExecution { action = safe }
        if let safe = longAction?.withoutLockedExecution { longAction = safe }
        if case .preset(var preset)? = action {
            preset.item.visible = visible
            action = .preset(preset)
        }
    }
}

private extension KeyAction {
    var navigation: KeyAction? {
        switch self {
        case .folder, .previousPage, .nextPage: self
        default: nil
        }
    }

    var isDiscord: Bool {
        if case .discord = self { return true }
        return false
    }

    var lockedTarget: String {
        switch self {
        case .ha(let value): value.directedLabel
        case .preset(let value): value.item.entityID
        case .discord: "Discord 음소거"
        case .quota(let value): "사용량 갱신 (\(value.target.rawValue))"
        default: ""
        }
    }

}

extension KeyAction {
    var withoutLockedExecution: KeyAction? {
        switch self {
        case .ha(var value) where value.controlLocked:
            value.controlLocked = false
            return .ha(value)
        case .preset(var value) where value.item.controlLocked:
            value.item.controlLocked = false
            return .preset(value)
        case .discord(var value) where value.muteWhileLocked:
            value.muteWhileLocked = false
            return .discord(value)
        case .quota(var value) where value.allowLocked:
            value.allowLocked = false
            return .quota(value)
        default: return nil
        }
    }
}
