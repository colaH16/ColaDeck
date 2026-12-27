import DeckCore
import SwiftUI

// MARK: - Preflight

/// Finds what would surely stop a test, before its first step has any effect. Only reads, never opens,
/// sends or connects. Everything it lets pass is still checked by the runner right before each step.
@MainActor
struct MultiTestCheck {
    struct Problem: Equatable {
        /// Starts at zero.
        let index: Int
        let reason: String
    }

    static let currentApp =
        "‘현재 앱’ 단축키는 편집기로 갈 수 있어 테스트하지 않습니다. 지정한 앱이나 앞 단계에서 연 앱으로 바꾸거나, 저장한 뒤 키로 확인하세요."
    static let ownApp = "ColaDeck으로 보내는 단축키는 편집 중인 내용을 바꿀 수 있어 테스트하지 않습니다."
    static let notOpenable = "대상을 열 수 없습니다. 삭제하거나 옮기지 않았는지 확인하세요."

    /// The bundle identifier of ColaDeck itself, which must never get keys from a test.
    let ownID: String?
    let canPostEvents: @MainActor () -> Bool
    /// Check a local destination without launching or terminating anything.
    let canResolve: @MainActor (LocalAction) -> Bool
    /// The bundle identifier of the app at this path.
    let appID: @MainActor (String) -> String?
    /// Why the device cannot react: server, entity, and whether the list goes on without that device.
    let deviceNotice: @MainActor (UUID, String, Bool) -> String?
    let isReady: @MainActor (DeckService) -> Bool

    /// Whether macOS runs this command only with the accessibility permission, granted or not.
    static func needsAccessibility(_ command: MultiCommand) -> Bool {
        switch command {
        case .shortcut, .local(.shortcut, wait: _): true
        case .local(.media(let media), wait: _):
            switch media {
            case .playPause, .previous, .next: true
            case .volumeUp, .volumeDown, .mute: false
            }
        case .local, .ha, .discord, .obs, .delay, .folder, .page: false
        }
    }

    func problem(in list: MultiAction) -> Problem? {
        for (index, step) in list.steps.enumerated() {
            if let reason = reason(step, after: list.steps.prefix(index)) { return Problem(index: index, reason: reason) }
        }
        return nil
    }

    private func reason(_ step: MultiStep, after earlier: ArraySlice<MultiStep>) -> String? {
        switch step.command {
        case .local(.shortcut(let binding), wait: _):
            switch binding.target {
            case .current: return Self.currentApp
            case .application(let id, _):
                if isOwn(id) { return Self.ownApp }
                return permission(for: step.command)
            }
        case .shortcut(_, openedBy: let source):
            if let sourceStep = earlier.first(where: { $0.id == source }),
               isOwn(openedID(sourceStep)) { return Self.ownApp }
            return permission(for: step.command)
        case .local(.media, wait: _): return permission(for: step.command)
        case .local(.quit(let target), wait: _):
            if isOwn(target.bundleID) { return AppQuitDispatch.Failure.ownApp.rawValue }
            // It may be launched by an earlier step. Check its identity, not whether it runs yet.
            return canResolve(.quit(target)) ? nil : AppQuitDispatch.Failure.changed.rawValue
        case .local(.openApp(let target), wait: _):
            // A changed identity is a hard stop even when an ordinary failure could be skipped.
            return canResolve(.openApp(target)) ? nil : Self.notOpenable
        case .local(let action, wait: _):
            return step.continueOnFailure || canResolve(action) ? nil : Self.notOpenable
        case .ha(let server, let entity, _): return deviceNotice(server, entity, step.continueOnFailure)
        case .discord: return service(.discord, after: earlier)
        case .obs: return service(.obs, after: earlier)
        case .delay, .folder, .page: return nil
        }
    }

    private func permission(for command: MultiCommand) -> String? {
        !Self.needsAccessibility(command) || canPostEvents() ? nil : ShortcutFailure.permission.rawValue
    }

    private func isOwn(_ id: String?) -> Bool {
        guard let id, let ownID else { return false }
        return id.lowercased() == ownID.lowercased()
    }

