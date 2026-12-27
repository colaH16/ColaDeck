import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-056, AC-053, AC-058. Only synthetic targets and temporary stores.
@MainActor
struct ElgatoDraftTests {
    private func archive(_ board: Board) throws -> Board {
        let settings = BackupGeneral(UserDefaults(suiteName: UUID().uuidString)!)
        let payload = BackupPayload(board: board, settings: settings)
        let document = BackupDocument(id: UUID(), date: Date(), kind: .manual, payload: payload)
        return try BackupDocument.decode(document.encode()).payload.board
    }

    // AC-053, AC-056. The ordinary key editor must keep both kinds of inactive repair data.
    @Test func titleOnlySavePreservesImportDraftAfterReload() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        var board = Board(first: [])
        let drafts: [ImportDraft] = [.media(.mute), .multi([
            .init(id: UUID(), kind: .delay, command: .delay(5)),
            .init(id: UUID(), kind: .open, command: nil)
        ])]
        for (index, draft) in drafts.enumerated() {
            var entry = Entry(tile: Tile(title: "자리", symbol: "nosign", colorIndex: 0))
            entry.importIssue = draft.isComplete ? .unapproved : .unsupported
            entry.importDraft = draft
            try board.set(entry, at: index, on: board.normalStart)
        }
        try store.save(board)
        let model = EditorModel(store: store)
        for index in drafts.indices {
            model.select(index)
            model.draft.title = "제목 \(index)"
            model.saveDraft()
        }
        let restarted = EditorModel(store: store)
        for (index, draft) in drafts.enumerated() {
            let entry = try #require(restarted.slots[index])
            #expect(entry.tile.title == "제목 \(index)")
            #expect(entry.importIssue == board.slots(board.normalStart)[index]?.importIssue)
            #expect(entry.importDraft == draft)
            #expect(entry.action == nil && entry.longAction == nil)
        }
        #expect(restarted.layout.multis.isEmpty)
    }

    @Test func repairSurvivesRelaunchAndUndo() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        var board = Board(first: [])
        let page = try board.addPage()
        let media = ImportDraftStep(id: UUID(), kind: .media, command: nil)
        let opening = ImportDraftStep(id: UUID(), kind: .open, command: nil)
        let draft = ImportDraft.multi([media, opening])
        var entry = Entry(tile: Tile(title: "자리", symbol: "nosign", colorIndex: 0))
        entry.tile.appIcon = AppIcon(rgba: Data(repeating: 42, count: 64 * 64 * 4))
        entry.importIssue = .unsupported
        entry.importDraft = draft
        try board.set(entry, at: 0, on: page)
        try store.save(board)
        let first = EditorModel(store: store)
        let old = try #require(first.layout.unresolvedImports.first)
        let partial = try #require(draft.replacing(media.id, with: .local(.media(.mute), wait: false)))
        let rejected = await first.saveImportDraft(partial, for: old, approve: true)
        #expect(!rejected && first.layout == board)
        let saved = await first.saveImportDraft(partial, for: old, approve: false)
        #expect(saved && first.layout.multis.isEmpty)
        let model = EditorModel(store: store)
        let key = try #require(model.layout.unresolvedImports.first)
        #expect(key.entry.importDraft == partial && key.entry.action == nil)
        let restored = try BoardRestore.plan(current: Board(first: []), backup: archive(model.layout),
                                             pages: [page], trusted: true)
        #expect(restored.board.unresolvedImports.first?.entry == key.entry)
        #expect(restored.board.multis.isEmpty)
        let complete = try #require(partial.replacing(opening.id, with: .local(.url("https://example.org"), wait: false)))
        let stale = await model.saveImportDraft(complete, for: old, approve: true)
        #expect(!stale && model.layout.multis.isEmpty)
        let approved = await model.saveImportDraft(complete, for: key, approve: true)
        #expect(approved && model.layout.unresolvedImports.isEmpty)
        let action = try #require(model.layout.multis.first)
        #expect(action.requiresTargetPreflight == true)
        #expect(model.layout.slots(page)[0]?.action == .multi(action.id))
        #expect(model.layout.slots(page)[0]?.tile.appIcon == entry.tile.appIcon)
        let copied = try BoardRestore.plan(current: Board(first: []), backup: archive(model.layout),
                                           pages: [page], trusted: true)
        #expect(copied.board.multis.first?.requiresTargetPreflight == true)
        model.undo()
        #expect(model.layout.multis.isEmpty && model.layout.unresolvedImports == [key])
        model.redo()
        #expect(model.layout.multis == [action])
    }

    @Test func onlyExplicitReceiverAndValidLinksSurvive() throws {
        var input = MultiStepDraft()
        input.kind = .local(.shortcut)
        input.receiver = .unassigned
        let chord = ShortcutChord(keyCode: 37, modifiers: .command)
        input.shortcut.record(chord)
        #expect(input.step(earlier: [], board: Board(first: [])) == nil)
        let app = AppTarget(path: "/Test.app", bundleID: "test.app", identity: "sample")
        let open = ImportDraftStep(id: UUID(), kind: .open, command: .local(.openApp(app), wait: true))
        let send = ImportDraftStep(id: UUID(), kind: .shortcut, command: .shortcut(chord, openedBy: open.id))
        let draft = ImportDraft.multi([open, send])
        let list = try #require(draft.multiAction(name: "Test"))
        #expect(list.steps[0].id != open.id)
        #expect(list.steps[1].command == .shortcut(chord, openedBy: list.steps[0].id))
        #expect(!ImportDraft.multi([send, open]).isValid)
        #expect(!ImportDraft.multi([open, open]).isValid)
        let changed = try #require(draft.replacing(open.id, with: .local(.file("/temp"), wait: false)))
        #expect(changed.isValid && !changed.isComplete)
        #expect(changed.multiAction(name: "Test") == nil)
    }

    @Test func mediaRequiresApprovalAfterRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        var board = Board(first: [])
        var entry = Entry(tile: Tile(title: "키", symbol: "nosign", colorIndex: 0))
        entry.importDraft = .media(nil)
        entry.importIssue = .unsupported
        try board.set(entry, at: 0, on: board.normalStart)
        try store.save(board)
        let first = EditorModel(store: store)
        let key = try #require(first.layout.unresolvedImports.first)
        let saved = await first.saveImportDraft(.media(.mute), for: key, approve: false)
        #expect(saved)
        let model = EditorModel(store: store)
        let pending = try #require(model.layout.unresolvedImports.first)
        #expect(pending.issue == .unapproved && pending.entry.action == nil)
        let approved = await model.saveImportDraft(.media(.next), for: pending, approve: true)
        #expect(approved)
        let updated = try #require(try store.load().slots(board.normalStart)[0])
        #expect(updated.importDraft == nil && updated.action == .local(.media(.next)))
    }
}
