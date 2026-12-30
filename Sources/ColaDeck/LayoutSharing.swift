import AppKit
import DeckCore
import Foundation

/// A preview holds the exact bytes to save or compare. The address is a label only, never a login.
struct LayoutSharePreview: Sendable {
    static let suffix = "coladeckshare"
    let bytes: Data
    let layout: SharedLayout
    let lines: [String]
    let serverNumbers: [UUID: Int]
    let sources: [UUID: Set<String>]

    init(_ data: Data, target: DeckGrid? = nil) throws {
        guard data.count <= BackupDocument.limit else { throw BackupProblem.invalid }
        let decoded = try SharedLayout.decode(data)
        if let address = decoded.address {
            guard HACredentials.profileSecurityURL(address: address, allowLocalHTTP: true) != nil else {
                throw BackupProblem.invalid
            }
        }
        bytes = data
        layout = decoded
        (lines, serverNumbers) = decoded.details(for: target ?? decoded.board.grid)
        sources = decoded.board.restoreHomeSources
    }

    @MainActor static func export(_ board: Board, destination: RestoreDestination?) async throws -> Self {
        if let destination, board.restoreHomeSources[destination.id] == nil { throw BackupProblem.changed }
        let candidates = Set((board.pages + board.folderIDs).flatMap { board.slots($0).compactMap { $0?.tile.symbol } })
        let symbols = candidates.filter { !$0.isEmpty && NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }
        return try await Task.detached(priority: .userInitiated) {
            try Self(SharedLayout.encode(board, address: destination?.address, server: destination?.id, symbols: symbols))
        }.value
    }

    static func read(_ url: URL) throws -> Data {
        guard url.pathExtension.lowercased() == suffix,
              let data = try BackupDirectory(url.deletingLastPathComponent()).bytes(url.lastPathComponent)
        else { throw BackupProblem.invalid }
        return data
    }

    func append(to board: Board, home: RestoreHomeChoice) throws -> BoardRestore {
        try BoardRestore.plan(current: board, backup: layout.board, pages: Set(layout.board.pages),
                              trusted: false, allowPersonalActions: true, homeMapping: home.mapping(for: layout.board))
    }
}

extension BackupCoordinator {
    /// Called by the explicit "동의하고 페이지 추가" action only. No settings, logins or claims of ownership.
    func appendShared(_ preview: LayoutSharePreview, url: URL, before: Board, model: EditorModel,
                      mapping: RestoreHomeChoice, epoch: UUID) async throws {
        try beginRestore()
        defer { endRestore() }
        func check() throws {
            guard !Task.isCancelled, epoch == lockEpoch, session() == .unlocked else { throw BackupProblem.locked }
            guard available(), model.canAcceptBackup, model.diagnostic == nil, model.grid == grid,
                  model.layout == before, try model.store.load() == before,
                  BackupPreferenceRepair.damagedGroups(in: defaults, grid: grid).isEmpty,
                  mapping.sources.isEmpty || (mapping.destination != nil && mapping.destination == home?.restoreDestination)
            else { throw BackupProblem.changed }
        }
        try check()
        await finishWrites()
        let plan = try await Task.detached(priority: .userInitiated) {
            try preview.append(to: before, home: mapping)
        }.value
        try check()
        let payload = BackupPayload(board: before, settings: BackupGeneral(defaults, grid: grid))
        do { try await archive.save(payload, kind: .protection, policy: options.policy) }
        catch { throw BackupProblem.protection }
        let current = try await BackupArchive.boundedRead { try LayoutSharePreview.read(url) }
        guard current == preview.bytes else { throw BackupProblem.changed }
        try check()
        installing = true
        do { defer { installing = false }; try model.restoreBoard(plan.board, replacing: before) }
        // The paths of a shared file are never looked up.
        let keys = RestoreKeyResult.list(plan.issues, in: plan.board)
        issues.follow(model)
        issues.record(targets: [], keys: keys)
        message = "공유 파일의 페이지를 추가했습니다."
            + (keys.isEmpty ? "" : " " + RestoreOutcome.summary(targets: [], keys: keys))
        endRestore()
        capture(model.layout, force: true)
    }
}