    /// New steps retain the identity checked above. Only older steps need a path lookup.
    private func openedID(_ step: MultiStep) -> String? {
        if case .local(.openApp(let target), wait: _) = step.command { return target.bundleID }
        return step.command.openedAppPath.flatMap { appID($0) }
    }

    /// The runner waits for a service that the list opens itself.
    private func service(_ target: DeckService, after earlier: ArraySlice<MultiStep>) -> String? {
        if isReady(target) { return nil }
        let isOpened = earlier.contains { openedID($0) == target.id }
        return isOpened ? nil : "\(target.title)에 연결되어 있지 않습니다. 앱과 연결 설정을 확인하세요."
    }
}

extension MultiTestCheck {
    init(home: HomeAssistant, obs: OBSClient, discord: DiscordClient) {
        let system = MacSystem()
        self.init(
            ownID: Bundle.main.bundleIdentifier,
            canPostEvents: { system.canPostEvents },
            canResolve: { action in
                if case .quit(let target) = action {
                    return system.resolve(target.path, as: .verified(target)) != nil
                }
                return LocalExecutor().request(for: action) != nil
            },
            appID: { path in system.resolve(path, as: .app).flatMap { system.bundleID(of: $0) } },
            deviceNotice: { server, entity, mayFail in
                MultiListEdit.deviceNotice(server: server, current: home.serverID, ready: home.ready,
                                           isKnown: mayFail || home.entity(entity) != nil)
            },
            isReady: { $0 == .obs ? obs.ready : discord.ready }
        )
    }
}

// MARK: - Test run

/// What a test needs from the controller, which owns the only runner and the real clients.
@MainActor
struct MultiTestHost {
    /// Why nothing may run at all right now. Asked before every step and during every wait.
    let interruption: @MainActor () -> String?
    /// Why a new test has to wait, for example for a list started by a key.
    let refusal: @MainActor () -> String?
    let problem: @MainActor (MultiAction) -> MultiTestCheck.Problem?
    /// Made anew for each test, so nothing found for an earlier one is used again.
    let peers: @MainActor (MultiAction) -> MultiPeers
}

/// Runs the draft of the open list editor once per click, with real effects and without saving it.
/// Uses the runner of the keys, so a test and a key can never run a list at the same time.
@MainActor
final class MultiTester: ObservableObject {
    enum Step: Equatable {
        case running, done, requested, stopped
        case skipped(String), failed(String), blocked(String), unknown(String)

        var text: String {
            switch self {
            case .running: "실행 중…"
            case .done: "완료"
            case .requested: "요청함 · 결과는 직접 확인하세요."
            case .stopped: "중지함 · 이미 보낸 요청은 취소되지 않습니다."
            case .skipped(let reason): "건너뜀 · \(reason)"
            case .failed(let reason): "실패 · \(reason)"
            case .blocked(let reason): "중단 · \(reason)"
            case .unknown(let reason): "결과 미확인 · \(reason)"
            }
        }

        var isProblem: Bool {
            switch self {
            case .failed, .blocked, .unknown: true
            case .running, .done, .requested, .stopped, .skipped: false
            }
        }
    }

    struct Report: Equatable {
        fileprivate let id = UUID()
        let list: MultiAction
        fileprivate(set) var steps: [UUID: Step] = [:]
        fileprivate var stoppingFailure: Int?
        fileprivate(set) var message = "테스트 실행 중…"
        fileprivate(set) var isRunning = true

        var hasProblem: Bool { steps.values.contains { $0.isProblem } }

        /// Nil for a step that this test does not know.
        func text(for step: UUID) -> String? {
            guard list.steps.contains(where: { $0.id == step }) else { return nil }
            return steps[step]?.text ?? (isRunning ? "대기 중" : "실행 안 함")
        }

