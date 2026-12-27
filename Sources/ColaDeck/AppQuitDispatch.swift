import AppKit
import DeckCore

/// A process handle, never just an identifier to look up again after the request.
@MainActor
struct QuitRecipient {
    let process: ShortcutSnapshot?
    let bundleID: String?
    let path: String?
    let isTerminated: () -> Bool
    let terminate: () -> Bool

    static func running(_ bundleID: String) -> [Self] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { !$0.isTerminated }
            .map { app in
                Self(process: MacShortcutSystem.snapshot(app), bundleID: app.bundleIdentifier,
                     path: app.bundleURL?.path, isTerminated: { app.isTerminated }, terminate: { app.terminate() })
            }
    }
}

/// Shared by single keys and list steps. Never opens, activates, retries or forces an app to quit.
@MainActor
struct AppQuitDispatch {
    enum Failure: String {
        case notRunning = "지정한 앱이 실행 중이 아닙니다."
        case ambiguous = "같은 앱이 여러 개 실행 중이라 종료를 요청하지 않았습니다."
        case changed = "종료할 앱을 확인하지 못했습니다. 편집기에서 앱을 다시 선택하세요."
        case ownApp = "ColaDeck은 메뉴 막대에서 종료하세요."
        case refused = "앱에 종료 요청을 보내지 못했습니다."
    }

    enum Outcome: Equatable {
        case requested, ignored
        case failed(Failure)
    }

    enum Request {
        case accepted(QuitRecipient), ignored
        case failed(Failure)
    }

    enum Result: String {
        case terminated = "앱 종료 확인함"
        case unconfirmed = "앱 종료를 요청했지만 종료를 확인하지 못했습니다. 저장 대화상자나 종료 취소 여부를 확인하세요."
    }

    private let session: () -> ConsoleSession
    private let running: @MainActor (String) -> [QuitRecipient]
    private let verify: @MainActor (AppTarget, String) -> String?
    private let pause: @MainActor () async -> Void

    init(session: @escaping () -> ConsoleSession = ConsoleSession.current,
         running: @escaping @MainActor (String) -> [QuitRecipient] = QuitRecipient.running,
         verify: @escaping @MainActor (AppTarget, String) -> String? = Self.verifiedPath,
         pause: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(250)) }) {
        self.session = session
        self.running = running
        self.verify = verify
        self.pause = pause
    }

    /// Check both paths within one bounded probe. A late reply cannot send a request.
    private static func verifiedPath(_ target: AppTarget, _ runningPath: String) -> String? {
        PathProbe.shared.check(target.path, as: .verified(target)) { path, kind in
            guard let real = LocalPath.realPath(runningPath),
                  LocalPath.resolve(path, as: kind) != nil else { return nil }
            return URL(fileURLWithPath: real, isDirectory: true)
        }?.path
    }

    func run(_ target: AppTarget, screen: ConsoleSession, isCurrent: () -> Bool = { true },
             report: @escaping @MainActor (Result) -> Void) -> Outcome {
        guard screen == .unlocked else { return .ignored }
        switch request(target, isCurrent: isCurrent) {
        case .ignored: return .ignored
        case .failed(let reason): return .failed(reason)
        case .accepted(let app):
            Task { @MainActor in report(await observe(app)) }
            return .requested
        }
    }

    /// When this list opened the target, a subsequent launch of the same app must not receive its quit.
    func request(_ target: AppTarget, expecting: ShortcutSnapshot? = nil, isCurrent: () -> Bool) -> Request {
        guard !Task.isCancelled, session() == .unlocked, target.isValid else { return .ignored }
        let apps = running(target.bundleID)
        guard let app = apps.first else { return .failed(expecting == nil ? .notRunning : .changed) }
        guard apps.count == 1 else { return .failed(.ambiguous) }
        guard let process = app.process, process.pid > 0, app.bundleID == target.bundleID,
              expecting == nil || expecting == process,
              let path = app.path, !app.isTerminated() else { return .failed(.changed) }
        guard process.pid != getpid() else { return .failed(.ownApp) }
        guard verify(target, path) == target.resolvedPath else { return .failed(.changed) }

        // The disk check can outlive a process. Reject duplicates, restarts and PID reuse.
        let current = running(target.bundleID)
        guard current.count == 1, let only = current.first, only.process == process,
              only.bundleID == target.bundleID, only.path == path, !app.isTerminated() else {
            return .failed(.changed)
        }
        guard isCurrent(), !Task.isCancelled, session() == .unlocked else { return .ignored }
        guard app.terminate() else { return .failed(.refused) }
        return .accepted(app)
    }

    /// A save dialog can stay open indefinitely. Observe only the original handle for up to five seconds.
    func observe(_ app: QuitRecipient, isCurrent: () -> Bool = { true }) async -> Result {
        for _ in 0..<20 {
            guard !Task.isCancelled, isCurrent() else { return .unconfirmed }
            if app.isTerminated() { return .terminated }
            await pause()
        }
        return app.isTerminated() ? .terminated : .unconfirmed
    }
}
