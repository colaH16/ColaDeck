import DeckCore
import Foundation

// AC-049

/// One gesture of a key.
struct LockInput: Hashable {
    let page: UUID
    let index: Int
    let longPress: Bool
}

/// A single edit of what the lock screen may show or do. The last value switches it on or off.
enum LockChange: Equatable {
    case execute(Set<LockInput>, Bool)
    case visible(UUID, Int, Bool)
    /// The live value of a key.
    case sensor(UUID, Int, Bool)
    /// The Discord, OBS or usage state chosen for a key.
    case service(UUID, Int, Bool)
    case appBackground(UUID, Int, Bool)
    case battery(UUID, Int, Bool)
    /// The state of the device or preset that a gesture controls.
    case home(LockInput, Bool)
    case page(UUID, Bool)
}

/// Whether a gesture may run while locked. Connections are not considered.
struct LockCheck {
    /// The permission stored for this gesture, even if it has no effect right now. Always false for
    /// folder and page keys, which follow visibility and have no permission of their own.
    let granted: Bool
    /// Whether everything that the permission needs is in place, granted or not.
    let canGrant: Bool
    let reason: String
}

/// A change that was worked out but not saved. Valid only while the board is still `before`.
struct LockPlan {
    let before: Board
    let after: Board
    let change: LockChange
    /// What to read before confirming. Never contains live values, servers or entity IDs.
    let details: [String]
}

enum LockPolicyError: LocalizedError, Equatable {
    case missingKey, missingPage, unchanged, invalid
    case blocked(String)

    var errorDescription: String? {
        switch self {
        case .missingKey: "키를 찾을 수 없습니다. 목록을 다시 확인하세요."
        case .missingPage: "페이지를 찾을 수 없습니다. 목록을 다시 확인하세요."
        case .unchanged: "바뀔 내용이 없습니다."
        case .invalid: "잠금 설정을 바꿀 수 없습니다. 이전 배치를 유지합니다."
        case .blocked(let reason): reason
        }
    }
}

// MARK: - Policy

enum LockPolicy {
    private static let needsVisible = "‘잠금 중 표시’를 먼저 켜세요."

    static func check(_ input: LockInput, in board: Board) -> LockCheck {
        let place = LockPlace(page: input.page, index: input.index)
        return check(key(at: place, in: board), longPress: input.longPress,
                     isReachable: key(at: place, in: board, locked: true) != nil,
                     accounts: board.quotaAccounts(locked: true))
    }

    /// Works on a copy. If any part of the change is not allowed, all of it fails.
    static func plan(_ change: LockChange, in board: Board) throws -> LockPlan {
        var after = board
        let direct: LockMap
        do {
            direct = try apply(change, to: &after)
        } catch let error as LockPolicyError {
            throw error
        } catch {
            throw LockPolicyError.invalid
        }
        guard after != board else { throw LockPolicyError.unchanged }
        let report = LockReport(before: board, after: after)
        return LockPlan(before: board, after: after, change: change, details: report.lines(for: change, direct: direct))
    }

    // MARK: Checks