        /// Never presents a mere request as a success.
        fileprivate var summary: String {
            let states = list.steps.map { steps[$0.id] }
            let missed = states.filter { $0 == nil }.count
            // A late launch failure can stop another step while it is waiting.
            if let index = stoppingFailure ?? states.lastIndex(where: { $0?.isProblem == true }),
               let state = states[index] {
                let end = missed == 0 ? "테스트 끝" : "테스트 중단"
                return "\(end) · \(index + 1)단계 \(state.text)"
            }
            let requested = states.filter { $0 == .requested }.count
            let skipped = steps.values.filter { if case .skipped = $0 { true } else { false } }.count
            var notes: [String] = []
            if skipped > 0 { notes.append("\(skipped)단계 건너뜀") }
            if requested > 0 { notes.append("요청만 한 \(requested)개 단계는 결과를 직접 확인하세요.") }
            return notes.isEmpty ? "테스트 완료" : "테스트 끝 · " + notes.joined(separator: " · ")
        }
    }

    /// No real key has this number, so pressing one never looks like pressing the key of the test.
    static let key = -1
    static let noNavigation = "테스트에서는 ColaDeck 폴더·페이지 이동을 건너뜁니다."
    static let warning =
        "저장 없이 실제로 실행합니다. 앱 열기·종료, 키 입력, 가전, 마이크·소리, 녹화 변경은 되돌릴 수 없습니다."

    /// The current test, or the last one until the list changes.
    @Published private(set) var report: Report?

    private let runner: MultiRunner
    private let host: MultiTestHost
    private let pause: @MainActor () async throws -> Void
    private var watch: Task<Void, Never>?

    init(runner: MultiRunner, host: MultiTestHost,
         pause: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(200)) }) {
        self.runner = runner
        self.host = host
        self.pause = pause
    }

    var isRunning: Bool { report?.isRunning == true }

    /// Ignored while a test runs. Anything else that prevents a test is told in `report`.
    func start(_ list: MultiAction) {
        guard !isRunning else { return }
        var new = Report(list: list)
        func refuse(_ reason: String) {
            new.isRunning = false
            new.message = "테스트를 시작하지 않음 · \(reason)"
            report = new
        }
        guard list.isValid else { return refuse("이름과 단계를 확인하세요.") }
        if let reason = host.interruption() ?? host.refusal() { return refuse(reason) }
        guard runner.key == nil else { return refuse("다른 다중 동작이 실행 중입니다.") }
        if let problem = host.problem(list) {
            new.steps[list.steps[problem.index].id] = .blocked(problem.reason)
            return refuse("\(problem.index + 1)단계: \(problem.reason)")
        }

        let id = new.id
        report = new
        runner.start(list, key: Self.key, peers: host.peers(list),
                     isValid: { [weak self] in self?.allows(id) ?? false },
                     // There is no key to come back to, so `record` tells that the page stays.
                     navigate: { _ in true },
                     report: { [weak self] in self?.record($1, at: $0, in: id) },
                     update: { [weak self] _, step in if step == nil { self?.finish(id) } })
        guard runner.key == Self.key else { return refuse("다시 실행하세요.") }
        follow(id)
    }

    /// Cancels at once. A request that has already been sent is neither undone nor repeated.
    func stop(_ reason: String = "테스트를 중지했습니다.") {
        guard isRunning, var ended = report else { return }
        for (step, state) in ended.steps where state == .running { ended.steps[step] = .stopped }
        ended.isRunning = false
        ended.message = reason
        report = ended
        watch?.cancel()
        watch = nil
        runner.cancel()
    }

    /// The draft in the editor changed. A test of the earlier steps ends, and old results disappear at once,
    /// because edited steps keep their IDs. Only the reason for the end stays until the next change.
    func listChanged(to list: MultiAction) {
        guard let old = report, old.list.steps != list.steps else { return }
        guard isRunning else {
            report = nil
            return
        }
        stop("단계를 바꿔 테스트를 중지했습니다.")
        // Knows no steps and has a new ID, so nothing from the ended run can fill it again.
        var empty = old.list
        empty.steps = []
        var notice = Report(list: empty)
        notice.isRunning = false
        notice.message = "단계를 바꿔 테스트를 중지했습니다."
        report = notice
    }

    /// The editor of this list has closed.
    func leave(_ list: UUID) {
        guard report?.list.id == list else { return }
        stop()
        report = nil
    }

    // MARK: Events of the run

    private func allows(_ id: UUID) -> Bool {
        isRunning && report?.id == id && host.interruption() == nil
    }

    private func record(_ state: MultiStepState, at index: Int, in id: UUID) {
        // A step may still report a late failure after the list has ended, but not after `stop`.
        guard var changed = report, changed.id == id, changed.list.steps.indices.contains(index) else { return }
        let step = changed.list.steps[index]
        let new: Step
        switch state {
        case .running: new = .running
        case .ended(.skippedDependency): new = .skipped("앞 단계의 앱을 열지 못했습니다.")
        case .ended(.done):
            switch step.command {
            case .folder, .page: new = .skipped(Self.noNavigation)
            default: new = .done
            }
        case .ended(.requested): new = .requested
        case .ended(.failed(let reason)):
            if changed.isRunning, !step.continueOnFailure, changed.stoppingFailure == nil {
                changed.stoppingFailure = index
            }
            new = .failed(reason)
        case .ended(.blocked(let reason)): new = .blocked(reason)
        case .ended(.unknown(let reason)): new = .unknown(reason)
        }
        changed.steps[step.id] = new
        report = changed
    }

    private func finish(_ id: UUID) {
        guard var ended = report, ended.id == id else { return }
        ended.isRunning = false
        ended.message = ended.summary
        report = ended
        watch?.cancel()
        watch = nil
    }

    /// Without a device nothing else reports a lock, which could otherwise begin and end within one long step.
    private func follow(_ id: UUID) {
        watch?.cancel()
        watch = Task { [weak self, pause] in
            while true {
                do { try await pause() } catch { return }
                guard !Task.isCancelled, let self, self.isRunning, self.report?.id == id else { return }
                if let reason = self.host.interruption() { return self.stop("테스트 중지 · \(reason)") }
            }
        }
    }
}

