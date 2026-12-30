import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-057, AC-058, AC-059. All files, defaults and sessions are private to each test.
/// Connect the successful-save hook without starting timers, overlays or real devices.
@MainActor
struct BackupRestoreFlowTests {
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
        let store: BoardStore
        let coordinator: BackupCoordinator
        let model: EditorModel
        private final class Session { var value = ConsoleSession.unlocked }
        private let state = Session()
        var session: ConsoleSession {
            get { state.value }
            set { state.value = newValue }
        }
        var url: URL { root.appending(path: "board.json") }
        var payload: BackupPayload { BackupPayload(board: model.layout, settings: BackupGeneral(defaults)) }

        init(automatic: Bool = false, board: Board = Board(first: [])) throws {
            defaults = UserDefaults(suiteName: suite)!
            defaults.set(try JSONEncoder().encode(BackupOptions(automatic: automatic)), forKey: BackupOptions.key)
            store = BoardStore(url: root.appending(path: "board.json"))
            try store.save(board)
            model = EditorModel(store: store)
            let archive = BackupArchive(root: root.appending(path: "archive"), vault: NoVault())
            coordinator = BackupCoordinator(archive: archive, defaults: defaults, session: { [state] in state.value })
            model.onStored = { [weak self] in self?.coordinator.capture($0) }
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func entries(_ kind: BackupKind) async throws -> [BackupEntry] {
            await coordinator.finishWrites()
            let status = try await coordinator.archive.status(policy: coordinator.options.policy)
            return status.entries.filter { $0.kind == kind }
        }

        func save(_ payload: BackupPayload) async throws -> BackupEntry {
            try await coordinator.archive.save(payload, kind: .manual, policy: coordinator.options.policy)
        }

        func preview(_ choice: RestoreOptions = RestoreOptions(scope: .full)) async throws -> RestorePreview {
            var board = Board(first: [Tile(title: "Sample", symbol: "", colorIndex: 1)])
            _ = try board.addPage()
            var settings = payload.settings
            settings.feedback = .strong
            settings.usbRecovery = false
            settings.usb = true
            let source = try await save(BackupPayload(board: board, settings: settings))
            let file = try await coordinator.read(source.url, password: "")
            return try RestorePreview.normal(url: source.url, file: file, before: payload, choice: choice)
        }

        func apply(_ preview: RestorePreview) async throws {
            try await coordinator.apply(preview, to: model, password: "")
        }

        func expectRejection(_ preview: RestorePreview) async throws {
            let bytes = try Data(contentsOf: url), previous = payload
            do {
                try await apply(preview)
                Issue.record("Unexpected restore")
            } catch {
                #expect(!coordinator.restoring)
                #expect(try Data(contentsOf: url) == bytes)
                #expect(previous == payload)
            }
        }
    }

    @Test(arguments: [true, false])
    func savesAreCountedByCommitAndHistoryByKey(all: Bool) async throws {
        let f = try Fixture(automatic: true)
        defer { f.cleanup() }
        f.session = .locked // Even a failed test must not present a warning window.
        for index in 0..<5 {
            f.model.select(index)
            f.model.draft.title = "Key \(index)"
            if !all { f.model.saveDraft() }
        }
        if all {
            #expect(try await f.entries(.automatic).isEmpty)
            #expect(f.model.saveAll())
        }
        let count = all ? 1 : 5
        let saved = try await f.entries(.automatic)
        #expect(saved.count == count)
        for (index, entry) in saved.reversed().enumerated() {
            let board = try await f.coordinator.archive.read(entry.url, password: nil).payload.board
            #expect(board.slots(board.normalStart).compactMap { $0 }.count == (all ? 5 : index + 1))
        }
        let final = f.model.layout
        f.model.saveDraft()
        #expect(try await f.entries(.automatic).count == count)
        for index in (0..<5).reversed() {
            f.model.undo()
            #expect(f.model.tile(at: index) == nil)
        }
        #expect(f.model.undoTitle == nil)
        for _ in 0..<5 { f.model.redo() }
        #expect(f.model.layout == final)
        #expect(try await f.entries(.automatic).count == count + 10)
    }

