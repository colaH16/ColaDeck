import DeckCore
import Foundation

struct RestoreDestination: Equatable, Sendable {
    let id: UUID
    let generation: UInt64
    let address: String
}

struct RestoreHomeChoice: Equatable, Sendable {
    var destination: RestoreDestination?
    var sources = Set<UUID>()

    func mapping(for board: Board) throws -> [UUID: UUID] {
        guard !sources.isEmpty else { return [:] }
        guard let destination, sources.isSubset(of: Set(board.restoreHomeSources.keys)) else { throw BackupProblem.changed }
        return Dictionary(uniqueKeysWithValues: sources.map { ($0, destination.id) })
    }
}

struct RestoreOptions: Equatable {
    enum Scope: String, CaseIterable {
        case none = "설정만"
        case selected = "페이지 추가"
        case full = "전체 교체"
    }
    var scope = Scope.selected
    var pages = Set<UUID>()
    var groups = Set<BackupGeneral.Group>()
    var claimPersonal = false
    var home = RestoreHomeChoice()

    static func defaults(for board: Board, target: DeckGrid) -> Self {
        Self(pages: Set(board.pages), groups: Set(BackupGeneral.Group.compatible(from: board.grid, to: target)))
    }

    var display = false
    var dynamic = false
    var execution = false
    var selection: Set<UUID>? {
        switch scope {
        case .none: []
        case .selected: pages
        case .full: nil
        }
    }
}

/// A preview owns the approved bytes' decoded values. Never regenerate page IDs during apply.
struct RestorePreview {
    let url: URL
    let file: BackupRead
    let before: BackupPayload
    let after: BackupPayload
    let plan: BoardRestore?
    let repair: BoardRepair?

    var personal = false
    var mappedDestination: RestoreDestination?
    /// Only the added pages, folders and multi-actions can have new issues.
    var appending = false
    /// The local targets that could not be verified when the user compared. Checked again before applying.
    var targets: [RestoreTargetResult] = []

    /// Never looks up paths from a file that the user has not vouched for.
    func checkTargets() -> [RestoreTargetResult] {
        guard file.trusted || personal, before.board != after.board else { return [] }
        return BackupTargetCheck.results(in: after.board, addedTo: appending ? before.board : nil)
    }

    var keyResults: [RestoreKeyResult] { RestoreKeyResult.list(plan?.issues ?? [], in: after.board) }
    var outcomeSummary: String { RestoreOutcome.summary(targets: targets, keys: keyResults) }

    var planWarnings: [String] { plan?.generalWarnings ?? [] }

    var summary: String { repair?.summary ?? plan?.summary ?? "" }
    var confirmationDetails: String {
        var lines = BackupGeneral.Group.compatible(from: file.payload.board.grid, to: before.board.grid)
            .filter { before.settings.label($0) != after.settings.label($0) }
            .map { "\($0.rawValue) · \(before.settings.label($0)) → \(after.settings.label($0))" }
        if before.settings.label(.startup) != after.settings.label(.startup) {
            lines.append("시작 시 서비스 연결은 다음 앱 실행 때 이 Mac의 저장된 로그인을 사용합니다.")
        }
        if let mappedDestination { lines.append("HA 연결 · " + mappedDestination.address) }
        return lines.isEmpty ? "" : "\n" + lines.joined(separator: "\n")
    }

    var different: Bool { repair?.board != nil || before != after }

    static func normal(url: URL, file: BackupRead, before: BackupPayload, choice: RestoreOptions) throws -> Self {
        try file.payload.validate()
        let personal = file.passwordAuthenticated || choice.claimPersonal
        let mapping = (personal || file.trusted) && choice.scope != .none && choice.selection?.isEmpty != true
            ? try choice.home.mapping(for: file.payload.board) : [:]
        let result = try BoardRestore.plan(current: before.board, backup: file.payload.board,
            pages: choice.selection, trusted: file.trusted, allowDisplay: choice.display,
            allowDynamic: choice.dynamic, allowExecution: choice.execution,
            allowPersonalActions: personal, homeMapping: mapping)
        let supported = BackupGeneral.Group.compatible(from: file.payload.board.grid, to: before.board.grid)
        let settings = before.settings.replacing(choice.groups.intersection(supported), from: file.payload.settings)
        return Self(url: url, file: file, before: before,
                    after: BackupPayload(board: result.board, settings: settings), plan: result, repair: nil,
                    personal: personal, mappedDestination: mapping.isEmpty ? nil : choice.home.destination,
                    appending: choice.scope == .selected)
    }

    static func damaged(url: URL, file: BackupRead, before: BackupPayload, store: BoardStore,
                        source: BoardRepair.Source?, full: Bool) throws -> Self {
        let repair = try store.planRepair(from: file.payload.board, trusted: file.trusted, source: source, full: full)
        let next = BackupPayload(board: repair.board ?? before.board, settings: before.settings)
        return Self(url: url, file: file, before: before, after: next, plan: nil, repair: repair)
    }
}