    /// `isReachable` says whether a locked route leads to the visible key.
    fileprivate static func check(_ entry: Entry?, longPress: Bool, isReachable: Bool,
                                  accounts: @autoclosure () -> Set<QuotaTarget>) -> LockCheck {
        func unavailable(_ reason: String) -> LockCheck {
            LockCheck(granted: false, canGrant: false, reason: reason)
        }
        let navigation = "이동 동작은 실행 허용 없이 ‘잠금 중 표시’와 경로를 따릅니다."
        guard let entry else { return unavailable("빈 칸입니다.") }
        guard entry.kind == .regular else { return unavailable(navigation) }

        let action = entry.bound(longPress: longPress)
        var blocker: String?
        if !entry.visible {
            blocker = needsVisible
        } else if !isReachable {
            blocker = "잠금 화면에서 갈 수 없는 키입니다."
        }
        switch action {
        case nil:
            if longPress, entry.discord?.action.temporary == true {
                return unavailable("누르는 동안 쓰는 키에는 길게 누르기가 없습니다.")
            }
            if longPress, entry.integratedOBS != nil { return unavailable("OBS는 잠금 중에 제어할 수 없습니다.") }
            return unavailable("지정한 동작이 없습니다.")
        case .folder?, .previousPage?, .nextPage?:
            return unavailable(navigation)
        case .obs?:
            return unavailable("OBS는 잠금 중에 제어할 수 없습니다.")
        case .local?, .multi?:
            return unavailable("잠금 중에는 실행되지 않는 동작입니다.")
        case .ha(let binding)?:
            guard binding.canTogglePower else { return unavailable("상태만 표시하는 기기입니다.") }
        case .discord(let binding)?:
            if binding.action.temporary { return unavailable("누르는 동안 쓰는 동작은 잠금 중에 허용할 수 없습니다.") }
            guard binding.action == .mute else { return unavailable("Discord는 음소거만 허용할 수 있습니다.") }
        case .preset?:
            // A preset folder is reachable only through a key that may control its climate.
            if entry.visible, !isReachable {
                blocker = "잠금 중 제어를 허용한 같은 에어컨 키로 이 폴더를 열 수 있어야 합니다."
            }
        case .quota(let binding)?:
            if blocker == nil {
                let shown = accounts()
                if binding.target == .all ? shown.isEmpty : !shown.contains(binding.target) {
                    blocker = "잠금 화면에 이 계정의 사용량을 먼저 표시하세요."
                }
            }
        }

        let granted = Self.isGranted(action)
        let reason: String
        if let blocker {
            reason = granted ? "허용했지만 지금은 작동하지 않습니다. \(blocker)" : blocker
        } else {
            reason = granted ? "잠금 중 실행을 허용했습니다." : "잠금 중 실행을 허용할 수 있습니다."
        }
        return LockCheck(granted: granted, canGrant: blocker == nil, reason: reason)
    }

    static func isGranted(_ action: KeyAction?) -> Bool {
        switch action {
        case .ha(let binding)?: binding.controlLocked
        case .preset(let preset)?: preset.item.controlLocked
        case .discord(let binding)?: binding.muteWhileLocked
        case .quota(let binding)?: binding.allowLocked
        default: false
        }
    }

    // MARK: Edits

    /// Returns what the user asked for, without its consequences.
    private static func apply(_ change: LockChange, to board: inout Board) throws -> LockMap {
        switch change {
        case .execute(let inputs, let on):
            return try execute(inputs, on, in: &board)

        case .visible(let page, let index, let on):
            let before = board
            let place = LockPlace(page: page, index: index)
            try edit(place, in: &board) { entry in
                guard entry.kind == .regular else {
                    throw LockPolicyError.blocked("폴더와 이동 키의 표시는 자동으로 정해집니다.")
                }
                // Permissions left on a hidden key must not come back with it either.
                if !on || !entry.visible { entry = withoutGrants(entry) }
                entry.visible = on
                if case .preset(var preset)? = entry.action {
                    preset.item.visible = on
                    entry.action = .preset(preset)
                }
            }
            try settleFolderKeys(in: &board, since: before)
            return [place: [.shown]]

        case .sensor(let page, let index, let on):
            let place = LockPlace(page: page, index: index)
            try edit(place, in: &board) { entry in
                guard entry.display != nil else { throw LockPolicyError.blocked("동적 정보가 없는 키입니다.") }
                if on { try requireVisible(entry) }
                entry.display?.showLocked = on
            }
            return [place: [.value]]

        case .appBackground(let page, let index, let on):
            let place = LockPlace(page: page, index: index)
            try edit(place, in: &board) { entry in
                guard entry.appBackground != nil else { throw LockPolicyError.blocked("앱 실행 배경이 없는 키입니다.") }
                if on { try requireVisible(entry) }
                entry.appBackground?.showLocked = on
            }
            return [place: [.appBackground]]

        case .battery(let page, let index, let on):
            let place = LockPlace(page: page, index: index)
            try edit(place, in: &board) { entry in
                guard entry.battery?.target != nil else { throw LockPolicyError.blocked("배터리 대상이 없는 키입니다.") }
                if on { try requireVisible(entry) }
                entry.battery?.showLocked = on
            }
            return [place: [.battery]]

        case .service(let page, let index, let on):
            let place = LockPlace(page: page, index: index)
            try edit(place, in: &board) { entry in
                guard entry.choosesService, entry.serviceDisplay != .fixed else {
                    throw LockPolicyError.blocked("표시할 상태를 직접 고른 키만 바꿀 수 있습니다.")
                }
                if on { try requireVisible(entry) }
                if (entry.serviceLocked == true) != on { entry.serviceLocked = on ? true : nil }
            }
            return [place: [.service]]

        case .home(let input, let on):
            let place = LockPlace(page: input.page, index: input.index)
            try edit(place, in: &board) { entry in
                switch entry.bound(longPress: input.longPress) {
                case .ha?, .preset?: break
                default: throw LockPolicyError.blocked("Home Assistant 동작이 아닙니다.")
                }
                if on { try requireVisible(entry) }
                if input.longPress { entry.longHomeStatusLocked = on } else { entry.homeStatusLocked = on }
                guard !on || entry.homeStatusAllowed(longPress: input.longPress) else {
                    throw LockPolicyError.blocked("같은 기기의 동적 정보가 잠금 중 숨겨져 있습니다. 먼저 표시하세요.")
                }
            }
            return [place: [.home(input.longPress)]]

        case .page(let id, let on):
            guard board.pages.contains(id) else { throw LockPolicyError.missingPage }
            guard board.lockedPages.contains(id) != on else { throw LockPolicyError.unchanged }
            guard !on || board.lockableKeyCount(id) > 0 else {
                throw LockPolicyError.blocked("잠금 중에 보이는 키가 없습니다. 키를 먼저 보이게 하세요.")
            }
            try board.setPageLocked(id, enabled: on)
            return [:]
        }
    }

