import DeckCore
import Foundation

/// A key position on a page or in a folder.
struct EditorSlot: Hashable, Sendable {
    var page: UUID
    var index: Int
}

/// The steps that can be undone and redone, `limit` in total. Only values: nothing here saves or runs a key.
/// Unsaved input is always undone before saved edits, each newest first. Redo goes exactly the other way.
struct EditorHistory {
    static let limit = 50

    /// Nil stands for a key without unsaved input.
    struct DraftChange: Equatable {
        var before: TileDraft?
        var after: TileDraft?
    }

    struct BoardChange {
        var before: Board
        var after: Board
        /// Only a backup restore must recheck external targets on undo and redo (AC-058).
        var isRestore = false
        /// The key to show after undo or redo.
        var slot: EditorSlot?
        /// Where that key was dropped. The input of both keys traded places as well.
        var destination: EditorSlot?
        /// A different visible key at the same position can expose different content.
        var pastedSlots: [EditorSlot] = []
        /// Other effects on unsaved input, by the slots from before the change.
        var drafts: [EditorSlot: DraftChange] = [:]
    }

    enum Change {
        case draft(EditorSlot, DraftChange)
        case board(BoardChange)
    }

    struct Step {
        /// Grows with every recorded step, and stays the same when a step is undone or redone.
        let serial: Int
        let title: String
        var change: Change

        var draftSlot: EditorSlot? {
            if case .draft(let slot, _) = change { slot } else { nil }
        }
    }

    private var drafts: [Step] = []
    private var boards: [Step] = []
    private var undone: [Step] = []
    private var lastSerial = 0
    /// The typing that still extends the last step. Any other step, undo, redo or saved edit ends it.
    private var openTyping: UUID?

    var nextUndo: Step? { drafts.last ?? boards.last }
    var nextRedo: Step? { undone.last }

    /// Changes with the same `typing` in a row are one step.
    mutating func record(_ title: String, _ change: Change, typing: UUID? = nil) {
        if let typing, typing == openTyping, extendLast(with: change) { return }
        openTyping = typing
        lastSerial += 1
        undone = []
        append(Step(serial: lastSerial, title: title, change: change))
        while drafts.count + boards.count > Self.limit {
            if let draft = drafts.first, draft.serial < boards.first?.serial ?? .max {
                drafts.removeFirst()
            } else {
                boards.removeFirst()
            }
        }
    }

    /// Fails if the last step is about another key or state. A step that ends where it began is dropped.
    private mutating func extendLast(with change: Change) -> Bool {
        guard case .draft(let slot, let new) = change, let last = drafts.indices.last,
              case .draft(let lastSlot, var merged) = drafts[last].change,
              lastSlot == slot, merged.after == new.before else { return false }
        merged.after = new.after
        if merged.before == merged.after {
            drafts.removeLast()
            openTyping = nil
        } else {
            drafts[last].change = .draft(slot, merged)
        }
        return true
    }

    /// Call after `nextUndo` was applied.
    mutating func finishUndo() {
        openTyping = nil
        if let step = drafts.popLast() ?? boards.popLast() { undone.append(step) }
    }

    /// Call after `nextRedo` was applied.
    mutating func finishRedo() {
        openTyping = nil
        if let step = undone.popLast() { append(step) }
    }

    mutating func dropRedo() {
        undone = []
    }

    private mutating func append(_ step: Step) {
        if step.draftSlot == nil { boards.append(step) } else { drafts.append(step) }
    }

    // MARK: Unsaved input

    /// Orders keys by when they were last edited. Zero if that is too long ago.
    func lastEdit(of slot: EditorSlot) -> Int {
        drafts.last { $0.draftSlot == slot }?.serial ?? 0
    }

    /// Forgets how the input of a key came about, once the key itself was saved or replaced.
    mutating func removeDrafts(at slot: EditorSlot) {
        drafts.removeAll { $0.draftSlot == slot }
    }

    /// Lets the steps follow two keys that traded places.
    mutating func exchangeDrafts(_ first: EditorSlot, _ second: EditorSlot) {
        for index in drafts.indices {
            guard case .draft(let slot, let change) = drafts[index].change else { continue }
            if slot == first {
                drafts[index].change = .draft(second, change)
            } else if slot == second {
                drafts[index].change = .draft(first, change)
            }
        }
    }