extension BackupCoordinator {
    func read(_ url: URL, password supplied: String) async throws -> BackupRead {
        guard session() == .unlocked else { throw BackupProblem.locked }
        // Local copies don't need the keychain; ask only after detecting an encrypted envelope.
        let read: BackupRead
        // A local automatic snapshot can reference artwork in its source catalog.
        // Choose the archive by our own two roots, never by a path from the document.
        let source: BackupArchive
        if let peer, url.deletingLastPathComponent().standardizedFileURL.path == peer.archive.root.standardizedFileURL.path {
            source = peer.archive
        } else {
            source = archive
        }
        do { read = try await source.read(url, password: nil) }
        catch BackupArchiveError.password {
            guard let value = try await password(supplied) else { throw BackupProblem.password }
            read = try await source.read(url, password: value)
            guard read.passwordAuthenticated else { throw BackupProblem.changed }
        }
        guard let peer, read.payload.board.grid != grid,
              await peer.archive.recognizes(id: read.id, digest: read.digest, source: read.payload.board.grid)
        else { return read }
        return BackupRead(payload: read.payload, id: read.id, trusted: true, digest: read.digest, date: read.date,
                          passwordAuthenticated: read.passwordAuthenticated)
    }

    /// `since` is the lock epoch in which the preview and the password were obtained. A lock in between, however
    /// short, makes both unusable.
    func apply(_ preview: RestorePreview, to model: EditorModel, password: String, since: UUID? = nil) async throws {
        try beginRestore()
        defer { endRestore() }
        let epoch = since ?? lockEpoch
        func check() throws {
            guard epoch == lockEpoch else { throw BackupProblem.locked }
            guard !Task.isCancelled, session() == .unlocked else { throw BackupProblem.locked }
            guard available() else { throw BackupProblem.busy }
            if let target = preview.mappedDestination, home?.restoreDestination != target { throw BackupProblem.changed }
            guard model.grid == grid, preview.before.board.grid == grid, preview.after.board.grid == grid,
                  model.canAcceptBackup, model.layout == preview.before.board,
                  (model.diagnostic != nil) == (preview.repair != nil) else { throw BackupProblem.changed }
        }
        try check()
        guard preview.different else { throw BackupProblem.noChange }
        await finishWrites()
        try check()
        if preview.repair == nil {
            guard BackupPreferenceRepair.damagedGroups(in: defaults, grid: grid).isEmpty else { throw BackupProblem.settings }
            guard BackupGeneral(defaults, grid: grid) == preview.before.settings,
                  try model.store.load() == preview.before.board else { throw BackupProblem.changed }
            do {
                try await archive.save(preview.before, kind: .protection, policy: options.policy,
                                       protecting: preview.file.id)
            }
            catch { throw BackupProblem.protection }
        }
        let targets = await Task.detached(priority: .userInitiated) { preview.checkTargets() }.value
        guard targets == preview.targets else { throw BackupProblem.changed }
        guard preview.repair != nil || BackupPreferenceRepair.damagedGroups(in: defaults, grid: grid).isEmpty else {
            throw BackupProblem.settings
        }
        guard try await read(preview.url, password: password) == preview.file,
              BackupGeneral(defaults, grid: grid) == preview.before.settings else { throw BackupProblem.changed }
        try check()
        if let repair = preview.repair {
            guard repair.board != nil else { throw BackupProblem.source }
            try model.repairBoard(repair, check: check)
            // Settle a pending journal now. At the next launch it could undo newer settings.
            // A started coordinator already did so through `onRecovered`; then this is a no-op.
            settleSettings(for: model)
        } else {
            installing = true
            defer { installing = false }
            try BackupTransaction.commit(defaults: defaults, before: preview.before, after: preview.after,
                                         source: preview.file.payload.board.grid) {
                try check()
                try model.restoreBoard(preview.after.board, replacing: preview.before.board)
            }
            didRestore(preview.before.settings, preview.after.settings)
        }
        issues.follow(model)
        issues.record(targets: preview.targets, keys: preview.keyResults)
        let result = !preview.changesBoard ? "선택한 설정을 이 Mac에 복원했습니다."
            : preview.repair == nil ? "‘\(profileLabel)’ 프로필에 선택한 항목을 복원했습니다."
            : "손상된 원본을 보관하고 ‘\(profileLabel)’ 프로필의 복구한 배치를 확인했습니다."
        message = result + (preview.outcomeSummary.isEmpty ? "" : " " + preview.outcomeSummary)
        endRestore()
        capture(model.layout, force: true)
    }

    func fixSetting(_ plan: BackupPreferenceRepair, file: BackupRead, url: URL,
                    password: String, model: EditorModel, since: UUID? = nil) async throws {
        try beginRestore()
        defer { endRestore() }
        let epoch = since ?? lockEpoch
        func check() throws {
            guard !Task.isCancelled, session() == .unlocked, epoch == lockEpoch else { throw BackupProblem.locked }
            guard model.grid == grid, available(), !model.isProtected, model.canAcceptBackup else { throw BackupProblem.busy }
        }
        try check()
        await finishWrites()
        guard try await read(url, password: password) == file,
              !DeckGrid.allCases.contains(where: { BackupTransaction.pending(defaults, grid: $0) }),
              try BackupPreferenceRepair.plans(defaults: defaults, from: file.payload.settings,
                                               sourceGrid: file.payload.board.grid, target: grid).contains(plan)
        else { throw BackupProblem.changed }
        try plan.apply(defaults: defaults, folder: archive.root.appending(path: "DamagedSettings"), check: check)
        didRestore(plan.before, plan.after)
        message = "손상된 설정 원본을 보관하고 선택한 항목을 복구했습니다."
        endRestore()
        capture(model.layout, force: true)
    }
}