    /// Every input is checked against the board as it was, so no input can prepare the way for another.
    private static func execute(_ inputs: Set<LockInput>, _ on: Bool, in board: inout Board) throws -> LockMap {
        let original = board
        let gestures = Dictionary(grouping: inputs) { LockPlace(page: $0.page, index: $0.index) }
        guard gestures.keys.allSatisfy({ key(at: $0, in: original) != nil }) else { throw LockPolicyError.missingKey }
        var direct: LockMap = [:]
        for place in LockPlace.all(in: original) {
            guard let selected = gestures[place] else { continue }
            try edit(place, in: &board) { entry in
                for isLong in [false, true] where selected.contains(where: { $0.longPress == isLong }) {
                    let input = LockInput(page: place.page, index: place.index, longPress: isLong)
                    let status = check(input, in: original)
                    guard !on || status.canGrant, entry.kind == .regular,
                          let action = setting(on, for: entry.bound(longPress: isLong)) else {
                        let name = BoardPlace.location(of: place.index, on: place.page, in: original)
                        throw LockPolicyError.blocked("\(name) · \(LockReport.gesture(isLong)): \(status.reason)")
                    }
                    if isLong { entry.longAction = action } else { entry.action = action }
                    if status.granted != on { direct[place, default: []].append(.runs(isLong)) }
                }
            }
        }
        return direct
    }

    /// Nil for actions that can have no permission.
    private static func setting(_ on: Bool, for action: KeyAction?) -> KeyAction? {
        switch action {
        case .ha(var binding)? where binding.canTogglePower:
            binding.controlLocked = on
            return .ha(binding)
        case .preset(var preset)?:
            preset.item.controlLocked = on
            return .preset(preset)
        case .discord(var binding)? where binding.action == .mute:
            binding.muteWhileLocked = on
            return .discord(binding)
        case .quota(var binding)?:
            binding.allowLocked = on
            return .quota(binding)
        default:
            return nil
        }
    }

    private static func withoutGrants(_ entry: Entry) -> Entry {
        var result = entry
        result.action = setting(false, for: entry.action) ?? entry.action
        result.longAction = setting(false, for: entry.longAction) ?? entry.longAction
        result.display?.showLocked = false
        if entry.serviceLocked == true { result.serviceLocked = nil }
        result.appBackground?.showLocked = false
        result.battery?.showLocked = false
        result.homeStatusLocked = false
        result.longHomeStatusLocked = false
        return result
    }