    /// Applies what a saved edit did to unsaved input to the earlier input as well, so that undo
    /// brings back no dead link or withdrawn permission. Steps left without any effect are dropped.
    mutating func settleDrafts(in board: Board, _ settle: (EditorSlot, TileDraft) -> TileDraft?) {
        openTyping = nil
        drafts = drafts.compactMap { step in
            guard case .draft(let slot, let change) = step.change, board.contains(slot.page) else { return nil }
            let settled = DraftChange(before: change.before.flatMap { settle(slot, $0) },
                                      after: change.after.flatMap { settle(slot, $0) })
            guard settled.before != settled.after else { return nil }
            var step = step
            step.change = .draft(slot, settled)
            return step
        }
    }

    // MARK: Settings

    /// Press timing is a setting and no step of its own, so undoing an earlier edit must not change it.
    mutating func keepTiming(_ settings: LongPressSettings) {
        func updated(_ step: Step) -> Step {
            guard case .board(var change) = step.change else { return step }
            change.before.timing = settings
            change.before.usesCommonTiming = true
            change.after.timing = settings
            change.after.usesCommonTiming = true
            var step = step
            step.change = .board(change)
            return step
        }
        boards = boards.map(updated)
        undone = undone.map(updated)
    }
}

/// What keys may show or do while locked. Only tells whether a change would add to it.
/// Compares each gesture of each slot, so a permission never passes from one key to another unnoticed.
/// Only a key that moved within its page, or two that traded places, take theirs along.
struct LockGrants {
    /// What a Home Assistant action is about.
    private enum Home: Hashable {
        case device(server: UUID, entity: String)
        case preset(server: UUID, climate: String, entity: String)

        init?(_ action: KeyAction?) {
            switch action {
            case .ha(let binding)?:
                self = .device(server: binding.serverID, entity: binding.entityID)
            case .preset(let preset)?:
                self = .preset(server: preset.serverID, climate: preset.climateID, entity: preset.item.entityID)
            default:
                return nil
            }
        }
    }

    private enum Grant: Hashable {
        case start, shown
        /// The page or folder can be reached from the locked start page, by whatever keys.
        case reached
        case folder(UUID)
        case control(Home)
        /// The permission to show the entity's own state, even while something else holds it back.
        case homeStatus(Home)
        /// The state is really shown.
        case shownHomeStatus(Home)
        case mute
        case refresh(QuotaTarget)
        case value(KeyDisplay)
        case service(ServiceDisplay)
        case appBackground(AppTarget)
        case battery(BatteryTarget)
    }

    private struct Permission {
        var grant: Grant
        var isLong = false
    }

    private struct Place: Hashable {
        /// Nil for a single key.
        var page: UUID?
        /// Nil for a single key, and for what belongs to the whole page.
        var index: Int?
        var isLong = false
        /// Whether a locked route leads to the key. Permissions count without one too.
        var isReachable = false
        var grant: Grant
    }

    private var places: Set<Place> = []
    /// The keys of every page and folder, to tell a move from a change. Empty for a single key.
    private var keys: [UUID: [Entry?]] = [:]

    init() {}

    init(_ board: Board) {
        for page in board.pages + board.folderIDs {
            let slots = board.activeSlots(page)
            keys[page] = slots
            for (index, slot) in slots.enumerated() {
                guard let entry = slot else { continue }
                add(Self.permissions(of: entry), page: page, index: index)
            }
            for (index, slot) in board.activeSlots(page, locked: true).enumerated() {
                guard let entry = slot else { continue }
                var permissions = Self.permissions(of: entry)
                permissions.append(Permission(grant: .shown))
                for isLong in [false, true] {
                    guard let folder = entry.folderTarget(longPress: isLong) else { continue }
                    permissions.append(Permission(grant: .folder(folder), isLong: isLong))
                }
                add(permissions, page: page, index: index, isReachable: true)
            }
        }
        // Another first page can show other keys, even if both could be reached before.
        if let start = board.activeLockedStart, board.activeSlots(start, locked: true).contains(where: { $0 != nil }) {
            places.insert(Place(page: start, isReachable: true, grant: .start))
        }
        // A page without visible keys adds nothing until it gets one, which counts as shown.
        for id in Self.reached(in: board) where board.activeSlots(id, locked: true).contains(where: { $0 != nil }) {
            places.insert(Place(page: id, isReachable: true, grant: .reached))
        }
    }

    /// A single key, saved or not. Folder and page keys are shown by rules of the board, not by a choice.
    /// Where a key leads depends on the board as well, so it only counts there.
    init(_ entry: Entry) {
        add(Self.permissions(of: entry))
        if entry.kind == .regular, entry.visible { add([Permission(grant: .shown)]) }
    }

