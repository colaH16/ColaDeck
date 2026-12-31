import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-089. Temporary folders, isolated defaults and a fake vault and session. No app, keychain or user data.
@MainActor
struct BackupCommandTests {
    private struct Vault: BackupVault {
        var read: @Sendable () throws -> String = { "test-secret" }
        func load() throws -> String { try read() }
        func store(_ password: String) throws { throw BackupArchiveError.keychain }
        func delete() throws { throw BackupArchiveError.keychain }
    }

    private struct Unexpected: Error {}

    @MainActor
    private final class Rig {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = "ColaDeck.Tests." + UUID().uuidString
        let defaults: UserDefaults
        var session: () -> ConsoleSession = { .unlocked }
        var isOrdinaryUser = true
        var isApp = true
        var silenced = true
        var vault = Vault()
        var flush: (@Sendable (BackupArchive, UUID, BackupPolicy, String?) async throws -> Void)?
        var timeout = Duration.seconds(30)
        private(set) var output: [String] = []
        private(set) var failures: [String] = []

        var app: URL { root.appending(path: "app") }
        var shared: URL { root.appending(path: "shared-folder") }

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func base(_ grid: DeckGrid) -> URL { grid == .mk2 ? app : app.appending(path: "D200") }
        func boardURL(_ grid: DeckGrid) -> URL { base(grid).appending(path: "board.json") }
        func store(_ grid: DeckGrid) -> BoardStore { BoardStore(url: boardURL(grid), grid: grid) }
        func archive(_ grid: DeckGrid) -> BackupArchive {
            BackupArchive(root: base(grid).appending(path: "Backups"), grid: grid, vault: vault)
        }

        func board(_ grid: DeckGrid, title: String = "private-title") -> Board {
            Board(first: [Tile(title: title, symbol: "", colorIndex: 0)], grid: grid)
        }

        func options(encrypted: Bool = false, remember: Bool = false) -> BackupOptions {
            BackupOptions(automatic: false, folder: shared, encrypted: encrypted, remember: remember)
        }

        func configure(_ grid: DeckGrid, _ options: BackupOptions) throws {
            defaults.set(try JSONEncoder().encode(options), forKey: grid.backupKey(BackupOptions.key))
        }

        func prepare(_ grid: DeckGrid, _ options: BackupOptions? = nil) throws {
            try store(grid).save(board(grid))
            try configure(grid, options ?? self.options())
        }

        func run(_ command: BackupCommand = .backup(nil)) async -> Int32 {
            var environment = BackupCommandRunner.Environment(
                root: app, defaults: defaults, isApp: { self.isApp }, isOrdinaryUser: { self.isOrdinaryUser },
                session: session, archive: { [vault] in BackupArchive(root: $1, grid: $0, vault: vault) },
                silenceKeychain: { self.silenced }, timeout: timeout,
                output: { self.output.append($0) }, failure: { self.failures.append($0) })
            if let flush { environment.flush = flush }
            return await BackupCommandRunner(environment: environment).run(command)
        }

        /// Every message so far, which must never contain private values.
        func text() -> String {
            let all = (output + failures).joined(separator: "\n")
            for secret in [root.lastPathComponent, "shared-folder", "private-title", "test-secret"] {
                #expect(!all.contains(secret))
            }
            return all
        }

        func files(in folder: URL) -> Set<String> {
            Set(FileManager.default.subpaths(atPath: folder.path(percentEncoded: false)) ?? [])
        }

        func exports() -> [URL] {
            files(in: shared).filter { $0.hasSuffix(".coladeckbackup") }.map { shared.appending(path: $0) }
        }
    }

    private func using(_ body: @MainActor (Rig) async throws -> Void) async throws {
        let rig = try Rig()
        defer { rig.cleanup() }
        try await body(rig)
    }

    // MARK: - Arguments

    @Test func appLaunchesAreNeverCommands() {
        let app = "/Applications/ColaDeck.app/Contents/MacOS/ColaDeck"
        for arguments in [[], [app], [app, "-psn_0_12345"], [app, "-NSDocumentRevisionsDebugMode", "YES"],
                          [app, "-AppleLanguages", "(ko)"]] {
            #expect(BackupCommand(arguments: arguments) == nil)
        }
    }

