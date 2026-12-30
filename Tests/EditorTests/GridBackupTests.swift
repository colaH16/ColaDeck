import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-071. No access to a real vault, user profile or device.
@MainActor
struct GridBackupTests {
    private struct StubVault: BackupVault {
        let name: String
        func load() throws -> String { name }
        func store(_ password: String) throws { throw BackupArchiveError.keychain }
        func delete() throws { throw BackupArchiveError.keychain }
    }

    @Test func isolatedCatalogsAndTrustedPeerRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        func coordinator(_ grid: DeckGrid) -> BackupCoordinator {
            let archive = BackupArchive(root: root.appending(path: grid.rawValue), grid: grid,
                                        vault: StubVault(name: grid.rawValue))
            return BackupCoordinator(archive: archive, grid: grid, defaults: defaults, session: { .unlocked })
        }
        let mk2 = coordinator(.mk2), d200 = coordinator(.d200)
        mk2.peer = d200
        d200.peer = mk2
        #expect(BackupKeychain().account == "local")
        #expect(BackupKeychain(grid: .d200).account != BackupKeychain().account)
        try await mk2.configure(BackupOptions(automatic: false, count: 4), password: "")
        #expect(coordinator(.mk2).options.count == 4)
        #expect(coordinator(.d200).options == BackupOptions())

