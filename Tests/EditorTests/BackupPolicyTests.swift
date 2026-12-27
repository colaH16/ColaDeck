import DeckCore
import Foundation
import Testing
@testable import ColaDeck

@MainActor
struct BackupPolicyTests {
    @Test func unlockedWarningsAreSpacedAndRecoveryResetsClock() {
        var clock = BackupWarningClock()
        func show(failed: Bool, unlocked: Bool, now: TimeInterval) -> Bool {
            clock.shouldShow(failed: failed, unlocked: unlocked, now: now)
        }
        #expect(show(failed: true, unlocked: true, now: 0))
        #expect(!show(failed: true, unlocked: true, now: 1799))
        #expect(show(failed: true, unlocked: true, now: 1800))
        #expect(!show(failed: true, unlocked: false, now: 3600))
        #expect(show(failed: true, unlocked: true, now: 3601))
        #expect(!show(failed: false, unlocked: true, now: 3602))
        #expect(show(failed: true, unlocked: true, now: 3603))
    }

    @Test func localDefaultsAndSafeFolders() {
        var options = BackupOptions()
        #expect(options.valid && options.automatic && options.folder == nil && !options.remember)
        #expect(options.count == 50 && options.days == 30 && options.interval == 5)
        options.folder = URL(string: "https://example.invalid/")
        #expect(!options.valid)
        options.folder = URL(fileURLWithPath: "/tmp")
        #expect(options.valid)
        options.externalCount = 0
        #expect(!options.valid)
    }

    private struct Offline: BackupVault {
        func load() throws -> String { throw BackupArchiveError.keychain }
        func store(_ password: String) throws { throw BackupArchiveError.keychain }
        func delete() throws { throw BackupArchiveError.keychain }
    }

