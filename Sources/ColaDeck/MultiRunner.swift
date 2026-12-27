import Combine
import DeckCore
import Foundation

/// How one step of a list ended. Reasons are generic Korean texts without names, IDs or secrets.
enum MultiResult: Equatable, Sendable {
    /// The wanted state was verified.
    case done
    /// The request was sent, but its effect cannot be confirmed.
    case requested
    /// The required launch failed. The dependent step issued no request.
    case skippedDependency
    /// Refused for certain. The step decides whether the list goes on.
    case failed(String)
    /// No longer allowed or no longer the same target. Always ends the list.
    case blocked(String)
    /// It may or may not have worked. Always ends the list.
    case unknown(String)
}

/// What a run tells about one step. A step that is never mentioned was not reached.
enum MultiStepState: Equatable, Sendable {
    case running
    case ended(MultiResult)
}

/// Everything a list needs from the rest of the app. Tests replace all of it.
@MainActor
struct MultiPeers {
    typealias Check = @MainActor () -> Bool

    var local: @MainActor (MultiStep, @escaping Check, @escaping @MainActor (String) -> Void) async -> MultiResult
    /// Whether the app of the service was opened by this list or runs already.
    var service: @MainActor (DeckService, @escaping Check) async -> MultiResult
    /// Whether the process found by `service` is still the same.
    var matches: @MainActor (DeckService) -> Bool
    /// Asks once to start an absent app. Returns what to tell the user, if anything is known yet.
    var launch: @MainActor (DeckService) -> String?
    /// Whether the service accepts commands now.
    var ready: @MainActor (DeckService) -> Bool
    /// Whether an authenticated connection exists, even if it is busy.
    var connected: @MainActor (DeckService) -> Bool
    /// Calls back whenever `connected` may have changed, so that a short loss is noticed, too.
    var watch: @MainActor (DeckService, @escaping @MainActor () -> Void) -> AnyCancellable
    /// Changes with every connection to Home Assistant.
    var homeConnection: @MainActor () -> UInt64
    var home: @MainActor (MultiPower, UUID, String, @escaping Check) async -> MultiResult
    var obs: @MainActor (MultiOutput, @escaping Check) async -> MultiResult
    var discord: @MainActor (MultiVoice, @escaping Check) async -> MultiResult
    /// Releases everything the local steps still wait for.
    var cancelLocal: @MainActor () -> Void
    /// Must still be the exact recipient recorded at key-down. Missing evidence fails closed.
    var recipientMatches: @MainActor (ShortcutBinding) -> Bool = { _ in false }
}

extension MultiPeers {
    init(captured: MultiCapture, local: MultiLocal, home: HomeAssistant, obs: OBSClient,
         discord: DiscordClient, launcher: ServiceLauncher) {
        self.init(
            local: { await local.run($0, captured: captured, isValid: $1, lateFailure: $2) },
            service: { await local.service($0, isValid: $1) },
            matches: { local.matches($0) },
            launch: { target in
                // The launcher tells at once whether it found the app. The end of the list replaces
                // the status, so that text becomes part of it. Later notices go their usual way.
                let notice = launcher.notice
                var text: String?
                launcher.notice = { text = $0 }
                defer { launcher.notice = notice }
                let action: KeyAction = target == .obs ? .obs(.launch) : .discord(DiscordBinding(.mute))
                // Lists only start on an unlocked screen, and the launcher checks the console again itself.
                _ = launcher.consume(action, screen: .unlocked)
                return text
            },
            ready: { $0 == .obs ? obs.multiReady : discord.multiReady },
            connected: { $0 == .obs ? obs.ready : discord.voice != nil },
            watch: { target, changed in
                // Both clients publish at least once between losing a connection and opening the next.
                target == .obs ? obs.objectWillChange.sink { _ in changed() }
                    : discord.objectWillChange.sink { _ in changed() }
            },
            homeConnection: { home.generation },
            home: { await home.multiPower($0, serverID: $1, entityID: $2, isValid: $3) },
            obs: { await obs.multiOutput($0, isValid: $1) },
            discord: { await discord.multiVoice($0, isValid: $1) },
            cancelLocal: { local.cancel() },
            recipientMatches: { binding in
                guard let expected = captured.recipients[binding.target] else { return false }
                return ShortcutDispatch().capture(binding) == expected
            }
        )
    }
}