// MARK: - Views

private struct MultiTesterKey: EnvironmentKey {
    static var defaultValue: MultiTester? { nil }
}

extension EnvironmentValues {
    /// Nil where nothing can be tested, which hides the test in the list editor.
    var multiTester: MultiTester? {
        get { self[MultiTesterKey.self] }
        set { self[MultiTesterKey.self] = newValue }
    }
}

/// Starts and stops the test of a list, and tells how it went.
struct MultiTestBar: View {
    @ObservedObject var tester: MultiTester
    let list: MultiAction
    let canRun: Bool

    /// Depends on the steps alone, so the button is there before a test and whatever its result.
    var showsAccessibilitySettings: Bool {
        list.steps.contains { MultiTestCheck.needsAccessibility($0.command) }
    }

    private var skipsNavigation: Bool {
        switch list.steps.last?.command {
        case .folder?, .page?: true
        default: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                // Two fixed buttons, so that a double click cannot stop what it has just started.
                Button { tester.start(list) } label: { Label("테스트 실행", systemImage: "play.fill") }
                    .disabled(!canRun || tester.isRunning)
                    .help("저장하지 않은 지금 단계를 한 번 실제로 실행합니다.")
                Button { tester.stop() } label: { Label("중지", systemImage: "stop.fill") }
                    .disabled(!tester.isRunning)
                    .help("남은 단계를 실행하지 않습니다. 이미 실행한 단계는 되돌리지 않습니다.")
                if tester.isRunning { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                if showsAccessibilitySettings { AccessibilitySettingsButton() }
            }
            .controlSize(.small)
            if let report = tester.report {
                Text(report.message)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(report.hasProblem ? Color.orange : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(MultiTester.warning + (skipsNavigation ? " " + MultiTester.noNavigation : ""))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The result of one step, shown in its row.
struct MultiTestLine: View {
    @ObservedObject var tester: MultiTester
    let step: UUID

    var body: some View {
        if let report = tester.report, let text = report.text(for: step) {
            Text("테스트: \(text)")
                .font(.caption)
                .foregroundStyle(color(report.steps[step]))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func color(_ state: MultiTester.Step?) -> Color {
        switch state {
        case .done?: .green
        case .running?, .requested?: .cyan
        case .failed?, .blocked?, .unknown?: .orange
        case .stopped?, .skipped?, nil: .secondary
        }
    }
}
