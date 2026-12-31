import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Backups by profile. Temporary folders, isolated defaults and fixed names only.
@MainActor
struct BackupProfileTests {
    private struct NoVault: BackupVault {
        func load() throws -> String { throw BackupArchiveError.keychain }
        func store(_ password: String) throws { throw BackupArchiveError.keychain }
        func delete() throws { throw BackupArchiveError.keychain }
    }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults: UserDefaults
        let mk2: BackupCoordinator
        let d200: BackupCoordinator

        init(names: [DeckGrid: String] = [.mk2: "업무", .d200: "방송"]) throws {
            let defaults = try #require(UserDefaults(suiteName: suite))
            self.defaults = defaults
            func coordinator(_ grid: DeckGrid, in root: URL) -> BackupCoordinator {
                let archive = BackupArchive(root: root.appending(path: grid.rawValue), grid: grid, vault: NoVault())
                let result = BackupCoordinator(archive: archive, grid: grid, defaults: defaults, session: { .unlocked })
                result.profileName = { names[$0] ?? "" }
                return result
            }
            mk2 = coordinator(.mk2, in: root)
            d200 = coordinator(.d200, in: root)
            mk2.peer = d200
            d200.peer = mk2
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        subscript(_ grid: DeckGrid) -> BackupCoordinator { grid == .mk2 ? mk2 : d200 }

        func payload(_ board: Board) -> BackupPayload {
            BackupPayload(board: board, settings: BackupGeneral(defaults, grid: board.grid))
        }

        func editor(_ grid: DeckGrid) throws -> EditorModel {
            let store = BoardStore(url: root.appending(path: "boards/\(grid.rawValue).json"), grid: grid)
            try store.save(Board(first: [], grid: grid))
            return EditorModel(store: store)
        }
    }

    @MainActor
    private final class Opened { var route: BackupRoute? }

