import CryptoKit
import DeckCore
import Foundation
import os

/// Why a restored app, file or folder could not be verified. The action itself is restored anyway.
enum RestoreCause: Equatable, Sendable {
    case missing, changed, unchecked

    var text: String {
        switch self {
        case .missing: "저장된 위치에서 찾거나 읽을 수 없습니다."
        case .changed: "저장된 위치의 항목이 백업 당시 대상과 다르거나 사용할 수 없는 형식입니다."
        case .unchecked: "시간 안에 확인하지 못했습니다. 연결된 디스크를 확인하세요."
        }
    }
}

/// Something on this Mac that restored keys use. Two targets with the same name stay separate.
struct RestoreTarget: Hashable, Sendable {
    enum Kind: String, Sendable { case app, file, folder }

    let kind: Kind
    let path: String
    /// Empty for old path-only actions, which never stored an identity.
    let identity: String

    /// Nil for actions without a local target.
    init?(_ action: LocalAction) {
        let rawPath: String
        switch action {
        case .app(let value): (kind, rawPath, identity) = (.app, value, "")
        case .openApp(let app), .quit(let app):
            kind = .app
            rawPath = app.path
            identity = [app.bundleID, app.identity, app.resolvedPath, String(app.isWebApp)].joined(separator: "\n")
        case .file(let value): (kind, rawPath, identity) = (.file, value, "")
        case .folder(let value): (kind, rawPath, identity) = (.folder, value, "")
        case .shortcut(let binding):
            guard case .application(let bundleID, let value) = binding.target else { return nil }
            (kind, rawPath, identity) = (.app, value, "receiver\n" + bundleID)
        case .url, .media: return nil
        }
        path = rawPath.count > 1 && rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
    }

    var title: String {
        let name = (path as NSString).lastPathComponent
        return switch kind {
        case .app: "앱 ‘\((name as NSString).deletingPathExtension)’"
        case .file: "파일 ‘\(name)’"
        case .folder: "Mac 폴더 ‘\(name)’"
        }
    }

    /// Recognizes the target after a relaunch without storing its path.
    var fingerprint: Data {
        Data(SHA256.hash(data: Data([kind.rawValue, path, identity].joined(separator: "\0").utf8)))
    }
}

struct RestoreLocation: Hashable, Sendable {
    let text: String
    /// The key itself, or every key that runs the multi-action. Empty for an unused multi-action.
    let slots: [EditorSlot]
}

struct RestoreTargetUse: Sendable {
    let target: RestoreTarget
    let action: LocalAction
    var locations: [RestoreLocation]
}

struct RestoreTargetResult: Equatable, Sendable {
    let target: RestoreTarget
    let cause: RestoreCause
    let locations: [RestoreLocation]
}

/// Resolve each folder name once per comparison. Duplicate names use the folder list order.
struct RestorePlaces {
    private var labels = [UUID: String]()

    init(_ board: Board) {
        for id in board.pages { labels[id] = board.pageLabel(id) }
        let folders = board.folderIDs
        let names = folders.map { board.folderName($0) ?? "폴더" }
        let counts = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
        for (index, id) in folders.enumerated() {
            let name = names[index]
            let suffix = counts[name] == 1 ? "" : " (폴더 목록 \(index + 1)번)"
            labels[id] = "폴더 ‘\(name)’" + suffix
        }
    }

    func location(_ slot: EditorSlot) -> String {
        "\(labels[slot.page] ?? "위치 미확인") · \(slot.index + 1)번"
    }
}

/// A key that could not be restored in full.
struct RestoreKeyResult: Equatable, Sendable {
    let slot: EditorSlot
    let title: String
    let place: String
    /// The current key was kept whole, instead of the incomplete one from the backup.
    let retained: Bool
    let fields: [String]

    var outcome: String { Self.outcome(retained: retained) }

    static func outcome(retained: Bool) -> String { retained ? "기존 키 유지" : "재지정 필요" }

    static func list(_ issues: [RestoreIssue], in board: Board) -> [Self] {
        guard !issues.isEmpty else { return [] }
        let places = RestorePlaces(board)
        return issues.map { issue in
            let slots = board.slots(issue.panel)
            let entry = slots.indices.contains(issue.index) ? slots[issue.index] : nil
            return Self(slot: EditorSlot(page: issue.panel, index: issue.index),
                        title: entry?.tile.listName ?? "빈 칸",
                        place: places.location(EditorSlot(page: issue.panel, index: issue.index)),
                        retained: issue.retained, fields: issue.fields)
        }
    }
}

enum RestoreOutcome {
    static let unverified = "확인 필요"

    /// Empty if everything was restored and verified.
    static func summary(targets: [RestoreTargetResult], keys: [RestoreKeyResult]) -> String {
        let places = targets.reduce(0) { $0 + $1.locations.count }
        let retained = keys.filter(\.retained).count
        var parts: [String] = []
        if !targets.isEmpty { parts.append("\(unverified) 대상 \(targets.count)개(\(places)곳)") }
        if retained > 0 { parts.append("\(RestoreKeyResult.outcome(retained: true)) \(retained)곳") }
        if keys.count > retained { parts.append("\(RestoreKeyResult.outcome(retained: false)) \(keys.count - retained)곳") }
        return parts.joined(separator: " · ")
    }