/// Runs one list at a time, step by step. Every step is sent at most once and nothing is ever repeated.
@MainActor
final class MultiRunner {
    /// For the whole list, including everything it waits for.
    nonisolated static let limit = TimeInterval(MultiAction.timeoutSeconds)
    /// How long a service opened by the list may take to connect.
    static let readyLimit: TimeInterval = 30
    static let readyPoll: TimeInterval = 0.1

    private enum Mark { case done, requested, failed, skipped }

    private struct Halt {
        let word: String
        let reason: String
    }

    /// The connection of one service as seen by one run.
    private struct Link {
        var connected = false
        var lost = false
        var used = false
    }

    @MainActor
    private final class Run {
        let list: MultiAction
        let key: Int
        let peers: MultiPeers
        let isValid: @MainActor () -> Bool
        let navigate: @MainActor (MultiCommand) -> Bool
        let report: @MainActor (Int, MultiStepState) -> Void
        let update: @MainActor (String, String?) -> Void
        let due: TimeInterval
        let homeConnection: UInt64
        var links: [DeckService: Link] = [:]
        var watches: [AnyCancellable] = []
        var task: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var index = 0
        /// How each finished step ended. The step that halted the list has no mark.
        var marks: [Int: Mark] = [:]
        var halt: Halt?
        /// A step that failed late although the list should not go on without it.
        var broken: (index: Int, reason: String)?

        init(list: MultiAction, key: Int, peers: MultiPeers, due: TimeInterval, homeConnection: UInt64,
             isValid: @escaping @MainActor () -> Bool, navigate: @escaping @MainActor (MultiCommand) -> Bool,
             report: @escaping @MainActor (Int, MultiStepState) -> Void,
             update: @escaping @MainActor (String, String?) -> Void) {
            self.list = list
            self.key = key
            self.peers = peers
            self.due = due
            self.homeConnection = homeConnection
            self.isValid = isValid
            self.navigate = navigate
            self.report = report
            self.update = update
        }
    }

    private let clock: @MainActor () -> TimeInterval
    private let pause: @MainActor (TimeInterval) async throws -> Void
    private var current: Run?
    /// The last run, even if it has ended. Only its late failures are still reported.
    private var latest: Run?

    /// The key whose list is running.
    var key: Int? { current?.key }

