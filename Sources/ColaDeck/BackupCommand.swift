import Darwin
import DeckCore
import DeckGuardShared
import Foundation
import Security

/// AC-089. What the command line asks for. Nil means that this is an ordinary app launch.
enum BackupCommand: Equatable, Sendable {
    /// Nil is every profile with a saved board and a backup folder. The values of `--device` are the
    /// fixed identifiers of the profiles, whichever deck shows them.
    case backup(DeckGrid?)
    case help
    case invalid

    static let name = "coladeck"

    /// Finder, `open` and the restart button run the executable under its own name, possibly with
    /// arguments from macOS. Those stay app launches.
    init?(arguments: [String]) {
        guard let program = arguments.first else { return nil }
        let options = Array(arguments.dropFirst())
        let linked = program.split(separator: "/").last.map(String.init) == Self.name
        guard linked || ["backup", "help", "--help", "-h"].contains(options.first) else { return nil }
        switch options {
        case ["help"], ["--help"], ["-h"], ["backup", "--help"], ["backup", "-h"]: self = .help
        case ["backup"]: self = .backup(nil)
        case ["backup", "--device", "mk2"]: self = .backup(.mk2)
        case ["backup", "--device", "d200"]: self = .backup(.d200)
        default: self = .invalid
        }
    }

    static let usage = """
        사용법:
          coladeck backup [--device mk2|d200]
          coladeck help
        """

    static let details = usage + """


        마지막으로 저장된 배치와 설정을 이 Mac에 백업하고, 앱에서 지정한 백업 폴더로 보냅니다.
        --device를 생략하면 저장된 배치와 백업 폴더가 있는 모든 프로필을 백업합니다.
        mk2는 프로필 1, d200은 프로필 2의 고정 식별자입니다. 연결한 기기와 관계없습니다.
        앱에서 바꾼 프로필 이름은 출력하지 않습니다.

        - 로그인한 사용자가 Mac의 잠금을 해제한 상태에서만 실행됩니다. root로는 실행할 수 없습니다.
        - 암호화 백업은 앱에서 암호를 키체인에 저장한 경우에만 가능합니다. 암호는 인수로 받지 않습니다.
        - ColaDeck 앱을 종료할 필요가 없습니다. 앱에서 저장하지 않은 편집은 포함되지 않습니다.

        종료 코드: 0 성공, 1 실패 또는 백업할 프로필 없음, 64 잘못된 사용법
        """

    // MARK: - Running

    /// Never returns to the app launch, and never creates `NSApplication`.
    @MainActor
    func start() -> Never {
        // A closed pipe must not end the process in the middle of a backup.
        signal(SIGPIPE, SIG_IGN)
        if case .backup = self { Self.leaveLink() }
        Task { @MainActor in
            exit(await BackupCommandRunner(environment: .live()).run(self))
        }
        dispatchMain()
    }

    /// Through a link outside the app, the main bundle and with it the domain of `UserDefaults.standard`
    /// would not be ColaDeck's. Continues in the same process from the real path instead.
    /// Returns if already there. After a failure, `Environment.isApp` stops the command.
    private static func leaveLink() {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size) + 1)
        size = UInt32(path.count)
        guard _NSGetExecutablePath(&path, &size) == 0, let resolved = realpath(path, nil) else { return }
        defer { free(resolved) }
        guard strcmp(path, resolved) != 0 else { return }
        var arguments: [UnsafeMutablePointer<CChar>?] = ([name] + CommandLine.arguments.dropFirst()).map { strdup($0) }
        arguments.append(nil)
        execv(resolved, arguments)
        arguments.forEach { free($0) }
    }
}

/// Fixed texts only. Never a path, a setting's contents, an argument or a system error.
enum BackupCommandProblem: Error {
    case notApp, root, locked, busy, storage, restore, settings, noRemember, board, changed, keychain, timeout

    var text: String {
        switch self {
        case .notApp: "설치된 ColaDeck 앱을 확인할 수 없습니다. 앱을 다시 설치하세요."
        case .root: "root 권한으로 실행할 수 없습니다. 로그인한 사용자로 실행하세요."
        case .locked: "로그인한 사용자가 Mac의 잠금을 해제한 상태에서만 실행할 수 있습니다."
        case .busy: "다른 coladeck 백업이 실행 중입니다. 끝난 뒤 다시 시도하세요."
        case .storage: "ColaDeck 저장 위치에 접근할 수 없습니다."
        case .restore: "끝나지 않은 복원이 있습니다. ColaDeck 앱을 열어 완료하세요."
        case .settings: "설정이 손상되었습니다. ColaDeck 앱에서 설정을 확인하세요."
        case .noRemember: "암호화 백업에 쓸 저장된 암호가 없습니다. ColaDeck 앱의 백업 설정에서 암호를 키체인에 저장하세요."
        case .board: "저장된 배치를 사용할 수 없습니다. ColaDeck 앱을 열어 배치를 확인하세요."
        case .changed: "진행 중에 배치나 설정이 바뀌었습니다. 다시 시도하세요."
        case .keychain: "키체인에서 백업 암호를 사용할 수 없습니다. ColaDeck 앱에서 확인하세요."
        case .timeout: "지정 폴더가 응답하지 않습니다."
        }
    }