        let mk = Board(first: [Tile(title: "Source", symbol: "", colorIndex: 0)])
        let payload = BackupPayload(board: mk, settings: BackupGeneral(defaults))
        let entry = try await mk2.archive.save(payload, kind: .manual, policy: mk2.options.policy)
        let envelope = try Data(contentsOf: entry.url)
        #expect(!String(decoding: envelope, as: UTF8.self).contains("\"grid\""))
        #expect(try BackupDocument.decode(envelope).payload.board.grid == .mk2)
        let standalone = try await d200.archive.read(entry.url, password: nil)
        #expect(!standalone.trusted)
        let file = try await d200.read(entry.url, password: "")
        #expect(file.trusted)
        let store = BoardStore(url: root.appending(path: "boards/d200.json"), grid: .d200)
        try store.save(Board(first: [], grid: .d200))
        let editor = EditorModel(store: store)
        let original = BackupPayload(board: editor.layout, settings: BackupGeneral(defaults, grid: .d200))
        let preview = try RestorePreview.normal(url: entry.url, file: file, before: original,
                                                choice: RestoreOptions(scope: .full))
        try await d200.apply(preview, to: editor, password: "")
        await d200.finishWrites()
        #expect(try store.load() == mk.forGrid(.d200))
        let entries = try await d200.archive.status(policy: d200.options.policy).entries
        #expect(entries.map(\.kind) == [.automatic, .protection])
        let safety = try await d200.read(entries[1].url, password: "")
        #expect(safety.payload == original)
        let returned = try await mk2.read(entries[0].url, password: "")
        #expect(returned.trusted)
        #expect(returned.payload.board.grid == .d200)
        let oldEntries = try await mk2.archive.status(policy: mk2.options.policy).entries
        #expect(oldEntries == [entry])
        defaults.set("failed", forKey: "ColaDeck.backup.localFailure.d200")
        #expect(coordinator(.d200).failed)
        #expect(!coordinator(.mk2).failed)
    }

    @Test func selectedSettingsAndInterruptedRecoveryRespectTheTarget() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: StartupPolicy.usbKey)
        let source = Board(first: [])
        let target = Board(first: [], grid: .d200)
        let before = BackupPayload(board: target, settings: BackupGeneral(defaults, grid: .d200))
        var settings = BackupGeneral(defaults)
        settings.home = true
        settings.brightness.normal = 93
        let file = BackupRead(payload: BackupPayload(board: source, settings: settings),
                              id: UUID(), trusted: true, digest: Data(), date: Date())
        let choice = RestoreOptions(scope: .none, groups: [.startup, .brightness, .recovery, .usb])
        let preview = try RestorePreview.normal(url: URL(fileURLWithPath: "/unused"), file: file,
                                                before: before, choice: choice)
        #expect(preview.after.board == target)
        #expect(preview.after.settings.home)
        #expect(!preview.after.settings.usb)
        #expect(preview.after.settings.brightness == before.settings.brightness)
        let key = "ColaDeck.pendingRestore.v1.d200"
        var journal: Data?
        try BackupTransaction.commit(defaults: defaults, before: before, after: preview.after, source: .mk2) {
            journal = defaults.data(forKey: key)
        }
        #expect(defaults.bool(forKey: StartupPolicy.usbKey))
        #expect(defaults.bool(forKey: StartupPolicy.haKey))
        defaults.set(false, forKey: StartupPolicy.haKey)
        defaults.set(true, forKey: StartupPolicy.obsKey)
        let pending = try #require(journal)
        defaults.set(pending, forKey: key)
        try BackupTransaction.resume(defaults, board: source)
        #expect(defaults.data(forKey: key) == pending)
        #expect(!defaults.bool(forKey: StartupPolicy.haKey))
        try BackupTransaction.resume(defaults, board: target)
        #expect(defaults.object(forKey: key) == nil)
        #expect(defaults.bool(forKey: StartupPolicy.haKey))
        #expect(defaults.bool(forKey: StartupPolicy.usbKey))
        #expect(defaults.bool(forKey: StartupPolicy.obsKey))
    }

    @Test func d200SettingsRestoreOnlySharedGroupsToMK2() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        func coordinator(_ grid: DeckGrid) -> BackupCoordinator {
            let archive = BackupArchive(root: root.appending(path: grid.rawValue), grid: grid,
                                        vault: StubVault(name: grid.rawValue))
            return BackupCoordinator(archive: archive, grid: grid, defaults: defaults, session: { .unlocked })
        }
        let mk2 = coordinator(.mk2), d200 = coordinator(.d200)
        mk2.peer = d200
        d200.peer = mk2
        let brightness = BrightnessSettings(enabled: true, normal: 72, locked: 8)
        #expect(brightness.save(to: defaults))
        defaults.set(true, forKey: StartupPolicy.usbKey)
        defaults.set(false, forKey: USBRecovery.enabledKey)
        defaults.set("kept", forKey: "unrelated.value")

        // Device values in a D200 file must be ignored even if someone wrote them.
        var settings = BackupGeneral(defaults, grid: .d200)
        settings.home = true
        settings.feedback = .strong
        settings.usbRecovery = true
        settings.brightness = BrightnessSettings(enabled: true, normal: 11, locked: 1)
        let source = Board(first: [Tile(title: "D200", symbol: "", colorIndex: 0)], grid: .d200)
        let entry = try await d200.archive.save(BackupPayload(board: source, settings: settings),
                                                kind: .manual, policy: d200.options.policy)
        let url = root.appending(path: "boards/board.json")
        let store = BoardStore(url: url)
        try store.save(Board(first: [Tile(title: "MK.2", symbol: "", colorIndex: 0)]))
        let bytes = try Data(contentsOf: url)
        let editor = EditorModel(store: store)
        let before = BackupPayload(board: editor.layout, settings: BackupGeneral(defaults))
        let file = try await mk2.read(entry.url, password: "")
        #expect(file.trusted)
        let choice = RestoreOptions(scope: .none, groups: Set(BackupGeneral.Group.allCases))
        let preview = try RestorePreview.normal(url: entry.url, file: file, before: before, choice: choice)
        try await mk2.apply(preview, to: editor, password: "")
        await mk2.finishWrites()

        var expected = before.settings
        expected.home = true
        expected.feedback = .strong
        #expect(BackupGeneral(defaults) == expected)
        #expect(BrightnessSettings.load(from: defaults) == brightness)
        #expect(defaults.string(forKey: "unrelated.value") == "kept")
        #expect(try Data(contentsOf: url) == bytes)
        #expect(!BackupTransaction.pending(defaults, grid: .mk2))
    }

    @Test func damagedJournalIsRejectedWithoutChangingSettings() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "ColaDeck.pendingRestore.v1"
        let board = Board(first: []), peer = Board(first: [], grid: .d200)
        let brightness = BrightnessSettings(enabled: true, normal: 72, locked: 8)
        #expect(brightness.save(to: defaults))
        defaults.set("kept", forKey: "unrelated.value")
        let before = BackupPayload(board: board, settings: BackupGeneral(defaults))
        var settings = before.settings
        settings.home = true
        var captured: Data?
        try BackupTransaction.commit(defaults: defaults, before: before,
                                     after: BackupPayload(board: board, settings: settings), source: .d200) {
            captured = defaults.data(forKey: key)
        }
        let journal = try #require(captured)
        defaults.set(false, forKey: StartupPolicy.haKey)

        typealias Object = [String: Any]
        let fields = try #require(JSONSerialization.jsonObject(with: journal) as? Object)
        func damaged(_ change: (inout Object) throws -> Void) throws -> Data {
            var copy = fields
            try change(&copy)
            return try JSONSerialization.data(withJSONObject: copy)
        }
        let journals = [
            Data("damaged".utf8),
            try damaged { $0["target"] = "d200" },
            try damaged { $0["target"] = nil },
            try damaged { $0["source"] = "unknown" },
            try damaged { $0["nextBoard"] = Data([1]).base64EncodedString() },
            // A D200 source can never have changed the MK.2 brightness.
            try damaged { fields in
                var after = try #require(fields["after"] as? Object)
                after["brightness"] = ["enabled": true, "normal": 11, "locked": 1] as Object
                fields["after"] = after
            }
        ]
        for damaged in journals {
            defaults.set(damaged, forKey: key)
            #expect(throws: (any Error).self) { try BackupTransaction.resume(defaults, board: board) }
            #expect(defaults.data(forKey: key) == damaged)
            #expect(BackupGeneral(defaults) == before.settings)
        }
        // The peer may not start another settings transaction over an unresolved one.
        let peerBefore = BackupPayload(board: peer, settings: BackupGeneral(defaults, grid: .d200))
        var changed = peerBefore.settings
        changed.feedback = .strong
        var replaced = false
        do {
            try BackupTransaction.commit(defaults: defaults, before: peerBefore,
                                         after: BackupPayload(board: peer, settings: changed)) { replaced = true }
            Issue.record("Started a second transaction")
        } catch BackupProblem.settings {}
        #expect(!replaced)
        #expect(BackupGeneral(defaults) == before.settings)

        // The intact journal changes its own flag only, not settings edited since then.
        defaults.set(journal, forKey: key)
        defaults.set(FeedbackStrength.subtle.rawValue, forKey: FeedbackStrength.key)
        defaults.set(true, forKey: StartupPolicy.usbKey)
        try BackupTransaction.resume(defaults, board: board)
        #expect(!BackupTransaction.pending(defaults, grid: .mk2))
        var expected = before.settings
        expected.home = true
        expected.feedback = .subtle
        expected.usb = true
        #expect(BackupGeneral(defaults) == expected)
        #expect(defaults.string(forKey: "unrelated.value") == "kept")
    }

    @Test func legacyJournalWithoutModelsStillRecoversMK2() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "ColaDeck.pendingRestore.v1"
        let board = Board(first: [])
        let before = BackupPayload(board: board, settings: BackupGeneral(defaults))
        var settings = before.settings
        settings.usb = true
        settings.brightness = BrightnessSettings(enabled: true, normal: 72, locked: 8)
        var captured: Data?
        try BackupTransaction.commit(defaults: defaults, before: before,
                                     after: BackupPayload(board: board, settings: settings)) {
            captured = defaults.data(forKey: key)
        }
        let journal = try #require(captured)
        var fields = try #require(JSONSerialization.jsonObject(with: journal) as? [String: Any])
        fields["source"] = nil
        fields["target"] = nil
        let legacy = try JSONSerialization.data(withJSONObject: fields)
        let other = Board(first: [Tile(title: "Before", symbol: "", colorIndex: 0)])
        for (saved, expected) in [(other, before.settings), (board, settings)] {
            defaults.set(legacy, forKey: key)
            try BackupTransaction.resume(defaults, board: saved)
            #expect(BackupGeneral(defaults) == expected)
            #expect(!BackupTransaction.pending(defaults, grid: .mk2))
        }
    }

    @Test func boardRepairSettlesAnInterruptedRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let url = root.appending(path: "boards/d200.json")
        let store = BoardStore(url: url, grid: .d200)
        try store.save(Board(first: [Tile(title: "Key", symbol: "", colorIndex: 0)], grid: .d200))
        let board = try store.load()
        let archive = BackupArchive(root: root.appending(path: "archive"), grid: .d200, vault: StubVault(name: "d200"))
        let coordinator = BackupCoordinator(archive: archive, grid: .d200, defaults: defaults, session: { .unlocked })
        let before = BackupPayload(board: board, settings: BackupGeneral(defaults, grid: .d200))
        let entry = try await archive.save(before, kind: .manual, policy: coordinator.options.policy)
        var settings = before.settings
        settings.home = true
        let key = "ColaDeck.pendingRestore.v1.d200"
        var journal: Data?
        try BackupTransaction.commit(defaults: defaults, before: before,
                                     after: BackupPayload(board: board, settings: settings)) {
            journal = defaults.data(forKey: key)
        }
        defaults.set(false, forKey: StartupPolicy.haKey)
        let interrupted: Data = try #require(journal)
        defaults.set(interrupted, forKey: key)

        typealias Object = [String: Any]
        var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object)
        var body = try #require(document["board"] as? Object)
        body["timing"] = "damaged"
        document["board"] = body
        try JSONSerialization.data(withJSONObject: document).write(to: url)
        let editor = EditorModel(store: store)
        #expect(editor.isProtected)
        coordinator.resumeSettings(for: editor)
        #expect(BackupTransaction.pending(defaults, grid: .d200))

        var restored: BackupGeneral?
        coordinator.didRestore = { _, new in restored = new }
        let file = try await coordinator.read(entry.url, password: "")
        let current = BackupPayload(board: editor.layout, settings: BackupGeneral(defaults, grid: .d200))
        let preview = try RestorePreview.damaged(url: entry.url, file: file, before: current,
                                                 store: store, source: nil, full: false)
        try await coordinator.apply(preview, to: editor, password: "")
        await coordinator.finishWrites()
        #expect(editor.layout == board)
        #expect(!BackupTransaction.pending(defaults, grid: .d200))
        #expect(defaults.bool(forKey: StartupPolicy.haKey))
        #expect(restored == settings)
        #expect(!coordinator.failed)
    }

    @Test func retryAfterProtectedLaunchSettlesAnInterruptedRestoreBeforeEditing() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let url = root.appending(path: "boards/d200.json")
        let store = BoardStore(url: url, grid: .d200)
        try store.save(Board(first: [Tile(title: "Key", symbol: "", colorIndex: 0)], grid: .d200))
        let board = try store.load()
        let original = try Data(contentsOf: url)
        func coordinator() -> BackupCoordinator {
            let archive = BackupArchive(root: root.appending(path: "archive"), grid: .d200, vault: StubVault(name: "d200"))
            return BackupCoordinator(archive: archive, grid: .d200, defaults: defaults, session: { .unlocked })
        }
        let before = BackupPayload(board: board, settings: BackupGeneral(defaults, grid: .d200))
        var settings = before.settings
        settings.home = true
        let key = "ColaDeck.pendingRestore.v1.d200"
        var journal: Data?
        try BackupTransaction.commit(defaults: defaults, before: before,
                                     after: BackupPayload(board: board, settings: settings)) {
            journal = defaults.data(forKey: key)
        }
        defaults.set(false, forKey: StartupPolicy.haKey)
        let interrupted: Data = try #require(journal)
        defaults.set(interrupted, forKey: key)

        try Data("broken".utf8).write(to: url)
        let editor = EditorModel(store: store)
        #expect(editor.isProtected)
        let first = coordinator()
        var restored: [BackupGeneral] = []
        first.didRestore = { _, new in restored.append(new) }
        first.start(editor)
        editor.retryLoad() // Still damaged.
        #expect(editor.isProtected && restored.isEmpty)
        #expect(defaults.data(forKey: key) == interrupted)
        #expect(!defaults.bool(forKey: StartupPolicy.haKey))

        try original.write(to: url)
        editor.retryLoad()
        #expect(!editor.isProtected && editor.layout == board)
        #expect(!BackupTransaction.pending(defaults, grid: .d200))
        #expect(defaults.bool(forKey: StartupPolicy.haKey))
        #expect(restored == [settings])
        editor.reload()
        #expect(restored.count == 1)

        editor.addPage()
        let edited = try store.load()
        #expect(edited != board && editor.layout == edited)
        await first.finishWrites()
        await first.prepareToQuit()
        #expect(!first.failed)

        // The next launch has no journal left that could undo the setting.
        let next = coordinator()
        next.start(EditorModel(store: store))
        #expect(defaults.bool(forKey: StartupPolicy.haKey))
        await next.finishWrites()
        await next.prepareToQuit()
        #expect(!next.failed)
    }

    @Test(arguments: [false, true])
    func postponedRecoveryKeepsEachChangedField(relaunched: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func write(_ settings: BackupGeneral) {
            #expect(settings.brightness.save(to: defaults))
            defaults.set(settings.feedback.rawValue, forKey: FeedbackStrength.key)
            defaults.set(settings.usbRecovery, forKey: USBRecovery.enabledKey)
            defaults.set(settings.usb, forKey: StartupPolicy.usbKey)
            defaults.set(settings.home, forKey: StartupPolicy.haKey)
            defaults.set(settings.discord, forKey: StartupPolicy.discordKey)
            defaults.set(settings.obs, forKey: StartupPolicy.obsKey)
            #expect(BackupGeneral(defaults) == settings)
        }
        let board = Board(first: [])
        let before = BackupPayload(board: board, settings: BackupGeneral(defaults))
        var after = before.settings
        after.brightness = BrightnessSettings(enabled: true, normal: 72, locked: 8)
        after.feedback = .strong
        after.usbRecovery = false
        after.usb = true
        after.home = true
        after.discord = true
        after.obs = true
        let key = "ColaDeck.pendingRestore.v1", baselineKey = "ColaDeck.pendingRestoreBaseline.v1"
        var captured: Data?
        try BackupTransaction.commit(defaults: defaults, before: before,
                                     after: BackupPayload(board: board, settings: after)) {
            captured = defaults.data(forKey: key)
        }
        let journal = try #require(captured)

        let fields: [(inout BackupGeneral, BackupGeneral) -> Void] = [
            { $0.brightness.enabled = $1.brightness.enabled },
            { $0.brightness.normal = $1.brightness.normal },
            { $0.brightness.locked = $1.brightness.locked },
            { $0.feedback = $1.feedback },
            { $0.usbRecovery = $1.usbRecovery },
            { $0.usb = $1.usb },
            { $0.home = $1.home },
            { $0.discord = $1.discord },
            { $0.obs = $1.obs }
        ]
        for copy in fields {
            // The app died after writing only this field. The user then takes it back.
            var partial = before.settings
            copy(&partial, after)
            write(partial)
            defaults.set(journal, forKey: key)
            BackupTransaction.postpone(defaults, grid: .mk2)
            #expect(BackupGeneral(defaults) == partial)
            write(before.settings)
            if relaunched { BackupTransaction.postpone(defaults, grid: .mk2) }
            #expect(defaults.data(forKey: key) == journal)

            try BackupTransaction.resume(defaults, board: board)
            var expected = after
            copy(&expected, before.settings)
            #expect(BackupGeneral(defaults) == expected)
            #expect(!BackupTransaction.pending(defaults, grid: .mk2))
            #expect(defaults.object(forKey: baselineKey) == nil)
        }
    }

    @Test func baselineBelongsToOneIntactJournal() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "ColaDeck.pendingRestore.v1", baselineKey = "ColaDeck.pendingRestoreBaseline.v1"
        let board = Board(first: [])
        BackupTransaction.postpone(defaults, grid: .mk2)
        #expect(defaults.object(forKey: baselineKey) == nil)
        let damaged = Data("damaged".utf8)
        defaults.set(damaged, forKey: key)
        BackupTransaction.postpone(defaults, grid: .mk2)
        #expect(defaults.data(forKey: key) == damaged)
        #expect(defaults.object(forKey: baselineKey) == nil)
        defaults.removeObject(forKey: key)

        let before = BackupPayload(board: board, settings: BackupGeneral(defaults))
        func journal(_ change: (inout BackupGeneral) -> Void) throws -> Data {
            var settings = before.settings
            change(&settings)
            var captured: Data?
            try BackupTransaction.commit(defaults: defaults, before: before,
                                         after: BackupPayload(board: board, settings: settings)) {
                captured = defaults.data(forKey: key)
            }
            defaults.set(false, forKey: StartupPolicy.haKey)
            defaults.set(false, forKey: StartupPolicy.obsKey)
            return try #require(captured)
        }
        let first = try journal { $0.home = true }
        let second = try journal { $0.home = true; $0.obs = true }
        defaults.set(true, forKey: StartupPolicy.haKey)
        defaults.set(first, forKey: key)
        BackupTransaction.postpone(defaults, grid: .mk2)
        let stale = try #require(defaults.data(forKey: baselineKey))
        defaults.set(false, forKey: StartupPolicy.haKey)

        // Another journal ignores this baseline and recovers in full.
        defaults.set(second, forKey: key)
        try BackupTransaction.resume(defaults, board: board)
        #expect(defaults.bool(forKey: StartupPolicy.haKey) && defaults.bool(forKey: StartupPolicy.obsKey))
        #expect(defaults.object(forKey: baselineKey) == nil)

        // One left behind without its journal goes away at the next launch, or with the next restore.
        defaults.set(stale, forKey: baselineKey)
        try BackupTransaction.resume(defaults, board: board)
        #expect(defaults.object(forKey: baselineKey) == nil)
        defaults.set(false, forKey: StartupPolicy.haKey)
        defaults.set(false, forKey: StartupPolicy.obsKey)
        defaults.set(stale, forKey: baselineKey)
        _ = try journal { $0.home = true }
        #expect(defaults.object(forKey: baselineKey) == nil)
    }

    @Test func choicesMadeWhileProtectedSurviveRelaunchAndRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let url = root.appending(path: "boards/d200.json")
        let store = BoardStore(url: url, grid: .d200)
        try store.save(Board(first: [Tile(title: "Key", symbol: "", colorIndex: 0)], grid: .d200))
        let board = try store.load()
        let original = try Data(contentsOf: url)
        func coordinator() -> BackupCoordinator {
            let archive = BackupArchive(root: root.appending(path: "archive"), grid: .d200, vault: StubVault(name: "d200"))
            return BackupCoordinator(archive: archive, grid: .d200, defaults: defaults, session: { .unlocked })
        }
        let before = BackupPayload(board: board, settings: BackupGeneral(defaults, grid: .d200))
        var settings = before.settings
        settings.home = true
        settings.discord = true
        let key = "ColaDeck.pendingRestore.v1.d200", baselineKey = "ColaDeck.pendingRestoreBaseline.v1"
        var captured: Data?
        try BackupTransaction.commit(defaults: defaults, before: before,
                                     after: BackupPayload(board: board, settings: settings)) {
            captured = defaults.data(forKey: key)
        }
        // HA was written before the app died, Discord was not.
        defaults.set(false, forKey: StartupPolicy.discordKey)
        let journal = try #require(captured)
        defaults.set(journal, forKey: key)
        try Data("broken".utf8).write(to: url)

        let first = coordinator()
        first.start(EditorModel(store: store))
        let baseline = try #require(defaults.data(forKey: baselineKey + ".d200"))
        defaults.set(false, forKey: StartupPolicy.haKey)
        let brightness = BrightnessSettings(enabled: true, normal: 72, locked: 8)
        #expect(brightness.save(to: defaults))
        defaults.set(true, forKey: StartupPolicy.usbKey)
        await first.prepareToQuit()

        let editor = EditorModel(store: store)
        let next = coordinator()
        var restored: [BackupGeneral] = []
        next.didRestore = { _, new in restored.append(new) }
        next.start(editor)
        editor.retryLoad() // Still damaged.
        // The MK.2 has nothing pending and leaves the D200 recovery alone.
        BackupTransaction.postpone(defaults, grid: .mk2)
        try BackupTransaction.resume(defaults, board: Board(first: []))
        #expect(editor.isProtected && restored.isEmpty)
        #expect(defaults.data(forKey: key) == journal)
        #expect(defaults.data(forKey: baselineKey + ".d200") == baseline)
        #expect(defaults.object(forKey: baselineKey) == nil)

        try original.write(to: url)
        editor.retryLoad()
        #expect(!editor.isProtected && editor.layout == board)
        #expect(!defaults.bool(forKey: StartupPolicy.haKey))
        #expect(defaults.bool(forKey: StartupPolicy.discordKey))
        #expect(BrightnessSettings.load(from: defaults) == brightness)
        #expect(defaults.bool(forKey: StartupPolicy.usbKey))
        #expect(!BackupTransaction.pending(defaults, grid: .d200))
        #expect(defaults.object(forKey: baselineKey + ".d200") == nil)
        settings.home = false
        #expect(restored == [settings])
        await next.finishWrites()
        await next.prepareToQuit()
        #expect(!next.failed)
    }
}