    /// Folder keys appear and disappear with the keys inside. `Board` keeps the permission to show their
    /// live value, which would then return unasked.
    private static func settleFolderKeys(in board: inout Board, since before: Board) throws {
        for page in board.pages + board.folderIDs {
            let old = before.activeSlots(page)
            for (index, slot) in board.activeSlots(page).enumerated() {
                guard let entry = slot, entry.kind == .folder, old[index]?.visible != entry.visible else { continue }
                let settled = withoutGrants(entry)
                if settled != entry { try board.set(settled, at: index, on: page) }
            }
        }
    }

    private static func requireVisible(_ entry: Entry) throws {
        guard entry.visible else { throw LockPolicyError.blocked(needsVisible) }
    }

    private static func edit(_ place: LockPlace, in board: inout Board,
                             _ change: (inout Entry) throws -> Void) throws {
        guard let old = key(at: place, in: board) else { throw LockPolicyError.missingKey }
        var new = old
        try change(&new)
        if new != old { try board.set(new, at: place.index, on: place.page) }
    }

    fileprivate static func key(at place: LockPlace, in board: Board, locked: Bool = false) -> Entry? {
        let slots = board.activeSlots(place.page, locked: locked)
        return slots.indices.contains(place.index) ? slots[place.index] : nil
    }
}

private extension Entry {
    func bound(longPress: Bool) -> KeyAction? { longPress ? longAction : action }
}

// MARK: - Details

private struct LockPlace: Hashable {
    let page: UUID
    let index: Int

    /// Every slot in board order.
    static func all(in board: Board) -> [LockPlace] {
        (board.pages + board.folderIDs).flatMap { page in
            (0..<board.grid.keyCount).map { LockPlace(page: page, index: $0) }
        }
    }
}

/// Something a key shows or does while locked. The flag stands for the long press.
private enum LockEffect: Hashable {
    case shown
    case opens(Bool)
    case runs(Bool)
    case value
    case service
    case appBackground
    case battery
    case home(Bool)
}

private typealias LockMap = [LockPlace: [LockEffect]]

/// The permissions stored in a board, and what really shows or works by them.
private struct LockState {
    private(set) var grants: LockMap = [:]
    private(set) var effects: LockMap = [:]

    init(_ board: Board) {
        let accounts = board.quotaAccounts(locked: true)
        for page in board.pages + board.folderIDs {
            let open = board.activeSlots(page, locked: true)
            for (index, slot) in board.activeSlots(page).enumerated() {
                guard let entry = slot else { continue }
                let place = LockPlace(page: page, index: index)
                let stored = Self.grants(of: entry)
                if !stored.isEmpty { grants[place] = stored }
                guard open[index] != nil else { continue }

                var active: [LockEffect] = [.shown]
                for isLong in [false, true] {
                    if entry.folderTarget(longPress: isLong) != nil,
                       board.canEnter(from: page, index: index, longPress: isLong, locked: true) {
                        active.append(.opens(isLong))
                    }
                    let run = LockPolicy.check(entry, longPress: isLong, isReachable: true, accounts: accounts)
                    if run.granted, run.canGrant { active.append(.runs(isLong)) }
                }
                if entry.shownDisplay(locked: true) != nil { active.append(.value) }
                if entry.appBackground?.showLocked == true { active.append(.appBackground) }
                if entry.battery?.showLocked == true { active.append(.battery) }
                if entry.shownService(locked: true) != nil { active.append(.service) }
                for isLong in [false, true] where entry.homeStatusAllowed(longPress: isLong) {
                    active.append(.home(isLong))
                }
                effects[place] = active
            }
        }
    }

    private static func grants(of entry: Entry) -> [LockEffect] {
        var found: [LockEffect] = []
        for isLong in [false, true] where LockPolicy.isGranted(entry.bound(longPress: isLong)) {
            found.append(.runs(isLong))
        }
        if entry.display?.showLocked == true { found.append(.value) }
        if entry.appBackground?.showLocked == true { found.append(.appBackground) }
        if entry.battery?.showLocked == true { found.append(.battery) }
        if entry.serviceLocked == true { found.append(.service) }
        if entry.homeStatusLocked { found.append(.home(false)) }
        if entry.longHomeStatusLocked { found.append(.home(true)) }
        return found
    }
}