    @Test(arguments: ["coladeck", "/opt/homebrew/bin/coladeck"])
    func exactArguments(program: String) {
        func parse(_ options: String...) -> BackupCommand? { BackupCommand(arguments: [program] + options) }
        #expect(parse("backup") == .backup(nil))
        #expect(parse("backup", "--device", "mk2") == .backup(.mk2))
        #expect(parse("backup", "--device", "d200") == .backup(.d200))
        for help in [parse("help"), parse("--help"), parse("-h"), parse("backup", "--help"), parse("backup", "-h")] {
            #expect(help == .help)
        }
        for invalid in [
            parse(), parse(""), parse("Backup"), parse("restore"), parse("backup", "--device"),
            parse("backup", "--device", "MK2"), parse("backup", "--device=mk2"), parse("backup", "mk2"),
            parse("backup", "--device", "mk2", "--device", "d200"), parse("backup", "--password", "test-secret"),
            parse("--password", "test-secret"), parse("backup", "/tmp"), parse("backup", "--folder", "/tmp"),
            parse("backup", "-ColaDeck.backups.v1", "x")
        ] {
            #expect(invalid == .invalid)
        }
        #expect(BackupCommand(arguments: ["/x/ColaDeck.app/Contents/MacOS/ColaDeck", "backup"]) == .backup(nil))
    }

    @Test func helpAndUsageTouchNothing() async throws {
        try await using { rig in
            rig.session = { .locked }
            #expect(await rig.run(.help) == 0)
            #expect(rig.output.count == 1 && rig.failures.isEmpty)
            #expect(await rig.run(.invalid) == 64)
            #expect(rig.failures.count == 1)
            #expect(rig.text().contains("coladeck backup [--device mk2|d200]"))
            #expect(rig.files(in: rig.app).isEmpty)
        }
    }

    // MARK: - Backing up

    @Test func bothDevicesAreEncryptedAndOnlyNewBackupsAreSent() async throws {
        try await using { rig in
            let options = rig.options(encrypted: true, remember: true)
            var older: [DeckGrid: BackupEntry] = [:]
            for grid in DeckGrid.allCases {
                try rig.prepare(grid, options)
                let payload = BackupPayload(board: rig.board(grid), settings: BackupGeneral(rig.defaults, grid: grid))
                older[grid] = try await rig.archive(grid).save(payload, kind: .manual, policy: options.policy)
            }
            #expect(await rig.run() == 0)
            #expect(rig.output.count == 2 && rig.failures.isEmpty)
            _ = rig.text()
            #expect(rig.exports().count == 2)
            for grid in DeckGrid.allCases {
                let archive = rig.archive(grid)
                let status = try await archive.status(policy: options.policy)
                #expect(status.entries.count == 2 && status.pending == 1)
                let newest = try #require(status.newest)
                #expect(newest.kind == .manual && newest.id != older[grid]?.id)
                let export = try #require(rig.exports().first { $0.lastPathComponent == newest.url.lastPathComponent })
                await #expect(throws: BackupArchiveError.password) { try await archive.read(export, password: nil) }
                let read = try await archive.read(export, password: "test-secret")
                #expect(read.payload.board == rig.board(grid) && read.passwordAuthenticated && read.trusted)
            }
        }
    }

    @Test func unconfiguredDevicesAreSkipped() async throws {
        try await using { rig in
            try rig.prepare(.mk2)
            try rig.store(.d200).save(rig.board(.d200))
            #expect(await rig.run() == 0)
            #expect(rig.text().contains("프로필 1 (mk2): 이 Mac에 백업함"))
            #expect(rig.text().contains("프로필 2 (d200): 건너뜀"))
            #expect(rig.files(in: rig.base(.d200)) == ["board.json"])
            #expect(await rig.run(.backup(.d200)) == 1)
            #expect(rig.failures.count == 1)
            #expect(rig.exports().count == 1)
        }
    }

    @Test func customProfileNamesAreNeverPrinted() async throws {
        try await using { rig in
            for grid in DeckGrid.allCases {
                rig.defaults.set("private-title", forKey: "profile.name." + grid.rawValue)
                try rig.prepare(grid)
            }
            #expect(await rig.run() == 0)
            try Data("broken".utf8).write(to: rig.boardURL(.mk2))
            #expect(await rig.run() == 1)
            #expect(rig.text().contains("프로필 1 (mk2): 백업하지 않음"))
        }
    }