    @Test func settingsOnlyAndProtectionAfterReopening() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let preview = try await f.preview(RestoreOptions(scope: .none, groups: [.feedback]))
        let bytes = try Data(contentsOf: f.url)
        try await f.apply(preview)
        #expect(try Data(contentsOf: f.url) == bytes)
        #expect(f.model.undoTitle == nil)
        #expect(f.payload.settings.feedback == .strong)
        #expect(f.payload.settings.usb == preview.before.settings.usb)
        #expect(f.payload.settings.usbRecovery == preview.before.settings.usbRecovery)
        #expect(try await f.entries(.automatic).isEmpty)
        let copies = try await f.entries(.protection)
        #expect(copies.count == 1)
        let copy = try #require(copies.first)
        let reopened = BackupArchive(root: f.root.appending(path: "archive"), vault: NoVault())
        let file = try await reopened.read(copy.url, password: nil)
        #expect(file.trusted && file.payload == preview.before)
        let restore = try RestorePreview.normal(url: copy.url, file: file, before: f.payload,
                                               choice: RestoreOptions(scope: .none, groups: [.feedback]))
        try await f.apply(restore)
        #expect(f.payload == preview.before)
    }

    @Test(arguments: [true, false])
    func boardAndSettingsAreOneCommitButOnlyBoardTravels(appending: Bool) async throws {
        let f = try Fixture(automatic: true)
        defer { f.cleanup() }
        let original = try await f.preview(RestoreOptions(scope: .full, groups: [.recovery]))
        var choice = RestoreOptions(scope: .selected, pages: Set(original.file.payload.board.pages), groups: [.recovery])
        let preview = try appending
            ? RestorePreview.normal(url: original.url, file: original.file, before: original.before, choice: choice)
            : original
        choice.pages.insert(UUID())
        #expect(throws: BoardError.unknownPage) {
            try RestorePreview.normal(url: original.url, file: original.file, before: original.before, choice: choice)
        }
        try await f.apply(preview)
        f.session = .locked
        #expect(f.payload == preview.after)
        #expect(try f.store.load() == preview.after.board)
        #expect(f.model.layout.pages.count == (appending ? 3 : 2))
        #expect(try await f.entries(.automatic).count == 1)
        f.model.undo()
        #expect(f.model.layout == preview.before.board && f.model.undoTitle == nil)
        #expect(!f.payload.settings.usbRecovery)
        f.model.redo()
        #expect(f.payload == preview.after)
        #expect(try await f.entries(.automatic).count == 3)
    }

    @Test func lockBusyDraftCancellationAndStaleSettingsDoNotApply() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let preview = try await f.preview(RestoreOptions(scope: .full, groups: [.feedback]))
        f.session = .locked
        try await f.expectRejection(preview)
        f.session = .unlocked
        f.coordinator.available = { false }
        try await f.expectRejection(preview)
        f.coordinator.available = { true }
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await f.expectRejection(preview)
        }
        try await cancelled.value
        f.model.draft.title = "Pending"
        try await f.expectRejection(preview)
        #expect(f.model.draft.title == "Pending")
        f.model.revertDraft()
        f.defaults.set(FeedbackStrength.subtle.rawValue, forKey: FeedbackStrength.key)
        try await f.expectRejection(preview)
        #expect(try await f.entries(.protection).isEmpty)
    }

    @Test func busyAfterProtectionCannotApplySettingsOrBoard() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let preview = try await f.preview(RestoreOptions(scope: .full, groups: [.feedback]))
        // Make the device busy during the last validation, after settings
        // have been staged. The board must stay intact and settings roll back.
        f.coordinator.available = { [defaults = f.defaults] in
            BackupGeneral(defaults) == preview.before.settings
        }
        try await f.expectRejection(preview)
        #expect(try await f.entries(.protection).count == 1)
        #expect(f.model.undoTitle == nil && f.payload == preview.before)
    }

    @Test func externalEditOrChangedFileStopsApply() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let preview = try await f.preview()
        let external = Board(first: [Tile(title: "Other", symbol: "", colorIndex: 0)])
        try f.store.save(external)
        try await f.expectRejection(preview)
        #expect(try f.store.load() == external)
        try f.store.save(preview.before.board)
        let replacement = try await f.save(f.payload)
        try Data(contentsOf: replacement.url).write(to: preview.url)
        try await f.expectRejection(preview)
        try Data("not a backup".utf8).write(to: preview.url)
        try await f.expectRejection(preview)
        #expect(f.model.undoTitle == nil)
    }

    @Test func emptySelectionAndMissingChangesRequireNoProtection() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let empty = try await f.preview(RestoreOptions(scope: .selected))
        #expect(!empty.different)
        try await f.expectRejection(empty)
        #expect(try await f.entries(.protection).isEmpty)
    }

    @Test func protectionFailureAbortsEvenWithoutAutomaticBackups() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let preview = try await f.preview(RestoreOptions(scope: .full, groups: [.feedback]))
        let catalog = f.root.appending(path: "archive/catalog.json")
        try Data("damaged".utf8).write(to: catalog)
        do {
            try await f.apply(preview)
            Issue.record("Restore proceeded without protection")
        } catch BackupProblem.protection {
            #expect(f.payload == preview.before)
            #expect(try f.store.load() == preview.before.board)
        }
    }

    @Test func failedBoardCommitRollsBackAndResumeUsesDurableBoard() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let preview = try await f.preview(RestoreOptions(scope: .full, groups: [.feedback]))
        let key = "ColaDeck.pendingRestore.v1"
        var interrupted: Data?
        do {
            try BackupTransaction.commit(defaults: f.defaults, before: preview.before, after: preview.after) {
                interrupted = f.defaults.data(forKey: key)
                #expect(f.payload.settings == preview.after.settings)
                throw BackupProblem.changed
            }
            Issue.record("Failed board write reported success")
        } catch BackupProblem.changed {
            #expect(f.payload == preview.before)
            #expect(f.defaults.object(forKey: key) == nil)
        }
        let journal = try #require(interrupted)
        for saved in [preview.after, preview.before] {
            f.defaults.set(journal, forKey: key)
            try BackupTransaction.resume(f.defaults, board: saved.board)
            #expect(f.payload.settings == saved.settings)
            #expect(f.defaults.object(forKey: key) == nil)
        }
    }

    @Test func confirmedSingleKeyRecoveryDoesNotRestoreCorruptionIntoHistory() async throws {
        let board = Board(first: [Tile(title: "A", symbol: "", colorIndex: 1),
                                  Tile(title: "B", symbol: "", colorIndex: 2)])
        let f = try Fixture(board: board)
        defer { f.cleanup() }
        let source = try await f.save(f.payload)
        let file = try await f.coordinator.read(source.url, password: "")
        typealias Object = [String: Any]
        var root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.url)) as? Object)
        var body = try #require(root["board"] as? Object)
        var panels = try #require(body["panels"] as? [Object])
        var slots = try #require(panels[0]["slots"] as? [Any])
        slots[0] = "damaged"
        panels[0]["slots"] = slots
        body["panels"] = panels
        root["board"] = body
        let damaged = try JSONSerialization.data(withJSONObject: root)
        try damaged.write(to: f.url)
        let model = EditorModel(store: f.store)
        #expect(model.isProtected && model.diagnostic != nil)
        let before = BackupPayload(board: model.layout, settings: f.payload.settings)
        let preview = try RestorePreview.damaged(url: source.url, file: file, before: before,
                                                 store: f.store, source: nil, full: false)
        #expect(preview.repair?.source?.index == 0)
        #expect(try Data(contentsOf: f.url) == damaged)
        try await f.coordinator.apply(preview, to: model, password: "")
        #expect(model.layout == board && model.undoTitle == nil)
        #expect(!model.isProtected && model.diagnostic == nil)
        #expect(try f.store.load() == board)
    }

    // AC-058. A missing file requires confirmation on both directions of restore
    // history. Replacing the target while deciding invalidates that confirmation.
    @Test func historyRechecksDiskAfterConfirmationAndKeepsTheAuthorizedStep() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let file = f.root.appending(path: "example.txt")
        var before = Board(first: [])
        var key = Entry(tile: Tile(title: "Example", symbol: "", colorIndex: 0), visible: true)
        key.action = .local(.file(file.path))
        try before.set(key, at: 0, on: before.normalStart)
        try before.setPageLocked(before.normalStart, enabled: true)
        try f.store.save(before)
        let model = EditorModel(store: f.store)
        var after = Board(first: [])
        key.visible = false
        key.action = .local(.file(f.root.appending(path: "other.txt").path))
        try after.set(key, at: 2, on: after.normalStart)
        try model.restoreBoard(after, replacing: before)

        model.undo()
        await model.historyTargetCheck?.value
        #expect(model.historyWarning?.contains("로컬 대상") == true)
        #expect(model.historyWarning?.contains("잠금 중") == true)
        #expect(model.layout == after)
        try Data("fixture".utf8).write(to: file)
        model.confirmHistory()
        await model.historyTargetCheck?.value
        #expect(model.layout == after && model.undoTitle != nil)
        model.undo()
        await model.historyTargetCheck?.value
        #expect(!model.historyHasTargetWarnings && model.historyWarning != nil)
        model.confirmHistory()
        await model.historyTargetCheck?.value
        #expect(model.layout == before && model.redoTitle != nil)
        model.redo()
        await model.historyTargetCheck?.value
        #expect(model.historyHasTargetWarnings && model.layout == before)
        model.confirmHistory()
        await model.historyTargetCheck?.value
        #expect(model.layout == after)
        #expect(try f.store.load() == after)
    }

    @Test func cancellingOrEditingDuringHistoryProbeNeverAppliesLateResult() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let file = f.root.appending(path: "example.txt")
        try Data("fixture".utf8).write(to: file)
        var board = Board(first: [])
        try board.saveMulti(MultiAction(name: "List", steps: [
            MultiStep(command: .delay(1)), MultiStep(command: .local(.file(file.path), wait: false))
        ]))
        let original = f.model.layout
        try f.model.restoreBoard(board, replacing: original)
        f.model.undo()
        #expect(f.model.historyTargetCheck == nil && f.model.layout == original)
        f.model.redo()
        let first = try #require(f.model.historyTargetCheck)
        f.model.cancelHistory()
        await first.value
        #expect(f.model.layout == original && f.model.redoTitle != nil)
        f.model.redo()
        let second = try #require(f.model.historyTargetCheck)
        f.model.draft.title = "New"
        await second.value
        #expect(f.model.layout == original && f.model.draft.title == "New")
        #expect(try f.store.load() == original)
    }
}