    static func text(for error: any Error) -> String {
        switch error {
        case let error as Self: error.text
        case let error as BackupProblem: error.localizedDescription
        case let error as BackupArchiveError: error.localizedDescription
        default: "저장 공간과 접근 권한을 확인하세요."
        }
    }
}

@MainActor
struct BackupCommandRunner {
    /// Everything outside this process. Tests replace all of it.
    struct Environment {
        var root: URL
        var defaults: UserDefaults
        var isApp: () -> Bool
        var isOrdinaryUser: () -> Bool
        var session: () -> ConsoleSession
        var archive: (DeckGrid, URL) -> BackupArchive
        /// False if macOS could still ask for something while reading the keychain.
        var silenceKeychain: () -> Bool
        var flush: @Sendable (BackupArchive, UUID, BackupPolicy, String?) async throws -> Void = {
            try await $0.flushManual(id: $1, policy: $2, password: $3)
        }
        /// A file provider may never answer, but the command must end.
        var timeout = Duration.seconds(120)
        var output: (String) -> Void
        var failure: (String) -> Void

        @MainActor
        static func live() -> Self {
            Self(root: URL.applicationSupportDirectory.appending(path: "ColaDeck"),
                 defaults: .standard,
                 isApp: { Bundle.main.bundleIdentifier == DeckGuard.appID },
                 isOrdinaryUser: { getuid() != 0 && geteuid() == getuid() },
                 session: ConsoleSession.current,
                 archive: { BackupArchive(root: $1, grid: $0) },
                 // Deprecated, but the only switch that also covers unlocking a login keychain.
                 silenceKeychain: { SecKeychainSetUserInteractionAllowed(false) == errSecSuccess },
                 output: { try? FileHandle.standardOutput.write(contentsOf: Data(($0 + "\n").utf8)) },
                 failure: { try? FileHandle.standardError.write(contentsOf: Data(($0 + "\n").utf8)) })
        }
    }

    private struct Snapshot: Equatable {
        let options: BackupOptions
        let payload: BackupPayload
    }

    private enum Inspection {
        case skip(String)
        case ready(Snapshot)
    }

    static let success: Int32 = 0
    static let failed: Int32 = 1
    static let badUsage: Int32 = 64

    /// Not the app folder itself: `BoardStore` locks that one for every MK.2 save, so holding it
    /// during a slow delivery would make the running app refuse edits.
    static let lockName = ".backup-command"

    let environment: Environment

    func run(_ command: BackupCommand) async -> Int32 {
        switch command {
        case .help:
            environment.output(BackupCommand.details)
            return Self.success
        case .invalid:
            // Don't repeat the arguments. Someone may have tried to pass a password.
            environment.failure("지원하지 않는 명령이나 옵션입니다.\n" + BackupCommand.usage)
            return Self.badUsage
        case .backup(let device):
            do {
                return try await backUp(device.map { [$0] } ?? DeckGrid.allCases)
            } catch {
                environment.failure("백업하지 못함 · " + BackupCommandProblem.text(for: error))
                return Self.failed
            }
        }
    }

    private func backUp(_ grids: [DeckGrid]) async throws -> Int32 {
        guard environment.isOrdinaryUser() else { throw BackupCommandProblem.root }
        guard environment.isApp() else { throw BackupCommandProblem.notApp }
        try requireSession()

        // Reading only. Nothing is created unless at least one device can be backed up.
        var ready: [DeckGrid] = [], succeeded = true
        for grid in grids {
            do {
                switch try inspect(grid) {
                case .skip(let reason): environment.output("\(label(grid)): 건너뜀 · \(reason)")
                case .ready: ready.append(grid)
                }
            } catch {
                report(grid, "백업하지 않음", error)
                succeeded = false
            }
        }
        guard !ready.isEmpty else {
            if succeeded { environment.failure("백업할 수 있는 프로필이 없습니다.") }
            return Self.failed
        }

        let lock = try lockCommand()
        defer { withExtendedLifetime(lock) {} }
        for grid in ready {
            let done = await backUp(grid)
            succeeded = succeeded && done
        }
        return succeeded ? Self.success : Self.failed
    }

    private func requireSession() throws {
        guard environment.session() == .unlocked else { throw BackupCommandProblem.locked }
    }