/// Puts the difference between two boards into words.
private struct LockReport {
    private let before: Board
    private let after: Board
    private let old: LockState
    private let new: LockState
    private let names: [UUID: String]
    private let places: [LockPlace]

    init(before: Board, after: Board) {
        self.before = before
        self.after = after
        old = LockState(before)
        new = LockState(after)
        names = FolderLinks.names(in: after)
        places = LockPlace.all(in: after)
    }

    static func gesture(_ isLong: Bool) -> String { isLong ? "길게 누르기" : "짧게 누르기" }

    func lines(for change: LockChange, direct: LockMap) -> [String] {
        let on: Bool
        var changedPage: UUID?
        var lines: [String]
        switch change {
        case .page(let id, let value):
            on = value
            changedPage = id
            lines = ["\(name(id)): 잠금 중 표시 \(on ? "켬" : "끔")"]
        case .execute(_, let value), .visible(_, _, let value), .sensor(_, _, let value),
             .service(_, _, let value), .appBackground(_, _, let value), .battery(_, _, let value), .home(_, let value):
            on = value
            lines = list(on ? "허용" : "해제", direct)
        }

        let cleared = subtract([new.grants, direct], from: old.grants)
        let opened = subtract([old.effects, direct], from: new.effects)
        let closed = subtract([new.effects, direct, cleared], from: old.effects)
        lines += list("함께 해제", cleared)
        lines += pageLines(changedPage: changedPage)
        lines += list("새로 열림", opened)
        lines += list("닫힘", closed)
        if closed.contains(where: { place, effects in effects.contains { new.grants[place]?.contains($0) == true } }) {
            lines.append("닫힌 항목의 허용 설정은 남아 있어, 경로나 조건이 돌아오면 다시 적용됩니다.")
        }

        if on {
            if !subtract([new.effects], from: direct).isEmpty
                || changedPage.map({ !after.reachableLockedPages.contains($0) }) == true {
                lines.append("지금은 잠금 화면에서 갈 수 없습니다. 경로가 열리면 적용됩니다.")
            }
            lines += cautions(for: [direct, opened])
            lines.append("허용한 항목은 잠금 중에 누구나 보거나 쓸 수 있습니다.")
        } else if !opened.isEmpty {
            lines += cautions(for: [opened])
        }
        let edited = Set(direct.keys.map(\.page))
        return lines + after.folderIDs.filter(edited.contains).flatMap(usage)
    }

    // MARK: Lines

    private func list(_ title: String, _ map: LockMap) -> [String] {
        places.compactMap { place in
            guard let effects = map[place], let entry = LockPolicy.key(at: place, in: after) else { return nil }
            let labels = effects.map { label($0, of: entry) }.joined(separator: ", ")
            return "\(title): \(name(place.page)) · \(place.index + 1)번 ‘\(entry.tile.listName)’ · \(labels)"
        }
    }

    private func pageLines(changedPage: UUID?) -> [String] {
        var lines = before.lockedPages.filter { !after.lockedPages.contains($0) && $0 != changedPage }
            .map { "\(name($0)): 보이는 키가 없어 잠금 중 표시도 꺼짐" }
        if before.activeLockedStart != after.activeLockedStart {
            lines.append(after.activeLockedStart.map { "잠금 시작 페이지: \(name($0))" }
                ?? "잠금 시작 페이지가 없어져 잠금 중 모든 키가 꺼집니다.")
        }
        let old = before.reachableLockedPages, new = after.reachableLockedPages
        lines += after.pages.filter { new.contains($0) && !old.contains($0) }.map { "페이지 경로 열림: \(name($0))" }
        lines += after.pages.filter { old.contains($0) && !new.contains($0) }.map { "페이지 경로 닫힘: \(name($0))" }
        return lines
    }