extension BackupRestoreFlowTests {
    @Test func passwordOpensOwnActionsAndAppliesStartupByDefault() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let folder = f.root.appending(path: "copies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let writer = BackupArchive(root: f.root.appending(path: "other"), vault: NoVault(),
                                   computerName: { "Source" })
        let policy = BackupPolicy(folder: folder, encrypted: true)
        var board = Board(first: [])
        var key = Entry(tile: Tile(title: "녹화", symbol: "star", colorIndex: 1))
        key.action = .obs(.record)
        key.longAction = .discord(DiscordBinding(.mute))
        try board.set(key, at: 0, on: board.pages[0])
        _ = try board.addPage()
        var settings = f.payload.settings
        settings.obs = true
        settings.home = true
        settings.discord = true
        let entry = try await writer.save(BackupPayload(board: board, settings: settings),
                                          kind: .manual, policy: policy)
        try await writer.flush(policy: policy, password: "fixture")
        let origin = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let url = origin.appending(path: entry.url.lastPathComponent)
        let file = try await f.coordinator.read(url, password: "fixture")
        #expect(!file.trusted && file.passwordAuthenticated)
        var choice = RestoreOptions.defaults(for: file.payload.board, target: .mk2)
        #expect(choice.groups == Set(BackupGeneral.Group.allCases))
        #expect(choice.selection == Set(board.pages))
        #expect(RestoreOptions.defaults(for: board, target: .d200).groups == [.feedback, .startup])
        let before = f.payload
        let plan = try RestorePreview.normal(url: url, file: file, before: before, choice: choice)
        #expect(plan.confirmationDetails.contains("다음 앱 실행"))
        #expect(!f.payload.settings.obs)
        let plain = try await f.coordinator.read(entry.url, password: "fixture")
        let safe = try RestorePreview.normal(url: entry.url, file: plain, before: before, choice: choice)
        #expect(safe.after.board.slots(safe.after.board.pages[1])[0]?.action == nil)
        choice.claimPersonal = true
        choice.groups.remove(.startup)
        let known = try RestorePreview.normal(url: entry.url, file: plain, before: before, choice: choice)
        #expect(known.after.board.slots(known.after.board.pages[1])[0]?.action == key.action)
        #expect(!known.after.settings.obs)
        try await f.coordinator.apply(plan, to: f.model, password: "fixture")
        #expect(f.payload.settings == settings)
        #expect(f.model.layout.pages.count == 3)
        #expect(f.model.layout.pages.first == before.board.pages.first)
        let restored = f.model.layout.slots(f.model.layout.pages[1])[0]
        #expect(restored?.action == key.action && restored?.longAction == key.longAction)
        #expect(try await f.entries(.protection).count == 1)
    }
}

