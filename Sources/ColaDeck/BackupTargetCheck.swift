import DeckCore
import Foundation

/// AC-058. Call off the main thread, only on a validated, trusted candidate.
/// A preview is not authorization: command dispatch still makes its own fresh check.
enum BackupTargetCheck {
    // Never occupy an interactive key press's probe. A stalled volume cannot queue
    // more work for the same path on every preview or confirmation.
    private static let probe = PathProbe()

    static func warnings(in board: Board) -> [String] {
        warnings(in: board, inspect: available)
    }

    static func warnings(in board: Board, inspect: (LocalAction) -> Bool) -> [String] {
        let deadline = DispatchTime.now() + .seconds(3)
        var cache: [LocalAction: Bool] = [:]
        var warnings: [String] = []
        var incomplete = false

        func check(_ action: LocalAction, location: @autoclosure () -> String) {
            switch action {
            case .url, .media: return
            case .shortcut(let binding) where binding.target == .current: return
            default: break
            }
            if cache[action] == nil {
                guard !Task.isCancelled, DispatchTime.now() < deadline else {
                    incomplete = true
                    return
                }
                cache[action] = inspect(action)
            }
            if cache[action] == false {
                warnings.append("\(location()) · 로컬 대상을 확인할 수 없습니다. 위치와 앱 변경 여부를 확인하세요.")
            }
        }

        for id in board.pages + board.folderIDs {
            for (index, entry) in board.slots(id).enumerated() {
                guard let entry else { continue }
                if let background = entry.appBackground {
                    // Use the same identity probe as the app action. No launch or status lookup.
                    check(.openApp(background.target), location: "\(board.pageLabel(id)) · \(index + 1)번 배경")
                }
                if case .local(let action)? = entry.action {
                    check(action, location: "\(board.pageLabel(id)) · \(index + 1)번 짧게")
                }
                if case .local(let action)? = entry.longAction {
                    check(action, location: "\(board.pageLabel(id)) · \(index + 1)번 길게")
                }
            }
        }
        for list in board.multis {
            for (index, step) in list.steps.enumerated() {
                if case .local(let action, _) = step.command {
                    check(action, location: "다중 동작 ‘\(list.name)’ · \(index + 1)단계")
                }
            }
        }
        if incomplete { warnings.append("시간 안에 모든 로컬 대상을 확인하지 못했습니다. 사용 전 다시 확인하세요.") }
        return warnings
    }

    private static func available(_ action: LocalAction) -> Bool {
        switch action {
        case .app(let path): probe.check(path, as: .app) != nil
        case .openApp(let target), .quit(let target): probe.check(target.path, as: .verified(target)) != nil
        case .file(let path): probe.check(path, as: .file) != nil
        case .folder(let path): probe.check(path, as: .folder) != nil
        case .shortcut(let binding):
            switch binding.target {
            case .current: true
            case .application(let bundleID, let path):
                probe.check(path, as: .app) { path, kind in
                    guard let app = AppTarget.inspect(path), !app.isWebApp, app.bundleID == bundleID else { return nil }
                    return LocalPath.resolve(path, as: kind)
                } != nil
            }
        case .url, .media: true
        }
    }
}