    @Test func nothingEligibleCreatesNothing() async throws {
        try await using { rig in
            #expect(await rig.run() == 1)
            // A folder without a board, then a board without a folder.
            try rig.configure(.mk2, rig.options())
            #expect(await rig.run() == 1)
            #expect(rig.files(in: rig.app).isEmpty)
            try rig.store(.d200).save(rig.board(.d200))
            var options = rig.options()
            options.folder = nil
            try rig.configure(.d200, options)
            let before = rig.files(in: rig.app)
            #expect(await rig.run() == 1)
            #expect(rig.files(in: rig.app) == before && rig.exports().isEmpty)
            _ = rig.text()
        }
    }

    @Test func missingFolderStillLeavesALocalBackup() async throws {
        try await using { rig in
            try rig.prepare(.mk2)
            try FileManager.default.removeItem(at: rig.shared)
            #expect(await rig.run(.backup(.mk2)) == 1)
            #expect(rig.text().contains("이 Mac에 백업함, 지정 폴더 전송은 확인하지 못함"))
            let status = try await rig.archive(.mk2).status(policy: rig.options().policy)
            #expect(status.entries.count == 1 && status.pending == 1)
        }
    }

    @Test func oneFailureDoesNotStopTheOtherDevice() async throws {
        try await using { rig in
            try rig.prepare(.mk2)
            try rig.prepare(.d200)
            try Data("broken".utf8).write(to: rig.boardURL(.mk2))
            #expect(await rig.run() == 1)
            #expect(rig.output.count == 1 && rig.failures.count == 1)
            #expect(rig.exports().count == 1)
            #expect(try Data(contentsOf: rig.boardURL(.mk2)) == Data("broken".utf8))
        }
    }

    // MARK: - Boards and settings

