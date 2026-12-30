import AppKit
import DeckCore
import Foundation

extension SharedLayoutSettings {
    /// Only the groups that this model manages itself.
    init(_ general: BackupGeneral, grid: DeckGrid) {
        self.init()
        for group in BackupGeneral.Group.compatible(from: grid, to: grid) {
            switch group {
            case .brightness:
                brightness = Brightness(enabled: general.brightness.enabled, normal: general.brightness.normal,
                                        locked: general.brightness.locked)
            case .feedback:
                switch general.feedback {
                case .subtle: feedback = .subtle
                case .standard: feedback = .standard
                case .strong: feedback = .strong
                }
            case .startup: startup = Startup(home: general.home, discord: general.discord, obs: general.obs)
            case .usb: usb = general.usb
            case .recovery: usbRecovery = general.usbRecovery
            }
        }
    }

    var groups: Set<BackupGeneral.Group> {
        var groups = Set<BackupGeneral.Group>()
        if brightness != nil { groups.insert(.brightness) }
        if feedback != nil { groups.insert(.feedback) }
        if startup != nil { groups.insert(.startup) }
        if usb != nil { groups.insert(.usb) }
        if usbRecovery != nil { groups.insert(.recovery) }
        return groups
    }

    /// `current` with every value that the file has.
    func filled(from current: BackupGeneral) -> BackupGeneral {
        var next = current
        if let brightness {
            next.brightness = BrightnessSettings(enabled: brightness.enabled, normal: brightness.normal,
                                                 locked: brightness.locked)
        }
        switch feedback {
        case .subtle?: next.feedback = .subtle
        case .standard?: next.feedback = .standard
        case .strong?: next.feedback = .strong
        case nil: break
        }
        if let startup {
            next.home = startup.home
            next.discord = startup.discord
            next.obs = startup.obs
        }
        if let usb { next.usb = usb }
        if let usbRecovery { next.usbRecovery = usbRecovery }
        return next
    }
}

/// A preview holds the exact bytes to save or compare. The address is a label only, never a login.
struct LayoutSharePreview: Sendable {
    static let suffix = "coladeckshare"
    let bytes: Data
    let package: SharedLayoutPackage
    let lines: [String]
    let serverNumbers: [UUID: Int]
    let sources: [UUID: Set<String>]

    var layout: SharedLayout { package.layout }

    init(_ data: Data, target: DeckGrid? = nil) throws {
        guard data.count <= BackupDocument.limit else { throw BackupProblem.invalid }
        let decoded = try SharedLayoutPackage.decode(data)
        if let address = decoded.layout.address {
            guard HACredentials.profileSecurityURL(address: address, allowLocalHTTP: true) != nil else {
                throw BackupProblem.invalid
            }
        }
        bytes = data
        package = decoded
        (lines, serverNumbers) = decoded.layout.details(for: target ?? decoded.layout.board.grid)
        sources = decoded.layout.board.restoreHomeSources
    }

    @MainActor static func export(_ board: Board, destination: RestoreDestination?,
                                  settings: BackupGeneral? = nil) async throws -> Self {
        if let destination, board.restoreHomeSources[destination.id] == nil { throw BackupProblem.changed }
        let candidates = Set((board.pages + board.folderIDs).flatMap { board.slots($0).compactMap { $0?.tile.symbol } })
        let symbols = candidates.filter { !$0.isEmpty && NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }
        let shared = settings.map { SharedLayoutSettings($0, grid: board.grid) }
        return try await Task.detached(priority: .userInitiated) {
            try Self(SharedLayoutPackage.encode(board, address: destination?.address, server: destination?.id,
                                                symbols: symbols, settings: shared))
        }.value
    }

    static func read(_ url: URL) throws -> Data {
        guard url.pathExtension.lowercased() == suffix,
              let data = try BackupDirectory(url.deletingLastPathComponent()).bytes(url.lastPathComponent)
        else { throw BackupProblem.invalid }
        return data
    }

    /// The settings in the file that this model can use.
    func groups(for grid: DeckGrid) -> [BackupGeneral.Group] {
        guard let settings = package.settings else { return [] }
        return BackupGeneral.Group.compatible(from: layout.board.grid, to: grid).filter(settings.groups.contains)
    }

    func append(to board: Board, home: RestoreHomeChoice) throws -> BoardRestore {
        let plan = try BoardRestore.plan(
            current: board, backup: layout.board, pages: Set(layout.board.pages), trusted: false,
            allowPersonalActions: true, homeMapping: home.mapping(for: layout.board))
        // Repeated icons are stored once in the file, but with every key on the board.
        guard BoardStore.fitsStorage(plan.board) else { throw BoardStoreError.tooLarge }
        return plan
    }

    // MARK: - After adding

    /// Every local target in the added part, without looking any of them up.
    static func targets(in board: Board, addedTo before: Board) -> [RestoreTargetResult] {
        BackupTargetCheck.uses(in: board, addedTo: before).compactMap { use in
            // Checking one of these later could make macOS contact a server named by the file.
            let path = use.target.path.lowercased()
            let isAutomounted = ["/net/", "/network/", "/home/"].contains {
                path.hasPrefix($0) || path.hasPrefix("/system/volumes/data" + $0)
            }
            guard !isAutomounted else { return nil }
            return RestoreTargetResult(target: use.target, cause: .unchecked, locations: use.locations)
        }
    }