    /// Where an edited folder is used, and the pages that lead to it.
    private func usage(of folder: UUID) -> [String] {
        let uses = FolderUsage.active(of: folder, in: after)
        guard !uses.isEmpty else { return ["\(name(folder)): 여는 키 없음"] }
        let all = roots(of: folder, locked: false).map(name).joined(separator: ", ")
        let open = roots(of: folder, locked: true).map(name).joined(separator: ", ")
        return ["\(name(folder)): \(uses.count)곳에서 사용하며 모두 함께 바뀜"]
            + uses.map { "사용 위치: \($0.text(names: names))" }
            + ["연결된 페이지: \(all.isEmpty ? "없음" : all) · 잠금 중 경로: \(open.isEmpty ? "없음" : open)"]
    }

    private func roots(of folder: UUID, locked: Bool) -> [UUID] {
        var seen: Set<UUID> = [folder]
        var queue = [folder]
        while let next = queue.popLast() {
            var sources = after.references(to: next).filter {
                !locked || after.canEnter(from: $0.page, index: $0.index, longPress: $0.isLong, locked: true)
            }
            // Multi-actions never run while locked.
            if !locked { sources += after.multis(opening: next).flatMap { after.multiReferences(to: $0.id) } }
            for source in sources where after.grid.position(of: source.index) != nil
                && seen.insert(source.page).inserted { queue.append(source.page) }
        }
        return after.pages.filter(seen.contains)
    }

    private func cautions(for maps: [LockMap]) -> [String] {
        var found: [String] = []
        for place in places {
            for case .runs(let isLong) in maps.flatMap({ $0[place] ?? [] }) {
                let text: String
                switch LockPolicy.key(at: place, in: after)?.bound(longPress: isLong) {
                case .ha(let binding)? where binding.entityID.hasPrefix("switch."):
                    text = "스위치·콘센트는 연결된 다른 기기를 조작할 수 있습니다."
                case .preset?:
                    text = "장면·스크립트는 다른 기기도 조작할 수 있습니다."
                case .discord?:
                    text = "음소거만 켤 수 있고 해제할 수 없습니다. 마이크 상태나 경고가 보일 수 있습니다."
                default:
                    continue
                }
                if !found.contains(text) { found.append(text) }
            }
        }
        return found
    }

    // MARK: Names

    private func name(_ id: UUID) -> String {
        let name = names[id] ?? BoardPlace.label(for: id, in: after)
        return after.folderName(id) == nil ? name : "폴더 \(name)"
    }

    private func label(_ effect: LockEffect, of entry: Entry) -> String {
        switch effect {
        case .shown:
            return "키 표시"
        case .opens(let isLong):
            return "\(Self.gesture(isLong)) \(entry.folderTarget(longPress: isLong).map(name) ?? "폴더") 열기"
        case .runs(let isLong):
            return "\(Self.gesture(isLong)) \(title(of: entry.bound(longPress: isLong))) 실행"
        case .value:
            return "\(entry.display?.kind.menuTitle ?? "동적 정보") 표시"
        case .appBackground: return "배경에 앱 실행 상태 표시"
        case .battery: return "주변 기기 배터리 잔량 표시"
        case .service:
            let title = entry.serviceDisplay?.editorTitle ?? "상태"
            return entry.serviceDisplay?.quotaTarget == nil ? "\(title) 표시" : "\(title) 사용량 표시"
        case .home(let isLong):
            return "\(Self.gesture(isLong)) 기기 상태 표시"
        }
    }

    private func title(of action: KeyAction?) -> String {
        switch action {
        case .ha(let binding)?:
            let domains = ["climate": "에어컨·난방", "fan": "팬", "light": "조명", "switch": "스위치·콘센트"]
            return "\(domains[String(binding.entityID.prefix { $0 != "." })] ?? "기기") \(binding.fixedPowerTitle ?? "전원")"
        case .preset(let preset)?: return "프리셋 ‘\(preset.item.title)’"
        case .discord(let binding)?: return "Discord \(binding.action.title)"
        case .quota(let binding)?: return binding.target.refreshTitle
        default: return "동작"
        }
    }

    private func subtract(_ others: [LockMap], from map: LockMap) -> LockMap {
        var result: LockMap = [:]
        for (place, effects) in map {
            let left = effects.filter { effect in !others.contains { $0[place]?.contains(effect) == true } }
            if !left.isEmpty { result[place] = left }
        }
        return result
    }
}