    func exceeds(_ other: LockGrants) -> Bool {
        !added(to: other).isEmpty
    }

    /// The pages and folders where this board allows more than the other one.
    func panels(exceeding other: LockGrants) -> Set<UUID> {
        Set(added(to: other).compactMap(\.page))
    }

    func union(_ other: LockGrants) -> LockGrants {
        var result = self
        result.places.formUnion(other.places)
        return result
    }

    private func added(to other: LockGrants) -> Set<Place> {
        let added = places.subtracting(other.places)
        let moved = Set(added.compactMap(\.page)).filter { onlyMovesKeys(on: $0, from: other) }
        // What belongs to the page as a whole counts even if its keys only moved.
        return added.filter { place in
            guard let page = place.page, place.index != nil else { return true }
            return !moved.contains(page)
        }
    }

    /// Whether the page differs only by exchanging two slots, one of which may be empty.
    private func onlyMovesKeys(on page: UUID, from other: LockGrants) -> Bool {
        guard let new = keys[page], let old = other.keys[page], new.count == old.count else { return false }
        let changed = new.indices.filter { new[$0] != old[$0] }
        return changed.count == 2 && new[changed[0]] == old[changed[1]] && new[changed[1]] == old[changed[0]]
    }

    private mutating func add(_ permissions: [Permission], page: UUID? = nil, index: Int? = nil,
                              isReachable: Bool = false) {
        for permission in permissions {
            places.insert(Place(page: page, index: index, isLong: permission.isLong, isReachable: isReachable,
                                grant: permission.grant))
        }
    }

    /// The pages the board can reach while locked, and the folders that visible keys open from them.
    private static func reached(in board: Board) -> Set<UUID> {
        var seen: Set<UUID> = []
        var queue = Array(board.reachableLockedPages)
        while let id = queue.popLast() {
            guard seen.insert(id).inserted else { continue }
            for (index, slot) in board.activeSlots(id, locked: true).enumerated() {
                guard let entry = slot else { continue }
                for longPress in [false, true] {
                    if let folder = entry.folderTarget(longPress: longPress),
                       board.canEnter(from: id, index: index, longPress: longPress, locked: true) {
                        queue.append(folder)
                    }
                }
            }
        }
        return seen
    }

    private static func permissions(of entry: Entry) -> [Permission] {
        var permissions: [Permission] = []
        for isLong in [false, true] {
            func add(_ grant: Grant) { permissions.append(Permission(grant: grant, isLong: isLong)) }
            let action = isLong ? entry.longAction : entry.action
            switch action {
            case .discord(let binding)? where binding.muteWhileLocked: add(.mute)
            case .quota(let binding)? where binding.allowLocked: add(.refresh(binding.target))
            default: break
            }
            guard let home = Home(action) else { continue }
            if controlsLocked(action) { add(.control(home)) }
            if isLong ? entry.longHomeStatusLocked : entry.homeStatusLocked { add(.homeStatus(home)) }
            if entry.homeStatusAllowed(longPress: isLong) { add(.shownHomeStatus(home)) }
        }
        if let display = entry.display, display.showLocked { permissions.append(Permission(grant: .value(display))) }
        if let background = entry.appBackground, background.showLocked {
            permissions.append(Permission(grant: .appBackground(background.target)))
        }
        if let battery = entry.battery, battery.showLocked, let target = battery.target {
            permissions.append(Permission(grant: .battery(target)))
        }
        if entry.serviceLocked == true, let service = entry.serviceDisplay {
            permissions.append(Permission(grant: .service(service)))
        }
        return permissions
    }

    private static func controlsLocked(_ action: KeyAction?) -> Bool {
        switch action {
        case .ha(let binding)?: return binding.controlLocked
        case .preset(let preset)?: return preset.item.controlLocked
        default: return false
        }
    }
}

extension Board {
    /// No file access. Navigation, media, URLs and shortcuts to the current app
    /// have no disk target. Include unused lists since restore replaces the library.
    var hasHistoryDiskTargets: Bool {
        func needsDisk(_ action: LocalAction) -> Bool {
            if case .shortcut(let binding) = action { return binding.target != .current }
            return action.path != nil
        }
        for panel in pages + folderIDs {
            for case let entry? in slots(panel) {
                if entry.appBackground != nil { return true }
                for case let .local(action)? in [entry.action, entry.longAction] where needsDisk(action) { return true }
            }
        }
        return multis.contains { list in
            list.steps.contains { step in
                if case .local(let action, _) = step.command { return needsDisk(action) }
                return false
            }
        }
    }
}