extension BackupRestoreFlowTests {
    @Test func sharedAppendRequiresReviewedFileAndUnlockedSession() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let before = f.payload
        let url = f.root.appending(path: "pages.coladeckshare")
        var board = Board(first: [])
        var key = Entry(tile: Tile(title: "녹화", symbol: "star", colorIndex: 1))
        key.action = .obs(.record)
        try board.set(key, at: 0, on: board.pages[0])
        let export = try await LayoutSharePreview.export(board, destination: nil)
        try BackupDirectory(f.root).write(export.bytes, name: url.lastPathComponent)
        let preview = try LayoutSharePreview(LayoutSharePreview.read(url))
        #expect(!preview.lines.isEmpty)
        let epoch = f.coordinator.lockEpoch
        func install() async throws {
            try await f.coordinator.appendShared(preview, url: url, before: before.board, model: f.model,
                                                 mapping: RestoreHomeChoice(), epoch: epoch)
        }
        #expect(try await f.entries(.protection).isEmpty)
        f.session = .locked
        await #expect(throws: (any Error).self) { try await install() }
        f.session = .unlocked
        try (export.bytes + Data(" ".utf8)).write(to: url, options: .atomic)
        await #expect(throws: (any Error).self) { try await install() }
        #expect(f.payload == before && !f.coordinator.restoring)
        try export.bytes.write(to: url, options: .atomic)
        try await install()
        #expect(f.payload.settings == before.settings)
        #expect(f.model.layout.pages.count == 2)
        #expect(f.model.layout.pages.first == before.board.pages.first)
        #expect(f.model.layout.slots(f.model.layout.pages[1])[0]?.action == key.action)
        #expect(try await !f.entries(.protection).isEmpty)
        await #expect(throws: (any Error).self) { try await install() }
        #expect(f.model.layout.pages.count == 2)
    }

    // AC-087. Only chosen settings change, stale ones stop everything, and targets are listed for a new choice.
    @Test func sharedSettingsAreOptInAndUnlinkedKeysStayListed() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let before = f.payload
        var board = Board(first: [])
        var key = Entry(tile: Tile(title: "마우스", symbol: "star", colorIndex: 1))
        key.serviceDisplay = .fixed
        key.battery = BatteryRule(target: BatteryTarget(kind: .mouse, id: String(repeating: "a", count: 64)), icon: true)
        key.action = .local(.file("/Applications/ColaDeck-missing/example.txt"))
        try board.set(key, at: 0, on: board.pages[0])
        var settings = before.settings
        settings.feedback = .strong
        settings.obs = !before.settings.obs
        let preview = try await LayoutSharePreview.export(board, destination: nil, settings: settings)
        #expect(Set(preview.groups(for: .mk2)) == Set(BackupGeneral.Group.allCases))
        #expect(Set(preview.groups(for: .d200)) == [.feedback, .startup])
        let url = f.root.appending(path: "pages.coladeckshare")
        try BackupDirectory(f.root).write(preview.bytes, name: url.lastPathComponent)
        func install(_ reviewed: BackupGeneral) async throws {
            try await f.coordinator.appendShared(preview, url: url, before: before.board, model: f.model,
                                                 mapping: RestoreHomeChoice(), epoch: f.coordinator.lockEpoch,
                                                 groups: [.feedback], settings: reviewed)
        }
        await #expect(throws: (any Error).self) { try await install(settings) }
        #expect(f.payload == before)
        // The board is refused after the settings were staged, so they roll back.
        f.coordinator.available = { [defaults = f.defaults] in BackupGeneral(defaults) == before.settings }
        await #expect(throws: (any Error).self) { try await install(before.settings) }
        #expect(f.payload == before)
        f.coordinator.available = { true }
        try await install(before.settings)
        #expect(f.payload.settings.feedback == .strong && f.payload.settings.obs == before.settings.obs)
        #expect(f.model.layout.pages.count == 2)
        #expect(f.model.layout.slots(before.board.pages[0]) == before.board.slots(before.board.pages[0]))
        #expect(f.coordinator.issues.items.count == 2)
    }

    @Test func sharingUsesOnlyTheReviewedAddressAsALabel() async throws {
        var board = Board(first: [])
        let server = UUID()
        var key = Entry(tile: Tile(title: "Light", symbol: "star", colorIndex: 1))
        key.action = .ha(HABinding(serverID: server, entityID: "light.bedroom"))
        try board.set(key, at: 0, on: board.pages[0])
        let address = "https://home.example.org"
        let local = RestoreDestination(id: server, generation: 1, address: address)
        let preview = try await LayoutSharePreview.export(board, destination: local)
        let placeholder = try #require(preview.layout.addressServer)
        #expect(placeholder != server)
        #expect(preview.sources[placeholder] == ["light.bedroom"])
        #expect(preview.layout.address == address)
        let omitted = try await LayoutSharePreview.export(board, destination: nil)
        #expect(!String(decoding: omitted.bytes, as: UTF8.self).contains(address))
        #expect(omitted.layout.addressServer == nil)
        for invalid in ["https://user@example.org", address + "/token", address + "?token=value"] {
            let destination = RestoreDestination(id: server, generation: 1, address: invalid)
            await #expect(throws: (any Error).self) { try await LayoutSharePreview.export(board, destination: destination) }
        }
    }
}