    @Test func neverDowngradeOrPersistSecrets() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        let target = root.appending(path: "share")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let coordinator = BackupCoordinator(archive: BackupArchive(root: root.appending(path: "private"), vault: Offline()),
                                            defaults: defaults, session: { .unlocked })
        var options = BackupOptions(folder: target)
        do {
            try await coordinator.configure(options, password: "")
            Issue.record("Accepted a new encrypted destination without credentials")
        } catch BackupProblem.password {}
        options.remember = true
        do {
            try await coordinator.configure(options, password: "not-stored")
            Issue.record("Ignored vault failure")
        } catch BackupArchiveError.keychain {}
        #expect(coordinator.options.folder == nil)
        options.remember = false
        try await coordinator.configure(options, password: "not-stored")
        defaults.set("not-exported", forKey: "unrelated.login")
        coordinator.capture(Board(first: []))
        await coordinator.finishWrites()
        coordinator.locked()
        await coordinator.retry()
        #expect(coordinator.exportFailure != nil && coordinator.status?.pending == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        let local = try #require(coordinator.status?.newest)
        #expect(try Data(contentsOf: local.url).range(of: Data("not-exported".utf8)) == nil)
        #expect(defaults.data(forKey: BackupOptions.key)?.range(of: Data("not-stored".utf8)) == nil)
        await coordinator.retry(password: "not-stored")
        #expect(!coordinator.failed && coordinator.status?.pending == 0)
    }

    @Test func manualFailureAndRetryAcrossLaunches() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        let path = root.appending(path: "archive")
        let store = BoardStore(url: root.appending(path: "board.json"))
        try store.save(Board(first: []))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = EditorModel(store: store)
        let archive = BackupArchive(root: path, vault: Offline())
        let first = BackupCoordinator(archive: archive, defaults: defaults, session: { .unlocked })
        try await first.configure(BackupOptions(automatic: false), password: "")
        try FileManager.default.removeItem(at: path)
        try Data("occupied".utf8).write(to: path)
        do {
            try await first.manual(model)
            Issue.record("Wrote to an occupied location")
        } catch {}
        #expect(first.failed)
        try FileManager.default.removeItem(at: path)
        let next = BackupCoordinator(archive: archive, defaults: defaults, session: { .unlocked })
        #expect(next.failed)
        next.start(model)
        await next.retry()
        await next.prepareToQuit()
        #expect(!next.failed && !next.options.automatic)
        let entries = try await archive.status(policy: next.options.policy).entries
        #expect(entries.count == 1 && entries.first?.kind == .manual)
    }

    @Test func otherSaveDuringRestoreCheckAndBoundedExit() async throws {
        let id = UUID().uuidString
        let defaults = UserDefaults(suiteName: id)!
        let root = FileManager.default.temporaryDirectory.appending(path: id)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        let archive = BackupArchive(root: root, vault: Offline())
        let coordinator = BackupCoordinator(archive: archive, defaults: defaults, session: { .unlocked })
        try coordinator.beginRestore()
        coordinator.capture(Board(first: []))
        #expect(coordinator.writing)
        coordinator.endRestore()
        await coordinator.prepareToQuit(timeout: .zero)
        #expect(coordinator.failed)
        await coordinator.finishWrites()
        let status = try await archive.status(policy: coordinator.options.policy)
        #expect(status.entries.count == 1 && !coordinator.failed)
    }

    @Test func stalledFolderAllowsLocalRestoreManualSaveAndDestinationChange() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        let first = root.appending(path: "one"), second = root.appending(path: "two")
        for url in [first, second] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = BoardStore(url: root.appending(path: "board.json"))
        let board = Board(first: [])
        try store.save(board)
        let model = EditorModel(store: store)
        let holdFirst = DispatchSemaphore(value: 1)
        let resume = DispatchSemaphore(value: 0)
        defer { holdFirst.signal(); resume.signal() }
        let signal = AsyncStream<Void>.makeStream()
        let archive = BackupArchive(root: root.appending(path: "archive"), vault: Offline(), beforeExport: {
            if holdFirst.wait(timeout: .now()) == .success {
                signal.continuation.yield(())
                #expect(resume.wait(timeout: .now() + 6) == .success)
            }
        })
        let coordinator = BackupCoordinator(archive: archive, defaults: defaults, session: { .unlocked })
        var options = BackupOptions(automatic: false, count: 1, days: 0, folder: first, encrypted: false)
        try await coordinator.configure(options, password: "")
        let original = BackupPayload(board: board, settings: BackupGeneral(defaults))
        var updated = original.settings
        updated.feedback = .strong
        let entry = try await archive.save(BackupPayload(board: board, settings: updated), kind: .manual, policy: options.policy)
        let transfer = Task { await coordinator.retry() }
        var events = signal.stream.makeAsyncIterator()
        _ = await events.next()
        #expect(!coordinator.working && coordinator.exporting.contains(first))
        try await coordinator.manual(model)
        let file = try await coordinator.read(entry.url, password: "")
        let preview = try RestorePreview.normal(url: entry.url, file: file, before: original,
                                                choice: RestoreOptions(scope: .none, groups: [.feedback]))
        try await coordinator.apply(preview, to: model, password: "")
        #expect(BackupGeneral(defaults).feedback == .strong)
        options.folder = nil
        options.count = 50
        try await coordinator.configure(options, password: "")
        for _ in 0..<3 { try await archive.save(original, kind: .automatic, policy: options.policy) }
        #expect(coordinator.options.folder == nil)
        options.folder = second
        try await coordinator.configure(options, password: "")
        try await archive.save(original, kind: .manual, policy: options.policy)
        await coordinator.retry()
        #expect(coordinator.status?.lastExport != nil && coordinator.status?.pending == 0)
        resume.signal()
        await transfer.value
        #expect(!coordinator.failed && coordinator.exporting.isEmpty)
        #expect(coordinator.status?.entries.filter { $0.kind == .manual }.count == 3)
        #expect(coordinator.status?.entries.filter { $0.kind == .automatic }.count == 3)
    }
}