    @Test func savedBoardNeverMigratesOrInvents() async throws {
        try await using { rig in
            let store = rig.store(.mk2)
            #expect(try store.savedBoard() == nil)
            // Even an unusable v1 file is irrelevant here, although load() would report it.
            let legacy = rig.app.appending(path: "layout.json")
            try Data("old".utf8).write(to: legacy)
            #expect(try store.savedBoard() == nil)
            #expect(rig.files(in: rig.app) == ["layout.json"])
            try FileManager.default.removeItem(at: legacy)

            try store.save(rig.board(.mk2))
            #expect(try store.savedBoard() == rig.board(.mk2))
            #expect(throws: BoardMigrationFailure.self) {
                try BoardStore(url: rig.boardURL(.mk2), grid: .d200).savedBoard()
            }
            var file = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: rig.boardURL(.mk2))) as? [String: Any])
            var body = try #require(file["board"] as? [String: Any])
            body["pageSettings"] = nil
            file["board"] = body
            file["version"] = 5
            let old = try JSONSerialization.data(withJSONObject: file)
            try old.write(to: rig.boardURL(.mk2))
            #expect(throws: BoardMigrationFailure.self) { try store.savedBoard() }
            #expect(try Data(contentsOf: rig.boardURL(.mk2)) == old)
            #expect(rig.files(in: rig.app) == ["board.json"])
        }
    }

    @Test func damagedOrIncompleteSettingsStopBeforeAnyFile() async throws {
        try await using { rig in
            try rig.prepare(.mk2)
            let key = BackupOptions.key
            var invalid = rig.options()
            invalid.count = 0
            let values: [Any] = [Data("damaged".utf8), "text", try JSONEncoder().encode(invalid),
                                 try JSONEncoder().encode(rig.options(encrypted: true, remember: false))]
            for value in values {
                rig.defaults.set(value, forKey: key)
                #expect(await rig.run(.backup(.mk2)) == 1)
            }
            try rig.configure(.mk2, rig.options())
            for (key, value) in [(FeedbackStrength.key, "unknown"), ("ColaDeck.pendingRestore.v1.d200", "pending")] {
                rig.defaults.set(value, forKey: key)
                #expect(await rig.run(.backup(.mk2)) == 1)
                rig.defaults.removeObject(forKey: key)
            }
            #expect(rig.failures.count == values.count + 2)
            #expect(rig.files(in: rig.app) == ["board.json"] && rig.exports().isEmpty)
            #expect(await rig.run(.backup(.mk2)) == 0)
            _ = rig.text()
        }
    }

    @Test func unavailablePasswordNeverDowngrades() async throws {
        try await using { rig in
            try rig.prepare(.mk2, rig.options(encrypted: true, remember: true))
            rig.vault.read = { throw BackupArchiveError.keychain }
            #expect(await rig.run() == 1)
            rig.vault.read = { "" }
            #expect(await rig.run() == 1)
            rig.vault.read = { "test-secret" }
            rig.silenced = false
            #expect(await rig.run() == 1)
            #expect(rig.exports().isEmpty)
            #expect(!rig.files(in: rig.app).contains("Backups"))
            _ = rig.text()
        }
    }

    @Test func boardChangedDuringPreparationIsNotSaved() async throws {
        try await using { rig in
            try rig.prepare(.mk2, rig.options(encrypted: true, remember: true))
            let store = rig.store(.mk2), next = rig.board(.mk2, title: "edited")
            rig.vault.read = {
                try store.save(next)
                return "test-secret"
            }
            #expect(await rig.run(.backup(.mk2)) == 1)
            #expect(!rig.files(in: rig.app).contains("Backups") && rig.exports().isEmpty)
            // Settled now, so the same command succeeds.
            #expect(await rig.run(.backup(.mk2)) == 0)
        }
    }

    // MARK: - Session, lock and timeout

    @Test func requiresTheAppAndAnUnlockedOrdinaryUser() async throws {
        try await using { rig in
            try rig.prepare(.mk2)
            for session in [ConsoleSession.locked, .unknown] {
                rig.session = { session }
                #expect(await rig.run() == 1)
            }
            rig.session = { .unlocked }
            rig.isOrdinaryUser = false
            #expect(await rig.run() == 1)
            rig.isOrdinaryUser = true
            rig.isApp = false
            #expect(await rig.run() == 1)
            #expect(rig.failures.count == 4 && rig.output.isEmpty)
            #expect(rig.files(in: rig.app) == ["board.json"])
        }
    }

    @Test func lockingAfterTheLocalSaveStopsDelivery() async throws {
        try await using { rig in
            try rig.prepare(.mk2)
            let catalog = rig.app.appending(path: "Backups/catalog.json").path(percentEncoded: false)
            rig.session = { FileManager.default.fileExists(atPath: catalog) ? .locked : .unlocked }
            rig.flush = { _, _, _, _ in Issue.record("Sent while locked") }
            #expect(await rig.run(.backup(.mk2)) == 1)
            #expect(rig.text().contains("이 Mac에 백업함, 지정 폴더 전송은 확인하지 못함"))
            #expect(rig.exports().isEmpty)
        }
    }

    @Test func secondCommandIsRefusedWhileTheAppCanSave() async throws {
        try await using { rig in
            try rig.prepare(.mk2)
            do {
                let other = try BackupDirectory(rig.app).child(BackupCommandRunner.lockName, create: true)
                try other.lock()
                defer { withExtendedLifetime(other) {} }
                #expect(await rig.run() == 1)
                #expect(rig.failures.count == 1 && rig.output.count == 1)
                #expect(!rig.files(in: rig.app).contains("Backups"))
            }
            // The app keeps saving during a delivery.
            let store = rig.store(.mk2), next = rig.board(.mk2, title: "edited")
            rig.flush = { _, _, _, _ in try store.save(next) }
            #expect(await rig.run(.backup(.mk2)) == 0)
            #expect(try store.savedBoard() == next)
        }
    }

    @Test func stalledAndFailedDeliveriesEnd() async throws {
        try await using { rig in
            try rig.prepare(.mk2)
            rig.flush = { _, _, _, _ in throw Unexpected() }
            #expect(await rig.run(.backup(.mk2)) == 1)
            rig.flush = { _, _, _, _ in try await Task.sleep(for: .seconds(20)) }
            rig.timeout = .milliseconds(50)
            let start = ContinuousClock.now
            #expect(await rig.run(.backup(.mk2)) == 1)
            #expect(ContinuousClock.now - start < .seconds(10))
            #expect(rig.output.isEmpty && rig.failures.count == 2)
            #expect(rig.text().contains("지정 폴더가 응답하지 않습니다."))
        }
    }
}