    @Test func onlyReceiptsNameASourceProfile() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let policy = BackupPolicy()
        for grid in DeckGrid.allCases {
            let entry = try await f[grid].archive.save(f.payload(Board(first: [], grid: grid)), kind: .manual, policy: policy)
            let name = grid == .mk2 ? "업무" : "방송"
            // Unknown until its catalog lists it.
            #expect(f.mk2.source(of: entry.url, file: nil) == .file(entry.url.lastPathComponent))
            await f[grid].refresh()
            #expect(f.mk2.source(of: entry.url, file: nil) == .profile(name))
            let file = try await f.mk2.read(entry.url, password: "")
            #expect(f.mk2.source(of: entry.url, file: file) == .profile(name))
            #expect(f.mk2.route(from: entry.url, file: file).text == "‘\(name)’ 프로필의 백업 → ‘업무’ 프로필")

            // The same slot on another Mac is not a profile of this one.
            let other = BackupArchive(root: f.root.appending(path: "other-" + grid.rawValue), grid: grid, vault: NoVault())
            let foreign = try await other.save(f.payload(Board(first: [], grid: grid)), kind: .manual, policy: policy)
            let copy = f.root.appending(path: "copy-\(grid.rawValue).coladeckbackup")
            try FileManager.default.copyItem(at: foreign.url, to: copy)
            let imported = try await f.mk2.read(copy, password: "")
            #expect(!imported.trusted)
            #expect(f.mk2.source(of: copy, file: imported) == .file(copy.lastPathComponent))
            #expect(f.d200.route(from: copy, file: imported).text == "파일 ‘\(copy.lastPathComponent)’ → ‘방송’ 프로필")
        }
        #expect(f.d200.route(from: nil, file: nil).text == "복원 대상 · ‘방송’ 프로필")
    }

    @Test func passwordRequestNamesItsTargetAndTellsFilesFromHistory() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for grid in DeckGrid.allCases {
            let entry = try await f[grid].archive.save(f.payload(Board(first: [], grid: grid)), kind: .manual,
                                                       policy: BackupPolicy())
            await f[grid].refresh()
            // Own history and that of the other profile, each opened for either target.
            for target in DeckGrid.allCases {
                let request = f[target].passwordRequest(for: entry.url, epoch: f[target].lockEpoch)
                #expect(request.listed && request.url == entry.url && request.epoch == f[target].lockEpoch)
                #expect(request.destination == (target == .mk2 ? "‘업무’ 프로필" : "‘방송’ 프로필"))
            }
        }
    }

    @Test func encryptedFileKeepsItsSourceAndTargetAfterThePassword() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let document = BackupDocument(id: UUID(), date: Date(timeIntervalSince1970: 1_000_000), kind: .manual,
                                      payload: f.payload(Board(first: [])))
        let name = "example.coladeckbackup"
        try BackupDirectory(f.root, create: true).write(BackupDocument.seal(document.encode(), password: "fixture"), name: name)
        let url = f.root.appending(path: name), flow = BackupPasswordFlow()
        let asked = f.d200.passwordRequest(for: url, epoch: f.d200.lockEpoch)
        #expect(!asked.listed)
        do {
            _ = try await f.d200.read(url, password: "", epoch: asked.epoch)
            Issue.record("Opened without a password")
        } catch {
            #expect(flow.ask(asked, after: error))
        }
        flow.secret = "fixture"
        let opened = Opened()
        await flow.submit { request, secret in
            try await f.d200.read(request.url, password: secret, epoch: request.epoch)
        } accept: { request, file, _ in
            opened.route = f.d200.route(from: request.url, file: file)
        }?.value
        #expect(opened.route?.source == .file(name))
        #expect(opened.route?.targetLabel == asked.destination)
        #expect(flow.request == nil)
    }

    @Test func equalNamesStayDistinct() throws {
        let f = try Fixture(names: [.mk2: "집", .d200: "집"])
        defer { f.cleanup() }
        #expect(f.mk2.profileLabel == "집 (프로필 1)")
        #expect(f.mk2.label(of: .d200) == "집 (프로필 2)")
    }

    @Test(arguments: DeckGrid.allCases)
    func crossRestoreKeepsTheFifteenthKeyAndNamesItsTarget(target: DeckGrid) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source: DeckGrid = target == .mk2 ? .d200 : .mk2
        var key = Entry(tile: Tile(title: "Last", symbol: "star", colorIndex: 1))
        key.action = .obs(.record)
        var board = Board(first: [], grid: source)
        try board.set(key, at: 14, on: board.normalStart)
        let entry = try await f[source].archive.save(f.payload(board), kind: .manual, policy: BackupPolicy())
        let editor = try f.editor(target), coordinator = f[target]
        let file = try await coordinator.read(entry.url, password: "")
        let preview = try RestorePreview.normal(url: entry.url, file: file, before: f.payload(editor.layout),
                                                choice: RestoreOptions(scope: .full))
        let route = coordinator.route(from: entry.url, file: file)
        let text = route.confirmation(for: preview)
        #expect(route.question(for: preview).contains(coordinator.profileLabel))
        #expect(text.contains(route.text) && text.contains(route.sharedNote))
        #expect(!text.contains("MK.2") && !text.contains("D200"))
        #expect(BackupRoute.fifteenthKeyNote(from: source, to: target) != nil)
        #expect(BackupRoute.fifteenthKeyNote(from: target, to: target) == nil)

        try await coordinator.apply(preview, to: editor, password: "")
        await coordinator.finishWrites()
        let saved = try editor.store.load()
        #expect(saved.grid == target)
        #expect(saved.slots(saved.normalStart)[14] == board.slots(board.normalStart)[14])
        #expect(saved.slots(saved.normalStart)[14]?.action == key.action)
        #expect(coordinator.message?.contains(coordinator.profileLabel) == true)
        #expect(f[source].message == nil)
    }

    @Test func settingsOnlyRestoreDoesNotClaimToChangeTheProfile() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let editor = try f.editor(.mk2)
        var settings = BackupGeneral(f.defaults)
        settings.feedback = .strong
        let entry = try await f.mk2.archive.save(BackupPayload(board: editor.layout, settings: settings),
                                                 kind: .manual, policy: BackupPolicy())
        let file = try await f.mk2.read(entry.url, password: "")
        let preview = try RestorePreview.normal(url: entry.url, file: file, before: f.payload(editor.layout),
                                                choice: RestoreOptions(scope: .none, groups: [.feedback]))
        let route = f.mk2.route(from: entry.url, file: file)
        #expect(!preview.changesBoard)
        #expect(!route.question(for: preview).contains("업무"))
        let text = route.confirmation(for: preview)
        #expect(!text.contains(route.sharedNote) && text.contains("이 Mac에 적용됩니다"))
        try await f.mk2.apply(preview, to: editor, password: "")
        await f.mk2.finishWrites()
        #expect(f.mk2.message == "선택한 설정을 이 Mac에 복원했습니다.")
    }

    /// The Mac is unlocked again before anything could notice, so only the epoch tells.
    @Test func aPreviewFromBeforeAShortLockIsNotApplied() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let editor = try f.editor(.mk2), before = editor.layout
        var board = before
        try board.set(Entry(tile: Tile(title: "Restored", symbol: "star", colorIndex: 1)), at: 0, on: board.normalStart)
        let entry = try await f.mk2.archive.save(f.payload(board), kind: .manual, policy: BackupPolicy())
        let opened = f.mk2.lockEpoch
        let file = try await f.mk2.read(entry.url, password: "")
        let preview = try RestorePreview.normal(url: entry.url, file: file, before: f.payload(before),
                                                choice: RestoreOptions(scope: .full))
        f.mk2.locked()
        await #expect(throws: BackupProblem.locked) {
            try await f.mk2.apply(preview, to: editor, password: "", since: opened)
        }
        let kept = try editor.store.load()
        #expect(editor.layout == before && kept == before && !f.mk2.restoring)

        try await f.mk2.apply(preview, to: editor, password: "", since: f.mk2.lockEpoch)
        await f.mk2.finishWrites()
        #expect(editor.layout == board)
    }

    @Test func manualBackupNamesTheProfileAndClearsAnOldResult() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let editor = try f.editor(.d200)
        try await f.d200.manual(editor)
        #expect(f.d200.message?.contains("‘방송’") == true)
        try f.d200.beginRestore()
        #expect(f.d200.message == nil)
        f.d200.message = "earlier"
        await #expect(throws: BackupProblem.self) { try await f.d200.manual(editor) }
        #expect(f.d200.message == nil)
        f.d200.endRestore()
        // A model of another profile is never backed up here.
        let other = try f.editor(.mk2)
        await #expect(throws: BackupProblem.self) { try await f.d200.manual(other) }
        let entries = try await f.d200.archive.status(policy: BackupPolicy()).entries
        #expect(entries.count == 1)
    }
}