    /// Released when the process ends, however it ends. The empty folder stays.
    private func lockCommand() throws -> BackupDirectory {
        let folder: BackupDirectory
        do {
            folder = try BackupDirectory(environment.root).child(Self.lockName, create: true)
        } catch {
            throw BackupCommandProblem.storage
        }
        do { try folder.lock() } catch { throw BackupCommandProblem.busy }
        return folder
    }

    private func folder(of grid: DeckGrid) -> URL {
        grid == .mk2 ? environment.root : environment.root.appending(path: "D200", directoryHint: .isDirectory)
    }

    /// Unlike the app, never falls back to default values for damaged settings.
    private func options(for grid: DeckGrid) throws -> BackupOptions? {
        guard let stored = environment.defaults.object(forKey: grid.backupKey(BackupOptions.key)) else { return nil }
        guard let data = stored as? Data, let options = try? JSONDecoder().decode(BackupOptions.self, from: data),
              options.valid else { throw BackupCommandProblem.settings }
        return options
    }

    private func inspect(_ grid: DeckGrid) throws -> Inspection {
        guard let options = try options(for: grid), options.folder != nil else {
            return .skip("백업 폴더가 지정되지 않았습니다.")
        }
        let saved: Board?
        do {
            saved = try BoardStore(url: folder(of: grid).appending(path: "board.json"), grid: grid).savedBoard()
        } catch {
            throw BackupCommandProblem.board
        }
        guard let board = saved else { return .skip("저장된 배치가 없습니다.") }

        let defaults = environment.defaults
        // Both devices share settings, so an interrupted restore of either one matters.
        guard !DeckGrid.allCases.contains(where: { BackupTransaction.pending(defaults, grid: $0) }) else {
            throw BackupCommandProblem.restore
        }
        guard BackupPreferenceRepair.damagedGroups(in: defaults, grid: grid).isEmpty else {
            throw BackupCommandProblem.settings
        }
        guard !options.encrypted || options.remember else { throw BackupCommandProblem.noRemember }
        return .ready(Snapshot(options: options,
                               payload: BackupPayload(board: board, settings: BackupGeneral(defaults, grid: grid))))
    }

    /// Reports its own outcome. A local copy whose delivery fails stays queued for the app.
    private func backUp(_ grid: DeckGrid) async -> Bool {
        let archive = environment.archive(grid, folder(of: grid).appending(path: "Backups", directoryHint: .isDirectory))
        let snapshot: Snapshot, password: String?, entry: BackupEntry
        do {
            try requireSession()
            guard case .ready(let current) = try inspect(grid) else { throw BackupCommandProblem.changed }
            snapshot = current
            password = try await snapshot.options.encrypted ? loadPassword(archive) : nil
            // Board and settings live in two stores. Unchanged on a second look, they belong together.
            guard case .ready(let again) = try inspect(grid), again == snapshot else {
                throw BackupCommandProblem.changed
            }
            try requireSession()
            entry = try await archive.save(snapshot.payload, kind: .manual, policy: snapshot.options.policy, commandOnly: true)
        } catch {
            report(grid, "이 Mac에 백업하지 못함", error)
            return false
        }
        do {
            try requireSession()
            guard try options(for: grid) == snapshot.options else { throw BackupCommandProblem.changed }
            let flush = environment.flush, id = entry.id, policy = snapshot.options.policy
            try await Self.bounded(environment.timeout) { try await flush(archive, id, policy, password) }
        } catch {
            report(grid, "이 Mac에 백업함, 지정 폴더 전송은 확인하지 못함", error)
            return false
        }
        environment.output("\(label(grid)): 이 Mac에 백업함, 지정 폴더 전송 확인됨")
        return true
    }

    private func loadPassword(_ archive: BackupArchive) async throws -> String {
        guard environment.silenceKeychain(), let password = try? await archive.loadPassword(), !password.isEmpty else {
            throw BackupCommandProblem.keychain
        }
        return password
    }

    /// Output often ends up in logs, so this never contains a name chosen by the user.
    private func label(_ grid: DeckGrid) -> String { "\(grid.backupSlotName) (\(grid.rawValue))" }

    private func report(_ grid: DeckGrid, _ outcome: String, _ error: any Error) {
        environment.failure("\(label(grid)): \(outcome) · \(BackupCommandProblem.text(for: error))")
    }

    /// Stops waiting at the limit. The work itself may be stuck in the file system and cannot be cancelled.
    nonisolated private static func bounded(_ limit: Duration,
                                            _ work: @escaping @Sendable () async throws -> Void) async throws {
        let results = AsyncThrowingStream<Bool, any Error> { continuation in
            let timer = Task {
                try await Task.sleep(for: limit)
                continuation.finish(throwing: BackupCommandProblem.timeout)
            }
            Task {
                do {
                    try await work()
                    continuation.yield(true)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                timer.cancel()
            }
        }
        for try await _ in results { return }
        throw CancellationError()
    }
}
