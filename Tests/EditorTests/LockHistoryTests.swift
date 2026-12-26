import Foundation
import Testing
import DeckCore
@testable import ColaDeck

// AC-045

/// Which undo and redo steps need consent because the lock screen would lead to or show more. No key is ever run.
@MainActor
struct LockHistoryTests {
    private func key(_ title: String, visible: Bool = true, tap: KeyAction? = nil, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 1), visible: visible)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func pageKey(_ kind: KeyKind) -> Entry {
        Entry(tile: Tile(title: "이동", symbol: "star", colorIndex: 1), kind: kind, visible: true)
    }

    /// Pages with a visible key at 5 each, all switched on for the lock screen. The first one is the
    /// locked start page, and no key leads on.
    private func pages(_ count: Int) throws -> Board {
        var board = Board(first: [])
        for _ in 1..<count { _ = try board.addPage() }
        for page in board.pages {
            try board.set(key("보임"), at: 5, on: page)
            try board.setPageLocked(page, enabled: true)
        }
        return board
    }

    private func setting(_ entry: Entry?, at index: Int = 1, on page: Int = 0, in board: Board) throws -> Board {
        var next = board
        try next.set(entry, at: index, on: board.pages[page])
        return next
    }

    /// Whether going from one board to the other needs consent.
    private func widens(_ current: Board, to restored: Board) -> Bool {
        LockGrants(restored).exceeds(LockGrants(current))
    }

    /// `confirm` answers when a save would open more pages. Undo and redo ask through `historyWarning` instead.
    private func using(_ board: Board, confirm: @escaping ([String]) -> Bool,
                       _ check: (EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(board)
        try check(EditorModel(store: store, confirmPageExposure: confirm), store)
    }

    // MARK: Page keys

    @Test func returningToANewPageNeedsConsent() throws {
        let blank = try pages(2)
        let plain = try setting(key("키"), in: blank)
        for action in [KeyAction.nextPage, .previousPage] {
            for entry in [key("키", tap: action), key("키", long: action)] {
                let leading = try setting(entry, in: blank)
                #expect(widens(plain, to: leading))
                #expect(!widens(leading, to: plain))
            }
        }
        for kind in [KeyKind.next, .previous] {
            let leading = try setting(pageKey(kind), in: blank)
            #expect(widens(plain, to: leading))
            #expect(!widens(leading, to: plain))
        }

        // A page that is off for the lock screen stays closed, whatever leads there.
        var closed = blank
        try closed.setPageLocked(blank.pages[1], enabled: false)
        let closedPlain = try setting(key("키"), in: closed)
        let closedLeading = try setting(key("키", tap: .nextPage), in: closed)
        #expect(!widens(closedPlain, to: closedLeading))
    }

    @Test func anotherDirectionCountsOnlyIfItLeadsToANewPage() throws {
        for (count, isNew) in [(2, false), (3, true)] {
            let board = try pages(count)
            let next = try setting(key("키", tap: .nextPage), in: board)
            let previous = try setting(key("키", tap: .previousPage), in: board)
            #expect(widens(next, to: previous) == isNew)
            #expect(widens(previous, to: next) == isNew)
            let kinds = try [KeyKind.next, .previous].map { try setting(pageKey($0), in: board) }
            #expect(widens(kinds[0], to: kinds[1]) == isNew)
        }
    }

    @Test func pagesFurtherOnCountToo() throws {
        // The second page leads on to the third, but nothing leads to the second.
        let board = try setting(key("다음", tap: .nextPage), on: 1, in: try pages(4))
        let plain = try setting(key("키"), in: board)
        let direct = try setting(key("키", long: .nextPage), in: board)
        #expect(widens(plain, to: direct))
        #expect(LockGrants(direct).panels(exceeding: LockGrants(plain)) == [board.pages[1], board.pages[2]])

        // A second way to pages that can already be reached adds nothing.
        let first = try setting(key("키", tap: .nextPage), in: board)
        let other = try setting(key("둘"), at: 2, in: first)
        let both = try setting(key("둘", tap: .nextPage), at: 2, in: first)
        #expect(!widens(other, to: both))
    }

    @Test func pageKeyInAFolderCounts() throws {
        var board = try pages(2)
        let folder = try board.createFolder(name: "안")
        try board.set(key("키"), at: 1, on: folder)
        var leading = board
        try leading.set(key("키", tap: .nextPage), at: 1, on: folder)
        #expect(!widens(board, to: leading)) // Nothing opens the folder yet.

        let opener = key("열기", tap: .folder(folder))
        let opened = try setting(opener, in: board), openedLeading = try setting(opener, in: leading)
        #expect(widens(opened, to: openedLeading))
    }

    @Test func ordinaryKeysAddNothing() throws {
        let board = try pages(2)
        let hidden = try setting(key("키", visible: false), in: board)
        let hiddenLeading = try setting(key("키", visible: false, tap: .nextPage, long: .previousPage), in: board)
        #expect(!widens(hidden, to: hiddenLeading))

        // A key on a page out of reach.
        let three = try pages(3)
        let remote = try setting(key("키"), on: 1, in: three)
        let remoteLeading = try setting(key("키", tap: .nextPage), on: 1, in: three)
        #expect(!widens(remote, to: remoteLeading))

        // A page without visible keys.
        let empty = try setting(nil, at: 5, on: 1, in: board)
        let plain = try setting(key("키"), in: empty)
        let leadingToEmpty = try setting(key("키", tap: .nextPage), in: empty)
        #expect(!widens(plain, to: leadingToEmpty))

        let named = try setting(key("키", tap: .nextPage), in: board)
        let renamed = try setting(key("새 이름", tap: .nextPage), in: board)
        #expect(!widens(named, to: renamed) && !widens(renamed, to: named))
        var swapped = named
        try swapped.swapSlots(1, 5, on: board.pages[0])
        #expect(!widens(named, to: swapped) && !widens(swapped, to: named))
    }

    // MARK: Service targets

    @Test func anotherServiceTargetNeedsConsent() throws {
        func shows(_ service: ServiceDisplay, isLocked: Bool = true) -> Entry {
            var entry = key("상태")
            entry.serviceDisplay = service
            entry.serviceLocked = isLocked
            return entry
        }
        func refreshes(_ target: QuotaTarget) -> Entry {
            key("갱신", tap: .quota(QuotaBinding(target, allowLocked: true)))
        }
        let board = try pages(1)
        for (old, new) in [(shows(.microphone), shows(.recording)), (shows(.claudeMax), shows(.codex)),
                           (refreshes(.claudePro), refreshes(.codex))] {
            let before = try setting(old, in: board), after = try setting(new, in: board)
            #expect(widens(after, to: before) && widens(before, to: after))

            let both = try setting(new, at: 2, in: before)
            var swapped = both
            try swapped.swapSlots(1, 2, on: board.pages[0])
            #expect(!widens(both, to: swapped))
        }
        // Without the permission the target does not matter.
        let microphone = try setting(shows(.microphone, isLocked: false), in: board)
        let recording = try setting(shows(.recording, isLocked: false), in: board)
        #expect(!widens(microphone, to: recording))
    }

    // MARK: Through the model

    @Test func undoAsksBeforeAPageKeyReturns() throws {
        for entry in [key("키", tap: .nextPage), key("키", long: .previousPage)] {
            let board = try setting(entry, in: try pages(2))
            // Withdrawing a page key opens nothing, so the save must not depend on consent.
            try using(board, confirm: { _ in false }) { (model, store) throws in
                model.select(1)
                model.draft.action = nil
                model.draft.longAction = nil
                model.saveDraft()
                let withdrawn = model.layout
                #expect(withdrawn != board && !model.isDirty)

                model.undo()
                #expect(model.historyWarning != nil && model.layout == withdrawn)
                #expect(try store.load() == withdrawn)
                model.confirmHistory()
                #expect(model.historyWarning == nil && model.layout == board)
                #expect(try store.load() == board)
                model.redo() // Leading nowhere again adds nothing.
                #expect(model.historyWarning == nil && model.layout == withdrawn)
            }
        }
    }

    @Test func redoAsksBeforeAPageKeyReturns() throws {
        let board = try setting(key("키"), in: try pages(2))
        let other = board.pageLabel(board.pages[1])
        var isGiven = false
        var asked: [[String]] = []
        try using(board, confirm: { labels in
            asked.append(labels)
            return isGiven
        }) { (model, store) throws in
            model.select(1)
            model.draft.action = .nextPage
            model.saveDraft()
            #expect(asked == [[other]] && model.isDirty && model.layout == board)
            #expect(try store.load() == board)

            isGiven = true
            model.saveDraft()
            let leading = model.layout
            #expect(asked == [[other], [other]] && !model.isDirty)
            #expect(leading.reachableLockedPages == Set(board.pages))
            model.undo()
            #expect(model.historyWarning == nil && model.layout == board)

            model.redo()
            #expect(model.historyWarning != nil && model.layout == board)
            model.cancelHistory()
            #expect(try store.load() == board)
            model.redo()
            model.confirmHistory()
            #expect(model.layout == leading)
            #expect(try store.load() == leading)
            #expect(asked.count == 2) // Redo has its own question and does not ask twice.
        }
    }

    @Test func swappingAPageKeyAsksNothing() throws {
        let board = try setting(key("키", tap: .nextPage), in: try pages(2))
        try using(board, confirm: { _ in false }) { model, _ in
            #expect(model.acceptDrop([model.dragPayload(for: 1)], at: 5))
            let swapped = model.layout
            model.undo()
            #expect(model.historyWarning == nil && model.layout == board)
            model.redo()
            #expect(model.historyWarning == nil && model.layout == swapped)
        }
    }
}
