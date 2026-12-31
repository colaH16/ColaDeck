import AppKit
import Combine
import DeckCore

struct BackupOptions: Codable, Equatable {
    static let key = "ColaDeck.backups.v1"
    var automatic = true
    var count = 50
    var days = 30
    var folder: URL?
    var externalCount = 50
    var externalDays = 30
    var interval = 5
    var encrypted = true
    var remember = false
    var valid: Bool {
        [count, externalCount].allSatisfy { (1...500).contains($0) }
            && [days, externalDays].allSatisfy { (0...365).contains($0) }
            && (1...120).contains(interval)
            && (folder.map { $0.isFileURL && ($0.host ?? "").isEmpty && $0.path.hasPrefix("/") } ?? true)
    }
    var policy: BackupPolicy {
        BackupPolicy(localCount: count, localDays: days, folder: folder, folderCount: externalCount,
                     folderDays: externalDays, encrypted: encrypted)
    }

    static func read(_ defaults: UserDefaults, grid: DeckGrid = .mk2) -> Self {
        guard let data = defaults.data(forKey: grid.backupKey(key)),
              let saved = try? JSONDecoder().decode(Self.self, from: data), saved.valid else { return Self() }
        return saved
    }
}

struct BackupWarningClock {
    private var next: TimeInterval?
    mutating func shouldShow(failed: Bool, unlocked: Bool, now: TimeInterval) -> Bool {
        guard failed, unlocked else { next = nil; return false }
        guard now >= (next ?? now) else { return false }
        next = now + 30 * 60
        return true
    }
}

/// One serialized stream of *successful saves*. No debounce of individual keys.
@MainActor
final class BackupCoordinator: ObservableObject {
    let archive: BackupArchive
    let grid: DeckGrid
    weak var peer: BackupCoordinator?
    weak var home: HomeAssistant?
    let defaults: UserDefaults
    let session: () -> ConsoleSession
    let issues: RestoreIssueTracker
    var available: () -> Bool = { true }
    /// For display only. Storage always uses `grid`.
    var profileName: @MainActor (DeckGrid) -> String = { ProfilePreferences.standard.name($0) }
    var didRestore: (BackupGeneral, BackupGeneral) -> Void = { _,_ in }
    @Published private(set) var options: BackupOptions
    @Published private(set) var status: BackupStatus?
    // Keep failures across launches even when automatic backups are disabled.
    private static let localErrorKey = "ColaDeck.backup.localFailure"
    private static let folderErrorKey = "ColaDeck.backup.folderFailures"
    private static let pendingManual = "ColaDeck.backup.pendingManual"
    private var retryManual: Bool {
        get { defaults.bool(forKey: grid.backupKey(Self.pendingManual)) }
        set { defaults.set(newValue, forKey: grid.backupKey(Self.pendingManual)) }
    }
    private static let manualError = "수동 백업을 저장하지 못했습니다."
    @Published private(set) var localFailure: String? {
        didSet {
            if localFailure != oldValue { defaults.set(localFailure, forKey: grid.backupKey(Self.localErrorKey)) }
        }
    }
    @Published private(set) var exportFailure: String?
    @Published private(set) var exporting = Set<URL>()
    private func reportExport(_ failure: String?, for folder: URL) {
        if folder == options.folder { exportFailure = failure }
        var failures = defaults.dictionary(forKey: grid.backupKey(Self.folderErrorKey)) as? [String: String] ?? [:]
        failures[folder.path(percentEncoded: false)] = failure
        defaults.set(failures, forKey: grid.backupKey(Self.folderErrorKey))
    }
    @Published private(set) var working = false
    @Published private(set) var restoring = false
    @Published var message: String?
    private var clock = BackupWarningClock()
    private var timer: Task<Void, Never>?
    private var changes: AnyCancellable?
    private var tail: Task<Void, Never>?
    private var writes = 0
    private var last: BackupPayload?
    private var secret: String?
    private var lastAttempt: Date?
    private var paused = false
    var installing = false
    var warningsEnabled = false
    private(set) var lockEpoch = UUID()
    private var overlay: BackupOverlay?
    private weak var model: EditorModel?
    deinit { timer?.cancel() }
    var writing: Bool { writes > 0 }
    var failed: Bool { localFailure != nil || exportFailure != nil }

