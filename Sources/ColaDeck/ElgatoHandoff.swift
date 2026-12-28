import AppKit

/// A single, manually requested transfer. Only the owner can release the worker.
/// An idle worker after a failed close is not evidence that USB was released.
@MainActor
struct ElgatoHandoff {
    enum Readiness: Equatable { case waiting, ready, failed(String) }

    /// Keep a failed close across attempts, but wait for any new worker's own
    /// close result before deciding. A failed open cannot clear that evidence.
    struct USBRelease {
        private var uncertain = false

        mutating func ended(_ error: USBError?, didConnect: Bool) {
            if error == .close { uncertain = true }
            else if didConnect { uncertain = false }
        }

        func readiness(workerActive: Bool) -> Readiness {
            if workerActive { return .waiting }
            return uncertain ? .failed(USBError.close.message) : .ready
        }
    }

    enum Result: Equatable {
        case opened, alreadyRunning, cancelled, missing, timedOut, launchFailed, blocked(String)

        var message: String {
            switch self {
            case .opened: "Elgato를 열었습니다. 종료한 뒤 MK.2를 직접 연결하세요."
            case .alreadyRunning: "Elgato가 이미 실행 중입니다. 종료한 뒤 MK.2를 직접 연결하세요."
            case .cancelled: "세션이 바뀌어 Elgato 열기를 취소했습니다."
            case .missing: "공식 Elgato Stream Deck 앱을 확인할 수 없습니다."
            case .timedOut: "동작 정리 또는 USB 반납을 확인하지 못해 Elgato를 열지 않았습니다."
            case .launchFailed: "Elgato를 열지 못했습니다. MK.2를 직접 연결하세요."
            case .blocked(let reason): reason
            }
        }
    }

    nonisolated static let identifier = "com.elgato.StreamDeck"
    static let notice = "인계 중에는 잠금 키를 쓸 수 없고 Elgato가 플러그인을 업데이트할 수 있습니다."
    static func title(connected: Bool) -> String {
        connected ? "USB 반납 후 Elgato 열기" : "Elgato 열기"
    }

    var unlocked: () -> Bool
    var release: () -> Void
    var readiness: () -> Readiness
    var locate: () -> URL? = {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)?.resolvingSymlinksInPath()
    }
    var verify: (URL) async -> Bool = { url in
        await Task.detached(priority: .userInitiated) {
            SignedApplication.accepts(url, identifier: ElgatoHandoff.identifier, team: "Y93VXCB8Q5")
        }.value
    }
    var running: () -> Bool = {
        !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
    }
    var launch: (URL) async throws -> Void = { url in
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = false
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }
    var now: () -> ContinuousClock.Instant = { .now }
    var pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(40)) }

    private var allowed: Bool { !Task.isCancelled && unlocked() }

    func perform() async -> Result {
        guard allowed else { return .cancelled }
        let deadline = now() + .seconds(10)
        guard let target = locate(), await verify(target), locate() == target else { return .missing }
        guard allowed else { return .cancelled }
        guard now() < deadline else { return .timedOut }
        release()
        while allowed && now() < deadline {
            switch readiness() {
            case .failed(let message): return .blocked(message)
            case .waiting:
                do { try await pause() } catch { return .cancelled }
            case .ready:
                guard locate() == target, await verify(target), locate() == target else { return .missing }
                guard allowed else { return .cancelled }
                guard now() < deadline, readiness() == .ready else { return .timedOut }
                if running() { return .alreadyRunning }
                guard allowed else { return .cancelled }
                do { try await launch(target); return .opened }
                catch { return .launchFailed }
            }
        }
        return allowed ? .timedOut : .cancelled
    }
}