    static func comparisonFailure(_ error: any Error) -> String {
        error is RestoreConflict
            ? "복원하지 못하는 연결을 현재 키로 안전하게 유지할 수 없어 전체 교체를 할 수 없습니다. 현재 배치는 그대로입니다. ‘페이지 추가’를 선택하면 기존 페이지를 두고 백업 페이지를 추가할 수 있습니다."
            : "이 범위로는 복원할 수 없습니다. 백업과 참조 대상을 확인하세요."
    }
}

extension BackupTargetCheck {
    /// Every local target with all its places, in board order. With `before`, only panels and
    /// multi-actions that were added to it. Never touches the disk.
    static func uses(in board: Board, addedTo before: Board? = nil) -> [RestoreTargetUse] {
        var uses: [RestoreTargetUse] = []
        var positions: [RestoreTarget: Int] = [:]
        func add(_ action: LocalAction, _ text: String, _ slots: [EditorSlot]) {
            guard let target = RestoreTarget(action) else { return }
            let location = RestoreLocation(text: text, slots: slots)
            if let position = positions[target] {
                uses[position].locations.append(location)
            } else {
                positions[target] = uses.count
                uses.append(RestoreTargetUse(target: target, action: action, locations: [location]))
            }
        }

        let places = RestorePlaces(board)
        var runners: [UUID: [EditorSlot]] = [:]
        let priorLists = Set(before?.multis.map(\.id) ?? [])
        for page in board.pages + board.folderIDs where before?.contains(page) != true {
            for (index, entry) in board.slots(page).enumerated() {
                guard let entry else { continue }
                let slot = EditorSlot(page: page, index: index)
                for case .multi(let id)? in [entry.action, entry.longAction] {
                    if runners[id]?.last != slot { runners[id, default: []].append(slot) }
                }
                func place(_ part: String) -> String {
                    "\(places.location(slot)) · \(part)"
                }
                if case .local(let action)? = entry.action { add(action, place("짧게"), [slot]) }
                if case .local(let action)? = entry.longAction { add(action, place("길게"), [slot]) }
                if let background = entry.appBackground { add(.openApp(background.target), place("배경"), [slot]) }
            }
        }
        for list in board.multis where !priorLists.contains(list.id) {
            let slots = runners[list.id] ?? []
            let keys = slots.isEmpty ? "연결된 키 없음"
                : slots.map(places.location).joined(separator: ", ")
            for (index, step) in list.steps.enumerated() {
                guard case .local(let action, _) = step.command else { continue }
                add(action, "다중 동작 ‘\(list.name)’ \(index + 1)단계 (\(keys))", slots)
            }
        }
        return uses
    }

    /// Call off the main thread, and only for a board whose paths the user vouches for.
    static func results(in board: Board, addedTo before: Board? = nil,
                        inspect: (LocalAction) -> RestoreCause? = { BackupTargetCheck.cause(of: $0) })
        -> [RestoreTargetResult] {
        let deadline = DispatchTime.now() + .seconds(3)
        var results: [RestoreTargetResult] = []
        for use in uses(in: board, addedTo: before) {
            let inTime = !Task.isCancelled && DispatchTime.now() < deadline
            let cause: RestoreCause? = inTime ? inspect(use.action) : .unchecked
            guard let cause else { continue }
            results.append(RestoreTargetResult(target: use.target, cause: cause, locations: use.locations))
        }
        return results
    }

    /// Nil if the target can be used as it was saved. Opens nothing.
    static func cause(of action: LocalAction, using prober: PathProbe = BackupTargetCheck.probe) -> RestoreCause? {
        switch action {
        case .app(let path): return lookUp(path, as: .app, using: prober)
        case .openApp(let app), .quit(let app): return lookUp(app.path, as: .verified(app), using: prober)
        case .file(let path): return lookUp(path, as: .file, using: prober)
        case .folder(let path): return lookUp(path, as: .folder, using: prober)
        case .shortcut(let binding):
            guard case .application(let bundleID, let path) = binding.target else { return nil }
            return lookUp(path, as: .app, receiver: bundleID, using: prober)
        case .url, .media: return nil
        }
    }

    private static func lookUp(_ path: String, as kind: LocalPath.Kind, receiver: String? = nil,
                               using prober: PathProbe) -> RestoreCause? {
        let failure = OSAllocatedUnfairLock<RestoreCause?>(initialState: nil)
        let url: URL? = prober.check(path, as: kind) { path, kind in
            var isReceiver = true
            if let receiver {
                let app = AppTarget.inspect(path)
                isReceiver = app?.bundleID == receiver && app?.isWebApp == false
            }
            if isReceiver, let url = LocalPath.resolve(path, as: kind) { return url }
            let cause: RestoreCause = FileManager.default.fileExists(atPath: path) ? .changed : .missing
            failure.withLock { $0 = cause }
            return nil
        }
        // Without an answer in time, neither is set.
        guard url == nil else { return nil }
        return failure.withLock { $0 } ?? .unchecked
    }
}