    init(archive: BackupArchive, grid: DeckGrid = .mk2, defaults: UserDefaults = .standard,
         session: @escaping () -> ConsoleSession = ConsoleSession.current) {
        self.archive = archive
        self.grid = grid
        self.defaults = defaults
        self.session = session
        issues = RestoreIssueTracker(defaults: defaults, grid: grid)
        let saved = BackupOptions.read(defaults, grid: grid)
        options = saved
        localFailure = defaults.string(forKey: grid.backupKey(Self.localErrorKey))
        if let folder = saved.folder {
            exportFailure = defaults.dictionary(forKey: grid.backupKey(Self.folderErrorKey))?[folder.path(percentEncoded: false)] as? String
        }
    }

    func start(_ model: EditorModel) {
        guard model.grid == grid, archive.grid == grid else {
            localFailure = BackupProblem.changed.localizedDescription
            paused = true
            return
        }
        self.model = model
        resumeSettings(for: model)
        issues.follow(model)
        model.onStored = { [weak self] in self?.capture($0) }
        model.onRecovered = { [weak self, weak model] in
            guard let self, let model else { return }
            settleSettings(for: model)
        }
        changes = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.preferencesChanged() }
            }
        if !model.isProtected && options.automatic { capture(model.layout, initial: true) }
        timer = Task { [weak self] in
            await self?.refresh()
            while !Task.isCancelled, self != nil {
                self?.tick()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    /// Finishes an interrupted restore. A protected board postpones this until it is usable again;
    /// settings changed in the meantime are kept.
    func resumeSettings(for model: EditorModel) {
        guard !model.isProtected else { return BackupTransaction.postpone(defaults, grid: grid) }
        do { try BackupTransaction.resume(defaults, board: model.layout) }
        catch { localFailure = BackupProblem.settings.localizedDescription; paused = true }
    }

    /// Like `resumeSettings`, but after launch, when changed preferences are already in use.
    /// Settling again changes nothing, so each change is reported once.
    func settleSettings(for model: EditorModel) {
        let before = BackupGeneral(defaults, grid: grid)
        resumeSettings(for: model)
        let after = BackupGeneral(defaults, grid: grid)
        if after != before { didRestore(before, after) }
    }

    func preferencesChanged() {
        guard let model, !model.isProtected, options.automatic, last != nil,
              last?.settings != BackupGeneral(defaults, grid: grid) else { return }
        capture(model.layout)
    }

    func capture(_ board: Board, initial: Bool = false, force: Bool = false) {
        guard board.grid == grid, archive.grid == grid, options.automatic, !paused, !installing else { return }
        guard BackupPreferenceRepair.damagedGroups(in: defaults, grid: grid).isEmpty else {
            localFailure = "손상된 설정이 있습니다. 백업에서 복구할 항목을 확인하세요."
            return
        }
        let payload = BackupPayload(board: board, settings: BackupGeneral(defaults, grid: grid))
        guard force || payload != last else { return }
        last = payload
        let prior = tail, policy = options.policy
        writes += 1
        tail = Task { [weak self] in
            await prior?.value
            guard let self else { return }
            defer { writes -= 1 }
            do {
                if initial, localFailure == nil, let newest = try await archive.status(policy: policy).entries.first(where: { $0.kind != .protection }),
                   let saved = try? await archive.read(newest.url, password: nil),
                   saved.trusted, saved.payload == payload {
                    await refresh()
                    return
                }
                try await archive.save(payload, kind: .automatic, policy: policy)
                if !retryManual { localFailure = nil }
            } catch {
                localFailure = "이 Mac에 백업하지 못했습니다. 저장 공간과 접근 권한을 확인하세요."
            }
            await refresh()
            notify()
        }
    }

    func finishWrites() async { await tail?.value }

    /// Only drain local snapshots on quit. A slow disk must never hold the menu bar app open forever.
    func prepareToQuit(timeout: Duration = .seconds(5)) async {
        timer?.cancel()
        changes?.cancel()
        let deadline = ContinuousClock.now + timeout
        while writing && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        if writing {
            localFailure = "종료 전 백업 완료를 확인하지 못했습니다. 마지막 저장 시각을 확인하세요."
            notify()
        }
    }

    func refresh() async {
        let policy = options.policy
        do {
            let result = try await archive.status(policy: policy)
            if options.policy == policy { status = result }
        } catch {
            localFailure = "백업 목록을 읽을 수 없습니다. 저장 위치를 확인하세요."
        }
    }

    private func tick() {
        if failed { notify() }
        guard !working, !restoring, !paused else { return }
        let now = Date()
        guard lastAttempt.map({ now.timeIntervalSince($0) >= 60 }) ?? true else { return }
        if options.automatic, localFailure != nil, !retryManual, let model, !model.isProtected, !writing {
            lastAttempt = now
            capture(model.layout, force: true)
        }
        if let first = status?.pendingSince, now.timeIntervalSince(first) + 10 >= Double(options.interval * 60) {
            // Keep warning delivery alive while a cloud provider is stalled.
            Task { [weak self] in await self?.sendPending() }
        }
    }

    /// Sending previously queued files never creates a new manual snapshot.
    private func sendPending() async {
        guard !working, !restoring, !paused else { return }
        await export()
    }

    func locked() {
        lockEpoch = UUID()
        model?.cancelHistory()
        secret = nil
        overlay?.hide()
        _ = clock.shouldShow(failed: failed, unlocked: false, now: 0)
    }

    func notify() {
        guard warningsEnabled else { return }
        let unlocked = session() == .unlocked
        if !failed || !unlocked { overlay?.hide() }
        guard clock.shouldShow(failed: failed, unlocked: unlocked, now: ProcessInfo.processInfo.systemUptime) else { return }
        if overlay == nil { overlay = BackupOverlay() }
        overlay?.show(local: localFailure != nil, profile: profileLabel, grid: grid)
    }

    func password(_ supplied: String = "") async throws -> String? {
        guard session() == .unlocked else { throw BackupProblem.locked }
        guard archive.grid == grid else { throw BackupProblem.changed }
        if !supplied.isEmpty { return supplied }
        if let secret { return secret }
        guard options.remember else { return nil }
        let value = try await archive.loadPassword()
        guard session() == .unlocked else { throw BackupProblem.locked }
        return value
    }

    func configure(_ new: BackupOptions, password: String) async throws {
        guard archive.grid == grid, new.valid, !defaults.objectIsForced(forKey: grid.backupKey(BackupOptions.key)) else { throw BackupProblem.settings }
        guard session() == .unlocked, !working, !restoring else { throw BackupProblem.busy }
        message = nil
        working = true
        defer { working = false }
        let previous = options
        let epoch = lockEpoch
        if previous.policy != new.policy { await archive.policyWillChange() }
        if new.folder != nil && new.encrypted && !new.remember && password.isEmpty
            && (secret == nil || previous.folder != new.folder || previous.remember) {
            throw BackupProblem.password
        }
        if new.remember {
            if !password.isEmpty { try await archive.storePassword(password) }
            else {
                guard previous.remember else { throw BackupProblem.password }
                if new.encrypted && new.folder != nil { _ = try await archive.loadPassword() }
            }
        } else if previous.remember { try await archive.deletePassword() }
        guard session() == .unlocked, epoch == lockEpoch else { throw BackupProblem.locked }
        if !password.isEmpty { secret = password }
        else if new.folder != previous.folder || previous.remember != new.remember { secret = nil }
        if !new.encrypted || new.remember { secret = nil }
        defaults.set(try JSONEncoder().encode(new), forKey: grid.backupKey(BackupOptions.key))
        guard BackupOptions.read(defaults, grid: grid) == new else { throw BackupProblem.settings }
        options = new
        if previous.folder != new.folder {
            status = nil
            exportFailure = new.folder.flatMap {
                defaults.dictionary(forKey: grid.backupKey(Self.folderErrorKey))?[$0.path(percentEncoded: false)] as? String
            }
            lastAttempt = nil
        }
        if new.automatic, let model, !model.isProtected, !previous.automatic || previous.folder != new.folder {
            capture(model.layout, force: true)
        }
        await finishWrites()
        await refresh()
        if new.automatic && (status?.pending ?? 0) > 0 {
            Task { [weak self] in await self?.sendPending() }
        }
        message = "백업 설정을 적용했습니다."
    }

    func manual(_ model: EditorModel) async throws {
        // An earlier success must not stand next to a new failure.
        message = nil
        guard model.grid == grid, !working, !restoring, !model.isProtected, !paused, session() == .unlocked else { throw BackupProblem.busy }
        working = true
        defer { working = false }
        guard BackupPreferenceRepair.damagedGroups(in: defaults, grid: grid).isEmpty else { throw BackupProblem.settings }
        let saved = BackupPayload(board: model.layout, settings: BackupGeneral(defaults, grid: grid))
        await finishWrites()
        guard saved.board == model.layout, saved.settings == BackupGeneral(defaults, grid: grid),
              !model.isProtected, session() == .unlocked else { throw BackupProblem.changed }
        do {
            writes += 1
            defer { writes -= 1 }
            try await archive.save(saved, kind: .manual, policy: options.policy)
            retryManual = false
            localFailure = nil
            message = "‘\(profileLabel)’ 프로필의 저장된 배치를 이 Mac에 백업했습니다."
        } catch {
            retryManual = true
            localFailure = Self.manualError
            notify()
            throw error
        }
        await refresh()
        Task { [weak self] in await self?.sendPending() }
    }

    func retry(password: String = "") async {
        guard !working, !restoring else { return }
        if let model, retryManual || (localFailure != nil && !options.automatic) {
            do { try await manual(model) }
            catch { message = error.localizedDescription }
            return
        }
        if localFailure != nil, let model, !model.isProtected { capture(model.layout, force: true) }
        await finishWrites()
        await refresh()
        guard !working, !restoring else { return }
        await export(password)
    }

    private func export(_ supplied: String = "") async {
        let policy = options.policy, epoch = lockEpoch
        guard let folder = policy.folder, let status, status.pending > 0,
              exporting.insert(folder).inserted else { return }
        defer { exporting.remove(folder); notify() }
        lastAttempt = Date()
        do {
            var key: String?
            if status.requiresPassword {
                guard session() == .unlocked else { return }
                key = try await password(supplied)
                if key == nil { throw BackupProblem.password }
            }
            guard options.policy == policy, !working, !restoring else { return }
            let monitor = Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { return }
                reportExport("지정 폴더가 응답하지 않습니다. 이 Mac의 백업은 계속됩니다.", for: folder)
                notify()
            }
            defer { monitor.cancel() }
            try await archive.flush(policy: policy, password: key)
            if !supplied.isEmpty, session() == .unlocked, epoch == lockEpoch,
               policy == options.policy, !options.remember, secret == nil { secret = supplied }
            reportExport(nil, for: folder)
        } catch {
            reportExport(error is BackupProblem || error is BackupArchiveError
                ? error.localizedDescription : BackupProblem.noFolder.localizedDescription, for: folder)
        }
        await refresh()
    }

    func beginRestore() throws {
        guard archive.grid == grid, !paused else { throw BackupProblem.settings }
        guard !restoring, !working, peer?.restoring != true else { throw BackupProblem.busy }
        message = nil
        restoring = true
    }

    func endRestore() { restoring = false }
}