    init(clock: @escaping @MainActor () -> TimeInterval = { HIDReport.now },
         pause: @escaping @MainActor (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0))
         }) {
        self.clock = clock
        self.pause = pause
    }

    /// Ignored while another list runs. `update` gets the status text and the short text for the key,
    /// which is nil once the list has ended.
    func start(_ list: MultiAction, key: Int, captured: MultiCapture, local: MultiLocal, home: HomeAssistant,
               obs: OBSClient, discord: DiscordClient, launcher: ServiceLauncher,
               isValid: @escaping @MainActor () -> Bool, navigate: @escaping @MainActor (MultiCommand) -> Bool,
               update: @escaping @MainActor (String, String?) -> Void) {
        start(list, key: key,
              peers: MultiPeers(captured: captured, local: local, home: home, obs: obs, discord: discord,
                                launcher: launcher),
              isValid: isValid, navigate: navigate, update: update)
    }

    /// `report` gets every step as it starts and ends, always before the `update` that goes with it.
    func start(_ list: MultiAction, key: Int, peers: MultiPeers, isValid: @escaping @MainActor () -> Bool,
               navigate: @escaping @MainActor (MultiCommand) -> Bool,
               report: @escaping @MainActor (Int, MultiStepState) -> Void = { _, _ in },
               update: @escaping @MainActor (String, String?) -> Void) {
        guard current == nil else { return }
        guard list.isValid else {
            update("다중 동작 설정을 확인하세요.", nil)
            return
        }
        let run = Run(list: list, key: key, peers: peers, due: clock() + Self.limit,
                      homeConnection: peers.homeConnection(), isValid: isValid, navigate: navigate,
                      report: report, update: update)
        current = run
        latest = run
        for target in Self.services(of: list) {
            note(target, in: run)
            run.watches.append(peers.watch(target) { [weak self, weak run] in
                guard let self, let run, self.current === run else { return }
                self.note(target, in: run)
            })
        }
        run.timer = Task { [weak self, pause] in
            do { try await pause(Self.limit) } catch { return }
            guard let self, self.current === run else { return }
            self.expire(run)
        }
        run.task = Task { await self.execute(run) }
    }

    /// Ends the run at once and stays silent, so the message of whatever cancelled it is not replaced.
    /// The caller also removes the text from the key. Nothing of the run is reported afterwards.
    func cancel() {
        latest = nil
        guard let run = current else { return }
        current = nil
        release(run)
        run.peers.cancelLocal()
    }

    // MARK: Steps

    /// Inspect metadata off the main actor. Cancellation also stops the worker between targets.
    private func unavailableTarget(in steps: [MultiStep]) async -> Int? {
        let worker = Task.detached(priority: .userInitiated) { () -> Int? in
            for (index, step) in steps.enumerated() {
                guard !Task.isCancelled else { return nil }
                if !ImportDraft.targetIsAvailable(step.command) { return index }
            }
            return nil
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func execute(_ run: Run) async {
        let steps = run.list.steps
        if run.list.requiresTargetPreflight == true {
            guard current === run, !Task.isCancelled else { return }
            guard isPermitted(run) else { return stop(run, .blocked(Self.changed)) }
            let unavailable = await unavailableTarget(in: steps)
            guard current === run, !Task.isCancelled else { return }
            guard isPermitted(run) else { return stop(run, .blocked(Self.changed)) }
            // Look up running recipients after slow disk checks. A shortcut bound to a prior
            // launch has no recipient at key-down and is checked by MultiLocal after launch.
            let missingRecipient = steps.firstIndex { step in
                guard case .local(.shortcut(let binding), _) = step.command else { return false }
                return !run.peers.recipientMatches(binding)
            }
            if let index = [unavailable, missingRecipient].compactMap({ $0 }).min() {
                run.index = index
                return stop(run, .blocked("실행 대상을 확인할 수 없어 어느 단계도 실행하지 않았습니다."))
            }
        }
        for (index, step) in steps.enumerated() {
            // Set before the boundary, so a deadline in between does not cast doubt on the finished step.
            run.index = index
            if index > 0 { await Self.mainQueueTurn() }
            guard current === run else { return }
            if let broken = run.broken {
                run.index = broken.index
                return stop(run, .failed(broken.reason))
            }
            guard isPermitted(run) else { return stop(run, .blocked(Self.changed)) }
            run.report(index, .running)
            run.update("다중 동작 \(index + 1)/\(steps.count) 실행 중", overlay(run))
            guard current === run else { return }

            if step.command.isNavigation {
                // Always the last step. Drawing the new page may already cancel this run,
                // but its end is still reported.
                return settle(run.navigate(step.command) ? .done : .failed("이동할 수 없습니다."), of: step, in: run)
            }
            let result = await perform(step, in: run)
            guard current === run else { return }
            switch result {
            case .skippedDependency: mark(.skipped, index, as: result, in: run)
            case .done: mark(.done, index, as: result, in: run)
            case .requested: mark(.requested, index, as: result, in: run)
            case .failed where step.continueOnFailure: mark(.failed, index, as: result, in: run)
            case .failed, .blocked, .unknown:
                guard run.broken != nil else { return stop(run, result) }
                run.report(index, .ended(result))
            }
            // A launch may have failed while this step was waiting. Keep the original failure position.
            if let broken = run.broken {
                run.index = broken.index
                return stop(run, .failed(broken.reason))
            }
        }
        finish(run)
    }

    /// Lets everything already queued on the main queue run first. A step may return without ever suspending,
    /// and a cancellation it caused would otherwise come after the next step.
    private static func mainQueueTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func settle(_ result: MultiResult, of step: MultiStep, in run: Run) {
        if case .failed = result {
            guard step.continueOnFailure else { return stop(run, result) }
            mark(.failed, run.index, as: result, in: run)
        } else {
            mark(.done, run.index, as: result, in: run)
        }
        finish(run)
    }

    /// A late failure may have been reported before the step itself returned.
    private func mark(_ mark: Mark, _ index: Int, as result: MultiResult, in run: Run) {
        guard run.marks[index] == nil else { return }
        run.marks[index] = mark
        run.report(index, .ended(result))
    }

    private func perform(_ step: MultiStep, in run: Run) async -> MultiResult {
        let check = permission(run)
        switch step.command {
        case .local:
            return await runLocal(step, in: run, check: check)
        case .shortcut(_, openedBy: let source):
            let opener = run.list.steps.firstIndex { $0.id == source }
            func isOpenerLost() -> Bool { opener.map { run.marks[$0] == .failed } ?? true }
            guard !isOpenerLost() else { return .skippedDependency }
            let result = await runLocal(step, in: run, check: check)
            // The app may fail to open only while its shortcut waits for it.
            if case .failed = result, isOpenerLost() { return .skippedDependency }
            return result
        case .delay(let tenths):
            do { try await pause(Double(tenths) / 10) } catch { return .blocked(Self.changed) }
            return .done
        case .ha(let server, let entity, let power):
            let connection = run.homeConnection
            let home = run.peers.homeConnection
            guard home() == connection else { return .blocked("Home Assistant 연결이 바뀌었습니다.") }
            return await run.peers.home(power, server, entity) { check() && home() == connection }
        case .discord(let voice):
            return await use(.discord, in: run, check: check) { await run.peers.discord(voice, $0) }
        case .obs(let output):
            return await use(.obs, in: run, check: check) { await run.peers.obs(output, $0) }
        case .folder, .page:
            return .blocked(Self.changed) // Handled by `execute`.
        }
    }

    private func runLocal(_ step: MultiStep, in run: Run, check: @escaping MultiPeers.Check) async -> MultiResult {
        let index = run.index
        return await run.peers.local(step, check) { [weak self, weak run] reason in
            guard let self, let run else { return }
            self.reportLate(reason, at: index, in: run)
        }
    }

    // MARK: Services

    /// Sends one command once the right process and one unchanged connection are certain.
    private func use(_ target: DeckService, in run: Run, check: @escaping MultiPeers.Check,
                     send: @MainActor (@escaping MultiPeers.Check) async -> MultiResult) async -> MultiResult {
        let peers = run.peers
        let found = await peers.service(target, check)
        guard check() else { return .blocked(Self.changed) }
        let same: MultiPeers.Check = { check() && peers.matches(target) }
        let isOpened: Bool
        switch found {
        case .done:
            isOpened = true
            if let problem = await awaitReady(target, in: run, check: same) { return problem }
        case .requested:
            isOpened = false
            guard peers.ready(target) else { return .blocked("\(target.title)에 연결되어 있지 않습니다.") }
        case .failed, .skippedDependency: return .skippedDependency
        case .unknown("notRunning"):
            // The app is absent and no step opened it. Nothing was sent, so this is a stop, not a doubt.
            return .blocked(peers.launch(target) ?? "\(target.title) 앱이 실행 중이 아닙니다.")
        case .blocked, .unknown: return found
        }

        note(target, in: run)
        var link = run.links[target, default: Link()]
        // Opening the app may itself replace a dead connection, but only before the first command.
        guard link.connected, !link.lost || (isOpened && !link.used) else {
            return .blocked("\(target.title) 연결이 바뀌었습니다.")
        }
        link.lost = false
        link.used = true
        run.links[target] = link
        guard same() else { return .blocked(Self.changed) }
        return await send { [weak self, weak run] in
            guard let self, let run, same() else { return false }
            self.note(target, in: run)
            return run.links[target].map { $0.connected && !$0.lost } ?? false
        }
    }

    /// Nil once the service accepts commands.
    private func awaitReady(_ target: DeckService, in run: Run, check: MultiPeers.Check) async -> MultiResult? {
        let end = clock() + Self.readyLimit
        while true {
            guard check() else { return .blocked(Self.changed) }
            guard clock() < end else { return .unknown("\(target.title) 연결을 제시간에 확인하지 못했습니다.") }
            if run.peers.ready(target) { return nil }
            do { try await pause(Self.readyPoll) } catch { return .blocked(Self.changed) }
        }
    }

    private func note(_ target: DeckService, in run: Run) {
        let connected = run.peers.connected(target)
        var link = run.links[target, default: Link()]
        if link.connected && !connected { link.lost = true }
        link.connected = connected
        run.links[target] = link
    }

    private static func services(of list: MultiAction) -> Set<DeckService> {
        Set(list.steps.compactMap { step -> DeckService? in
            switch step.command {
            case .obs: return .obs
            case .discord: return .discord
            default: return nil
            }
        })
    }

    // MARK: Validity and end

    private static let changed = "실행 조건이 바뀌었습니다."

    private func isPermitted(_ run: Run) -> Bool {
        current === run && clock() < run.due && run.isValid()
    }

    /// Also keeps false for a peer that still holds it after the run has ended.
    private func permission(_ run: Run) -> MultiPeers.Check {
        return { [weak self, weak run] in
            guard let self, let run else { return false }
            return run.broken == nil && self.isPermitted(run)
        }
    }

    private func expire(_ run: Run) {
        stop(run, .unknown("제한 시간 \(Int(Self.limit))초를 넘었습니다."))
        run.peers.cancelLocal()
    }

    private func stop(_ run: Run, _ result: MultiResult) {
        // A peer can notice the deadline just before the timer does.
        if case .blocked = result, clock() >= run.due { return expire(run) }
        switch result {
        case .done, .requested, .skippedDependency: break
        case .failed(let reason): run.halt = Halt(word: "실패", reason: reason)
        case .blocked(let reason):
            run.halt = Halt(word: "중단", reason: reason)
            // Otherwise an app that an earlier step asked to open may still report its failure.
            if !run.isValid() { run.peers.cancelLocal() }
        case .unknown(let reason): run.halt = Halt(word: "결과 미확인", reason: reason)
        }
        run.marks[run.index] = nil
        run.report(run.index, .ended(result))
        finish(run)
    }

    private func finish(_ run: Run) {
        if current === run { current = nil }
        release(run)
        run.update(summary(run), nil)
    }

    private func release(_ run: Run) {
        run.timer?.cancel()
        run.task?.cancel()
        run.timer = nil
        run.task = nil
        run.watches.removeAll()
    }

    /// An app that was only asked to open can fail while later steps run or after the list has ended.
    /// Steps that need the app are then skipped, and the list ends before its next step if the failed one
    /// says so. Nothing is undone or repeated.
    private func reportLate(_ reason: String, at index: Int, in run: Run) {
        guard latest === run, run.marks[index] != .failed else { return }
        guard current !== run else {
            run.marks[index] = .failed
            run.report(index, .ended(.failed(reason)))
            if !run.list.steps[index].continueOnFailure, run.broken == nil { run.broken = (index, reason) }
            run.update(Self.join(["다중 동작 \(index + 1)단계 실패", reason]), overlay(run))
            return
        }
        // The step that halted the list has already been reported.
        guard run.halt == nil || run.index != index else { return }
        run.marks[index] = .failed
        run.report(index, .ended(.failed(reason)))
        run.update(summary(run), nil)
    }

    private func overlay(_ run: Run) -> String { "\(run.index + 1)/\(run.list.steps.count)" }

    /// Never presents a mere request as a success.
    private func summary(_ run: Run) -> String {
        func count(_ mark: Mark, _ label: String) -> String? {
            let number = run.marks.values.filter { $0 == mark }.count
            return number == 0 ? nil : "\(label) \(number)"
        }
        let problems = [count(.failed, "실패"), count(.skipped, "건너뜀")].compactMap { $0 }
        let requested = count(.requested, "요청만")
        let counts = [count(.done, "완료"), requested].compactMap { $0 } + problems
        if let halt = run.halt {
            return Self.join(["다중 동작 \(overlay(run)) \(halt.word)", halt.reason] + counts)
        }
        if !problems.isEmpty { return Self.join(["다중 동작 일부 실패"] + counts) }
        return requested == nil ? "다중 동작 완료" : Self.join(["다중 동작 요청함"] + counts)
    }

    private static func join(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

private extension MultiCommand {
    var isNavigation: Bool {
        switch self {
        case .folder, .page: true
        default: false
        }
    }
}
