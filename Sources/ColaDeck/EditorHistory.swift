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
        /// The key to show after undo or redo.
        var slot: EditorSlot?
        /// Where that key was dropped. The input of both keys traded places as well.
        var destination: EditorSlot?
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
/// Counts by page and not by slot, so that moving a key within its page adds nothing.
struct LockGrants {
    private enum Grant: Hashable {
        case start, shown
        /// The page or folder can be reached from the locked start page, by whatever keys.
        case reached
        case folder(UUID)
        case power(server: UUID, entity: String)
        case preset(server: UUID, climate: String, entity: String)
        case mute
        case refresh(QuotaTarget)
        case value(KeyDisplay)
        case service(ServiceDisplay)
    }

    private struct Place: Hashable {
        var page: UUID?
        /// Whether a locked route leads to the key. Permissions count without one too.
        var isReachable = false
        var grant: Grant
    }

    private var counts: [Place: Int] = [:]

    init() {}

    init(_ board: Board) {
        for page in board.pages + board.folderIDs {
            for case let entry? in board.slots(page) {
                for grant in Self.permissions(of: entry) { add(Place(page: page, grant: grant)) }
            }
            for case let entry? in board.slots(page, locked: true) {
                let folders = [false, true].compactMap { entry.folderTarget(longPress: $0) }.map(Grant.folder)
                for grant in Self.permissions(of: entry) + folders + [.shown] {
                    add(Place(page: page, isReachable: true, grant: grant))
                }
            }
        }
        // Another first page can show other keys, even if both could be reached before.
        if board.slots(board.lockedStart, locked: true).contains(where: { $0 != nil }) {
            add(Place(page: board.lockedStart, isReachable: true, grant: .start))
        }
        // The board counts every page as open while locked, even if no key leads there. A page without
        // visible keys adds nothing until it gets one, which counts as shown.
        for id in Self.reached(in: board) where board.slots(id, locked: true).contains(where: { $0 != nil }) {
            add(Place(page: id, isReachable: true, grant: .reached))
        }
    }

    /// A single key, saved or not. Folder and page keys are shown by rules of the board, not by a choice.
    /// Where a key leads depends on the board as well, so it only counts there.
    init(_ entry: Entry) {
        for grant in Self.permissions(of: entry) { add(Place(grant: grant)) }
        if entry.kind == .regular, entry.visible { add(Place(grant: .shown)) }
    }

    func exceeds(_ other: LockGrants) -> Bool {
        counts.contains { $0.value > other.counts[$0.key, default: 0] }
    }

    func union(_ other: LockGrants) -> LockGrants {
        var result = self
        result.counts.merge(other.counts) { max($0, $1) }
        return result
    }

    private mutating func add(_ place: Place) {
        counts[place, default: 0] += 1
    }

    /// The pages and folders that visible keys lead to from the locked start page.
    private static func reached(in board: Board) -> Set<UUID> {
        /// The page steps offered by each visited panel and the folders it opens. They are relative to
        /// the root page the user came from, so a shared folder needs only one visit.
        var steps: [UUID: Set<Int>] = [:]

        func visit(_ id: UUID) -> Set<Int> {
            if let known = steps[id] { return known }
            steps[id] = []
            var found: Set<Int> = []
            for (index, slot) in board.slots(id, locked: true).enumerated() {
                guard let entry = slot else { continue }
                for longPress in [false, true] {
                    if let step = pageStep(of: entry, longPress: longPress) { found.insert(step) }
                    if let folder = entry.folderTarget(longPress: longPress),
                       board.canEnter(from: id, index: index, longPress: longPress, locked: true) {
                        found.formUnion(visit(folder))
                    }
                }
            }
            steps[id] = found
            return found
        }

        let pages = board.pages
        var seen: Set<Int> = []
        var queue = pages.indices.filter { pages[$0] == board.lockedStart }
        while let index = queue.popLast() {
            guard seen.insert(index).inserted else { continue }
            queue += visit(pages[index]).map { (index + $0 + pages.count) % pages.count }
        }
        return Set(steps.keys)
    }

    /// How many pages a key moves on, as in `Board.destination`, or nil if it does not turn pages.
    private static func pageStep(of entry: Entry, longPress: Bool) -> Int? {
        switch entry.kind {
        case .next: return longPress ? nil : 1
        case .previous: return longPress ? nil : -1
        case .folder, .back: return nil
        case .regular:
            switch longPress ? entry.longAction : entry.action {
            case .nextPage?: return 1
            case .previousPage?: return -1
            default: return nil
            }
        }
    }

    private static func permissions(of entry: Entry) -> [Grant] {
        var grants: [Grant] = []
        for action in [entry.action, entry.longAction] {
            switch action {
            case .ha(let binding)? where binding.controlLocked:
                grants.append(.power(server: binding.serverID, entity: binding.entityID))
            case .preset(let preset)? where preset.item.controlLocked:
                grants.append(.preset(server: preset.serverID, climate: preset.climateID, entity: preset.item.entityID))
            case .discord(let binding)? where binding.muteWhileLocked:
                grants.append(.mute)
            case .quota(let binding)? where binding.allowLocked:
                grants.append(.refresh(binding.target))
            default:
                break
            }
        }
        if let display = entry.display, display.showLocked { grants.append(.value(display)) }
        if entry.serviceLocked == true, let service = entry.serviceDisplay { grants.append(.service(service)) }
        return grants
    }
}
