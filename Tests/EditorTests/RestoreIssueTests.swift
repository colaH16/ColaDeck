import DeckCore
import Foundation
import os
import Testing
@testable import ColaDeck

/// AC-058. Synthetic boards and private defaults. No app, file or command is opened.
@MainActor
struct RestoreIssueTests {
    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults: UserDefaults
        let store: BoardStore
        let model: EditorModel
        /// What the simulated disk check answers. Nil means that the target is fine.
        let cause = OSAllocatedUnfairLock<RestoreCause?>(initialState: .missing)

        init(_ board: Board) throws {
            defaults = UserDefaults(suiteName: suite)!
            store = BoardStore(url: root.appending(path: "board.json"))
            try store.save(board)
            model = EditorModel(store: store)
        }

        func tracker(grid: DeckGrid = .mk2) -> RestoreIssueTracker {
            RestoreIssueTracker(defaults: defaults, grid: grid) { [cause] _ in cause.withLock { $0 } }
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static let file = LocalAction.file("/Example/One/missing-example.txt")

    private func entry(_ title: String, _ action: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 0))
        entry.action = action
        return entry
    }

    private func result(_ page: UUID, _ index: Int, retained: Bool = false) -> RestoreKeyResult {
        RestoreKeyResult(slot: EditorSlot(page: page, index: index), title: "Key", place: "", retained: retained,
                         fields: ["짧게 · 앱 ‘Secret’"])
    }

    @Test func targetsAreGroupedByIdentityWithEveryLocation() throws {
        let app = AppTarget(path: "/Example/Same.app", bundleID: "test.same", identity: "first")
        let copy = AppTarget(path: "/Other/Same.app", bundleID: "test.same", identity: "first")
        var board = Board(first: [])
        let page = board.normalStart
        let list = MultiAction(name: "List", steps: [
            MultiStep(command: .local(Self.file, wait: false)), MultiStep(command: .delay(1)),
            MultiStep(command: .local(Self.file, wait: false))
        ])
        try board.saveMulti(list)
        var first = entry("A", .local(Self.file))
        first.longAction = .local(Self.file)
        first.appBackground = AppBackground(target: app)
        try board.set(first, at: 0, on: page)
        var second = entry("B", .local(.openApp(app)))
        second.longAction = .local(.quit(copy))
        try board.set(second, at: 1, on: page)
        try board.set(entry("C", .multi(list.id)), at: 2, on: page)

        var checked = 0
        let results = BackupTargetCheck.results(in: board) { _ in checked += 1; return .missing }
        #expect(checked == 3)
        #expect(results.map(\.locations.count) == [4, 2, 1])
        #expect(results[0].target.title == "파일 ‘missing-example.txt’")
        #expect(results[1].target.title == results[2].target.title && results[1].target != results[2].target)
        #expect(results[0].locations.last?.slots == [EditorSlot(page: page, index: 2)])
        #expect(RestoreOutcome.summary(targets: results, keys: [result(page, 0), result(page, 1, retained: true)])
            == "확인 필요 대상 3개(7곳) · 기존 키 유지 1곳 · 재지정 필요 1곳")
    }

    @Test func appendingChecksOnlyAddedContent() throws {
        var board = Board(first: [])
        try board.set(entry("Old", .local(Self.file)), at: 0, on: board.normalStart)
        try board.saveMulti(MultiAction(name: "Old", steps: [
            MultiStep(command: .delay(1)), MultiStep(command: .local(Self.file, wait: false))
        ]))
        let before = board
        let page = try board.addPage()
        try board.set(entry("New", .local(Self.file)), at: 3, on: page)
        let results = BackupTargetCheck.results(in: board, addedTo: before) { _ in .missing }
        #expect(results.count == 1)
        #expect(results.first?.locations.map(\.slots) == [[EditorSlot(page: page, index: 3)]])
        #expect(BackupTargetCheck.results(in: before, addedTo: before) { _ in .missing }.isEmpty)
    }

    @Test func previewComparesTargetsAndNeverProbesUntrustedPaths() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: file) }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var backup = Board(first: [])
        try backup.set(entry("File", .local(.file(file.path))), at: 0, on: backup.normalStart)
        let settings = BackupGeneral(defaults)
        func preview(trusted: Bool) throws -> RestorePreview {
            let read = BackupRead(payload: BackupPayload(board: backup, settings: settings), id: UUID(),
                                  trusted: trusted, digest: Data(), date: Date())
            return try RestorePreview.normal(url: file, file: read,
                                             before: BackupPayload(board: Board(first: []), settings: settings),
                                             choice: RestoreOptions(pages: Set(backup.pages)))
        }
        let trusted = try preview(trusted: true)
        let missing = trusted.checkTargets()
        #expect(missing.map(\.cause) == [.missing])
        #expect(trusted.keyResults.isEmpty)
        try Data("fixture".utf8).write(to: file)
        #expect(trusted.checkTargets() != missing && trusted.checkTargets().isEmpty)

        try FileManager.default.removeItem(at: file)
        let foreign = try preview(trusted: false)
        #expect(foreign.checkTargets().isEmpty)
        #expect(foreign.keyResults.map(\.retained) == [false])
        #expect(foreign.keyResults.first?.slot == EditorSlot(page: foreign.after.board.pages[1], index: 0))
        #expect(foreign.outcomeSummary == "재지정 필요 1곳")
    }

    @Test func conflictPointsToAddingPages() {
        #expect(RestoreOutcome.comparisonFailure(RestoreConflict.unsafeReplacement).contains("페이지 추가"))
        #expect(!RestoreOutcome.comparisonFailure(BackupProblem.changed).contains("페이지 추가"))
    }

    @Test func targetIssueSurvivesRelaunchWithoutItsPathUntilSolved() async throws {
        var board = Board(first: [])
        try board.set(entry("File", .local(Self.file)), at: 0, on: board.normalStart)
        let f = try Fixture(board)
        defer { f.cleanup() }
        let first = f.tracker()
        first.follow(f.model)
        first.record(targets: BackupTargetCheck.results(in: board) { _ in .missing }, keys: [])
        #expect(first.items.count == 1)
        let data = try #require(f.defaults.data(forKey: RestoreIssueTracker.key))
        #expect(!String(decoding: data, as: UTF8.self).contains("missing-example"))

        let model = EditorModel(store: f.store)
        let next = f.tracker()
        next.follow(model)
        await next.check?.value
        #expect(next.items == first.items)
        let other = f.tracker(grid: .d200)
        other.follow(model)
        #expect(other.items.isEmpty)

        f.cause.withLock { $0 = nil }
        next.revalidate()
        await next.check?.value
        #expect(next.items.isEmpty)
        #expect(f.defaults.object(forKey: RestoreIssueTracker.key) == nil)
    }

    @Test func reassigningSolvesATargetAndUndoBringsItBack() throws {
        var board = Board(first: [])
        try board.set(entry("File", .local(Self.file)), at: 0, on: board.normalStart)
        let f = try Fixture(board)
        defer { f.cleanup() }
        let tracker = f.tracker()
        tracker.follow(f.model)
        tracker.record(targets: BackupTargetCheck.results(in: board) { _ in .missing }, keys: [])
        f.model.draft.action = .nextPage
        #expect(tracker.items.count == 1)
        f.model.saveDraft()
        #expect(tracker.items.isEmpty)
        f.model.undo()
        #expect(tracker.items.count == 1)
    }

    @Test func keyIssueFollowsMovesAndCaptionsButEndsWithANewAction() throws {
        var board = Board(first: [])
        let page = board.normalStart
        try board.set(entry("Key"), at: 0, on: page)
        let f = try Fixture(board)
        defer { f.cleanup() }
        let tracker = f.tracker()
        tracker.follow(f.model)
        tracker.record(targets: [], keys: [result(page, 0)])
        #expect(tracker.items.first?.outcome == "재지정 필요")
        let data = try #require(f.defaults.data(forKey: RestoreIssueTracker.key))
        #expect(!String(decoding: data, as: UTF8.self).contains("Secret"))

        f.model.draft.title = "Renamed"
        f.model.saveDraft()
        #expect(tracker.items.map(\.id) == [.key(EditorSlot(page: page, index: 0))])
        #expect(f.model.acceptDrop([f.model.dragPayload(for: 0)], at: 5))
        #expect(tracker.items.map(\.id) == [.key(EditorSlot(page: page, index: 5))])
        let relaunched = f.tracker()
        relaunched.follow(EditorModel(store: f.store))
        #expect(relaunched.items.map(\.id) == tracker.items.map(\.id))

        f.model.draft.action = .nextPage
        f.model.saveDraft()
        #expect(tracker.items.isEmpty)
        f.model.undo()
        #expect(tracker.items.count == 1)
        tracker.dismiss(try #require(tracker.items.first))
        #expect(tracker.items.isEmpty && f.defaults.object(forKey: RestoreIssueTracker.key) == nil)
    }

    @Test func unreadableBoardKeepsIssues() throws {
        var board = Board(first: [])
        try board.set(entry("Key"), at: 0, on: board.normalStart)
        let f = try Fixture(board)
        defer { f.cleanup() }
        let tracker = f.tracker()
        tracker.follow(f.model)
        tracker.record(targets: [], keys: [result(board.normalStart, 0)])
        let url = f.root.appending(path: "board.json")
        let bytes = try Data(contentsOf: url)
        try Data("broken".utf8).write(to: url)
        f.model.reload()
        #expect(f.model.isProtected)
        #expect(f.defaults.data(forKey: RestoreIssueTracker.key) != nil)
        try bytes.write(to: url)
        f.model.reload()
        #expect(tracker.items.count == 1)
    }

    @Test func openingAFolderKeyKeepsDraftsAndUnfinishedChoices() throws {
        var board = Board(first: [])
        let folder = try board.createFolder(name: "Folder")
        try board.set(entry("Inside"), at: 4, on: folder)
        let f = try Fixture(board)
        defer { f.cleanup() }
        let slot = EditorSlot(page: folder, index: 4)
        f.model.select(2)
        f.model.draft.title = "Draft"
        f.model.setIncomplete(true)
        #expect(!f.model.openRestoredKey(slot))
        #expect(f.model.hasIncompleteInput && f.model.selection == 2)
        f.model.setIncomplete(false)
        #expect(f.model.openRestoredKey(slot))
        #expect(f.model.page == folder && f.model.selection == 4)
        #expect(f.model.draftEntries.map(\.draft.title) == ["Draft"])
        #expect(f.model.layout == board)
        #expect(!f.model.openRestoredKey(EditorSlot(page: UUID(), index: 0)))
    }
}