    /// Added keys whose battery device or Home Assistant server is unknown here.
    static func unlinkedKeys(in board: Board, addedTo before: Board, home: UUID?) -> [RestoreKeyResult] {
        let places = RestorePlaces(board)
        var results: [RestoreKeyResult] = []
        var listServers: [UUID: Set<UUID>] = [:]
        for list in board.multis {
            for step in list.steps {
                if case .ha(let server, _, _) = step.command { listServers[list.id, default: []].insert(server) }
            }
        }
        for page in board.pages + board.folderIDs where !before.contains(page) {
            for (index, entry) in board.slots(page).enumerated() {
                guard let entry else { continue }
                var servers = Set<UUID>()
                if let display = entry.display { servers.insert(display.serverID) }
                for action in [entry.action, entry.longAction] {
                    switch action {
                    case .ha(let binding)?: servers.insert(binding.serverID)
                    case .preset(let preset)?: servers.insert(preset.serverID)
                    case .multi(let id)?: servers.formUnion(listServers[id] ?? [])
                    default: break
                    }
                }
                var fields: [String] = []
                if servers.contains(where: { $0 != home }) { fields.append("Home Assistant 연결") }
                if let target = entry.battery?.target { fields.append("\(target.kind.title) 배터리") }
                guard !fields.isEmpty else { continue }
                let slot = EditorSlot(page: page, index: index)
                results.append(RestoreKeyResult(slot: slot, title: entry.tile.listName, place: places.location(slot),
                                                retained: false, fields: fields))
            }
        }
        return results
    }
}

extension BackupCoordinator {
    /// Called by the explicit "동의하고 페이지 추가" action only. No logins or claims of ownership.
    /// Changes only the settings in `groups`, compared with `settings`, the values that the user saw.
    func appendShared(_ preview: LayoutSharePreview, url: URL, before: Board, model: EditorModel,
                      mapping: RestoreHomeChoice, epoch: UUID, groups: Set<BackupGeneral.Group> = [],
                      settings reviewed: BackupGeneral? = nil) async throws {
        try beginRestore()
        defer { endRestore() }
        let settings = reviewed ?? BackupGeneral(defaults, grid: grid)
        func check() throws {
            guard !Task.isCancelled, epoch == lockEpoch, session() == .unlocked else { throw BackupProblem.locked }
            guard available(), model.canAcceptBackup, model.diagnostic == nil, model.grid == grid,
                  model.layout == before, try model.store.load() == before,
                  BackupPreferenceRepair.damagedGroups(in: defaults, grid: grid).isEmpty,
                  mapping.sources.isEmpty || (mapping.destination != nil && mapping.destination == home?.restoreDestination)
            else { throw BackupProblem.changed }
        }
        func checkSettings() throws {
            guard BackupGeneral(defaults, grid: grid) == settings else { throw BackupProblem.changed }
        }
        try check()
        try checkSettings()
        guard groups.isSubset(of: Set(preview.groups(for: grid))) else { throw BackupProblem.changed }
        await finishWrites()
        let plan = try await Task.detached(priority: .userInitiated) {
            try preview.append(to: before, home: mapping)
        }.value
        try check()
        try checkSettings()
        let current = BackupPayload(board: before, settings: settings)
        do { try await archive.save(current, kind: .protection, policy: options.policy) }
        catch { throw BackupProblem.protection }
        let bytes = try await BackupArchive.boundedRead { try LayoutSharePreview.read(url) }
        guard bytes == preview.bytes else { throw BackupProblem.changed }
        try check()
        try checkSettings()
        let shared = preview.package.settings?.filled(from: settings) ?? settings
        let next = BackupPayload(board: plan.board, settings: settings.replacing(groups, from: shared))
        installing = true
        do {
            defer { installing = false }
            // Rolls the settings back if the board cannot be replaced.
            try BackupTransaction.commit(defaults: defaults, before: current, after: next,
                                         source: preview.layout.board.grid) {
                try check()
                try model.restoreBoard(plan.board, replacing: before)
            }
        }
        didRestore(current.settings, next.settings)
        // Nothing is looked up or opened here. The user sees what to check or choose again.
        let targets = LayoutSharePreview.targets(in: plan.board, addedTo: before)
        let keys = RestoreKeyResult.list(plan.issues, in: plan.board)
            + LayoutSharePreview.unlinkedKeys(in: plan.board, addedTo: before, home: mapping.destination?.id)
        issues.follow(model)
        issues.record(targets: targets, keys: keys)
        let outcome = RestoreOutcome.summary(targets: targets, keys: keys)
        message = "공유 파일의 페이지를 추가했습니다." + (outcome.isEmpty ? "" : " " + outcome)
        endRestore()
        capture(model.layout, force: true)
    }
}
