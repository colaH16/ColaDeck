import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// A monitor with a manual clock, console and reader. Reads stay open until answered, even if cancelled.
@MainActor private final class Rig {
    var live: ConsoleSession = .unlocked
    private(set) var time: TimeInterval = 1000
    private(set) var calls: [MacQuotaAccount] = []
    private(set) var changes = 0
    /// The current login as found by the check after a failure. Nil if it cannot be determined.
    var login: String? = "synthetic-one"
    private(set) var checks: [MacQuotaAccount] = []
    /// Runs in the middle of a check.
    var onCheck: (() -> Void)?
    private var reads: [(account: MacQuotaAccount, reply: CheckedContinuation<MacQuotaSample, any Error>)] = []
    private var pauses: [(due: TimeInterval, wake: AsyncStream<Void>.Continuation)] = []
    private(set) var pauseCount = 0
    private var watchers: [(condition: @MainActor () -> Bool, done: CheckedContinuation<Void, Never>)] = []

    lazy var monitor: MacQuotaMonitor = {
        let monitor = MacQuotaMonitor(
            session: { self.live }, uptime: { self.time },
            pause: { try await self.pause($0) }, identity: { self.identity($0) },
            read: { try await self.read($0) }
        )
        monitor.onChange = {
            self.changes += 1
            self.check()
        }
        return monitor
    }()

    var now: Date { Date(timeIntervalSince1970: 1_798_210_000 + time) }

    func configure(_ accounts: Set<QuotaTarget>, _ session: ConsoleSession = .unlocked) {
        live = session
        monitor.configure(accounts: accounts, session: session)
    }

    func show(_ target: QuotaTarget) -> QuotaPresentation { monitor.presentation(target, at: now) }

    func isLoading(_ target: QuotaTarget) -> Bool { show(target).detail.contains("상태: 사용량 확인 중") }

    func sample(_ account: MacQuotaAccount, used: Double = 20, identity: String = "synthetic-one") -> MacQuotaSample {
        MacQuotaSample(account: account, identity: identity, measuredAt: now, windows: [
            MacQuotaWindow(minutes: 300, usedPercent: used, resetAt: now.addingTimeInterval(3 * 3600))
        ])
    }

    // MARK: - Reads

    private func read(_ account: MacQuotaAccount) async throws -> MacQuotaSample {
        calls.append(account)
        return try await withCheckedThrowingContinuation {
            reads.append((account, $0))
            check()
        }
    }

    private func identity(_ account: MacQuotaAccount) -> String? {
        checks.append(account)
        onCheck?()
        return login
    }

    /// Answers the oldest open read of an account without waiting for the monitor.
    func answer(_ account: MacQuotaAccount, _ result: Result<MacQuotaSample, any Error>) async {
        await until { self.reads.contains { $0.account == account } }
        guard let index = reads.firstIndex(where: { $0.account == account }) else { return }
        reads.remove(at: index).reply.resume(with: result)
    }

    /// Also waits until the monitor has handled the answer. Only for accounts without a queued read.
    func reply(_ account: MacQuotaAccount, _ result: Result<MacQuotaSample, any Error>) async {
        await answer(account, result)
        await monitor.settled(account)
    }

    func reply(_ account: MacQuotaAccount, used: Double = 20) async {
        await reply(account, .success(sample(account, used: used)))
    }

    // MARK: - Clock

    private func pause(_ seconds: TimeInterval) async throws {
        let (stream, wake) = AsyncStream<Void>.makeStream()
        pauses.append((time + seconds, wake))
        pauseCount += 1
        check()
        for await _ in stream { break }
        try Task.checkCancellation()
    }

    /// Moves the clock without waking the timer.
    func skip(_ seconds: TimeInterval) { time += seconds }

    /// Moves the clock past the next wake-up and waits until the timer has handled it and paused again.
    func advance(_ seconds: TimeInterval) async {
        let before = pauseCount
        time += seconds
        for pause in pauses where pause.due <= time { pause.wake.yield() }
        pauses.removeAll { $0.due <= time }
        await until { self.pauseCount > before }
    }

    // MARK: - Waiting

    func until(_ condition: @escaping @MainActor () -> Bool) async {
        if condition() { return }
        await withCheckedContinuation { watchers.append((condition, $0)) }
    }

    private func check() {
        var waiting = watchers
        waiting.removeAll { watcher in
            guard watcher.condition() else { return false }
            watcher.done.resume()
            return true
        }
        watchers = waiting
    }
}

// All values are synthetic. Nothing here touches files, processes or the real console.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct MacQuotaMonitorTests {
    // MARK: - Automatic

    @Test func savedAccountsLoadOnceAndImmediately() async {
        let rig = Rig()
        #expect(rig.show(.claudeMax).primary == "--")
        rig.configure([.claudeMax, .codex, .all])
        #expect(rig.isLoading(.claudeMax))
        #expect(rig.isLoading(.codex))
        #expect(!rig.isLoading(.claudePro))

        let changes = rig.changes
        for _ in 0..<5 { rig.configure([.claudeMax, .codex]) }
        #expect(rig.changes == changes)

        await rig.reply(.claudeMax, used: 20)
        await rig.reply(.codex, used: 41)
        rig.configure([.claudeMax, .codex])
        #expect(Set(rig.calls) == [.claudeMax, .codex])
        #expect(rig.calls.count == 2)
        #expect(rig.show(.claudeMax).primary == "5h 80%")
        #expect(rig.show(.codex).primary == "5h 59%")
        #expect(!rig.isLoading(.claudeMax))
    }

    @Test func redrawsEveryMinuteAndReadsEveryFive() async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        #expect(rig.show(.claudeMax).countdown == "3시간")
        for minute in 1...4 {
            let changes = rig.changes
            await rig.advance(60)
            #expect(rig.changes == changes + 1)
            #expect(!rig.isLoading(.claudeMax))
            #expect(rig.show(.claudeMax).countdown == "2시간 \(60 - minute)분")
        }
        await rig.advance(60)
        #expect(rig.isLoading(.claudeMax))
        await rig.reply(.claudeMax, used: 30)
        #expect(rig.show(.claudeMax).primary == "5h 70%")
        #expect(rig.calls.count == 2)
    }

    @Test func accountAddedBetweenRedrawsStaysOnItsOwnSchedule() async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        rig.skip(30)
        rig.configure([.claudeMax, .codex])
        await rig.reply(.codex)
        #expect(rig.calls == [.claudeMax, .codex])
        for _ in 0..<4 { await rig.advance(60) }
        #expect(!rig.isLoading(.claudeMax))
        await rig.advance(30)
        #expect(rig.isLoading(.claudeMax))
        #expect(!rig.isLoading(.codex))
        await rig.advance(30)
        #expect(rig.isLoading(.codex))
    }

    @Test func slowReadIsNotRepeated() async {
        let rig = Rig()
        rig.configure([.codex])
        await rig.until { rig.calls.count == 1 }
        await rig.advance(300)
        await rig.advance(60)
        #expect(rig.calls.count == 1)
        #expect(rig.isLoading(.codex))
        await rig.reply(.codex)
        #expect(rig.show(.codex).primary == "5h 80%")
    }

    // MARK: - Manual

    @Test func unlockedRequestReachesAllAccountsOnlyOnce() async {
        let rig = Rig()
        rig.configure([.codex])
        #expect(rig.monitor.request(.all, session: .unlocked))
        #expect(rig.monitor.request(.all, session: .unlocked))
        #expect(rig.monitor.request(.claudePro, session: .unlocked))
        #expect(rig.show(.all).countdown == "갱신 중")
        for account in MacQuotaAccount.allCases { await rig.reply(account) }
        #expect(rig.calls.count == 3)
        #expect(rig.show(.claudePro).primary == "5h 80%")

        // The request does not add an account to the automatic ones.
        await rig.advance(300)
        #expect(rig.isLoading(.codex))
        #expect(!rig.isLoading(.claudeMax))
        #expect(!rig.isLoading(.claudePro))
    }

    @Test func unlockedRequestWorksWithoutSavedDisplays() async {
        let rig = Rig()
        #expect(rig.monitor.request(.claudePro, session: .unlocked))
        await rig.reply(.claudePro)
        #expect(rig.calls == [.claudePro])
        #expect(rig.show(.claudePro).primary == "5h 80%")

        // The countdown still moves, but nothing is read again.
        let changes = rig.changes
        await rig.advance(600)
        #expect(rig.changes == changes + 1)
        #expect(!rig.isLoading(.claudePro))
    }

    @Test func requestPostponesTheAutomaticRead() async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        await rig.advance(240)
        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.reply(.claudeMax)
        await rig.advance(60)
        #expect(!rig.isLoading(.claudeMax))
        await rig.advance(240)
        #expect(rig.isLoading(.claudeMax))
    }

    @Test func lockedRequestStaysWithinTheAllowedAccounts() async {
        let rig = Rig()
        rig.configure([.codex], .locked)
        await rig.reply(.codex)
        #expect(!rig.monitor.request(.claudeMax, session: .locked))
        #expect(rig.monitor.request(.all, session: .locked))
        await rig.reply(.codex, used: 50)
        #expect(rig.calls == [.codex, .codex])
        #expect(rig.show(.codex).primary == "5h 50%")

        rig.configure([], .locked)
        #expect(!rig.monitor.request(.all, session: .locked))
        #expect(!rig.monitor.request(.codex, session: .locked))
    }

    @Test func requestNeedsAMatchingSession() {
        let rig = Rig()
        rig.configure([])
        // The accounts were configured for the unlocked screen, so they permit nothing while locked.
        rig.live = .locked
        #expect(!rig.monitor.request(.all, session: .locked))
        #expect(!rig.monitor.request(.all, session: .unlocked))
        rig.live = .unknown
        #expect(!rig.monitor.request(.all, session: .unknown))
        #expect(!rig.monitor.request(.all, session: .unlocked))
        #expect(!rig.isLoading(.all))
        #expect(rig.calls.isEmpty)
    }

    // MARK: - Session

    @Test func startWaitsForTheLiveConsole() async {
        let rig = Rig()
        rig.live = .locked
        rig.monitor.configure(accounts: [.codex], session: .unlocked)
        #expect(!rig.isLoading(.codex))
        await rig.advance(60)
        #expect(!rig.isLoading(.codex))
        rig.live = .unlocked
        await rig.advance(60)
        #expect(rig.isLoading(.codex))
        await rig.reply(.codex)
        #expect(rig.calls == [.codex])
    }

    @Test func consoleIsCheckedAgainRightBeforeReading() async {
        let rig = Rig()
        rig.configure([.codex])
        rig.live = .locked
        await rig.monitor.settled(.codex)
        #expect(rig.calls.isEmpty)
        #expect(!rig.isLoading(.codex))
    }

    @Test(arguments: [ConsoleSession.locked, .unknown])
    func resultIsDroppedIfTheConsoleChangedMeanwhile(state: ConsoleSession) async {
        let rig = Rig()
        rig.configure([.codex])
        await rig.until { rig.calls.count == 1 }
        rig.live = state
        await rig.reply(.codex)
        #expect(rig.show(.codex).primary == "--")
        #expect(!rig.isLoading(.codex))

        // The dropped read is made up for as soon as the console matches again.
        rig.configure([.codex])
        #expect(rig.isLoading(.codex))
        await rig.reply(.codex)
        #expect(rig.show(.codex).primary == "5h 80%")
    }

    @Test func lockingDropsRunningReadsAndRestartsOnlyAllowedOnes() async {
        let rig = Rig()
        rig.configure([.claudeMax, .codex])
        await rig.until { rig.calls.count == 2 }
        rig.configure([.codex], .locked)
        #expect(rig.isLoading(.codex))

        await rig.reply(.claudeMax)
        // The new read waits until the cancelled one has ended.
        #expect(rig.calls.count == 2)
        await rig.answer(.codex, .success(rig.sample(.codex, used: 99)))
        await rig.until { rig.calls.count == 3 }
        #expect(rig.show(.codex).primary == "--")
        await rig.reply(.codex)
        #expect(rig.calls.last == .codex)
        #expect(rig.show(.codex).primary == "5h 80%")

        rig.configure([.claudeMax, .codex])
        #expect(rig.show(.claudeMax).primary == "--")
        #expect(rig.isLoading(.claudeMax))
        #expect(!rig.isLoading(.codex))
    }

    @Test func lockedScreenShowsOnlyAllowedAccounts() async {
        let rig = Rig()
        rig.configure([.claudeMax, .codex])
        await rig.reply(.claudeMax)
        await rig.reply(.codex, used: 41)
        rig.configure([.codex], .locked)
        #expect(rig.show(.claudeMax).primary == "--")
        #expect(!rig.show(.claudeMax).detail.contains("%"))
        #expect(rig.show(.codex).primary == "5h 59%")
        #expect(rig.show(.all).primary == "1개 계정")
        #expect(!rig.show(.all).detail.contains("Claude"))

        // Recent values return without another read.
        rig.configure([.claudeMax, .codex])
        #expect(rig.show(.claudeMax).primary == "5h 80%")
        #expect(!rig.isLoading(.claudeMax))
        #expect(rig.calls.count == 2)
    }

    @Test func unknownSessionShowsAndReadsNothing() async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.until { rig.calls.count == 2 }
        rig.configure([.claudeMax], .unknown)
        await rig.reply(.claudeMax, used: 50)
        #expect(rig.show(.claudeMax).primary == "--")
        #expect(rig.show(.all).detail == "표시할 수 있는 계정 없음")

        rig.configure([.claudeMax])
        #expect(rig.show(.claudeMax).primary == "5h 80%")
        #expect(rig.isLoading(.claudeMax))
    }

    @Test func removedAccountDropsItsResult() async {
        let rig = Rig()
        rig.configure([.claudeMax, .codex])
        await rig.until { rig.calls.count == 2 }
        rig.configure([.codex])
        #expect(!rig.isLoading(.claudeMax))
        #expect(rig.isLoading(.codex))
        await rig.reply(.claudeMax)
        await rig.reply(.codex)
        #expect(rig.show(.claudeMax).primary == "--")
        #expect(rig.show(.codex).primary == "5h 80%")
        #expect(rig.calls.count == 2)
    }

    @Test func stopDropsEverythingUntilConfiguredAgain() async {
        let rig = Rig()
        rig.configure([.codex])
        await rig.until { rig.calls.count == 1 }
        let changes = rig.changes
        rig.monitor.stop()
        await rig.reply(.codex)
        #expect(rig.changes == changes)
        #expect(rig.show(.codex).primary == "--")

        rig.configure([.codex])
        #expect(rig.isLoading(.codex))
        await rig.reply(.codex)
        rig.monitor.stop()
        // Without waiting for the five minutes.
        rig.configure([.codex])
        #expect(rig.isLoading(.codex))
    }

    // MARK: - Results

    @Test(arguments: [MacQuotaError.invalidData, .unavailable, .timedOut, .cancelled, .rateLimited])
    func temporaryErrorKeepsTheMarkedValue(error: MacQuotaError) async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        await rig.advance(300)
        await rig.reply(.claudeMax, .failure(error))
        let kept = rig.show(.claudeMax)
        #expect(kept.primary == "5h 80%")
        #expect(kept.note?.hasSuffix("5분 전") == true)
        #expect(kept.detail.contains("최근 확인 실패"))
        #expect(rig.checks == [.claudeMax])

        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.reply(.claudeMax, used: 30)
        #expect(rig.show(.claudeMax).primary == "5h 70%")
        #expect(rig.show(.claudeMax).note == nil)
        // A success needs no check.
        #expect(rig.checks.count == 1)
    }

    @Test(arguments: [String?.none, "synthetic-two"])
    func temporaryErrorClearsTheValueOfAnUnverifiedLogin(login: String?) async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        rig.login = login
        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.reply(.claudeMax, .failure(MacQuotaError.unavailable))
        #expect(rig.checks == [.claudeMax])
        #expect(rig.show(.claudeMax).primary == "--")
        #expect(rig.show(.claudeMax).countdown == "정보 없음")
        #expect(!rig.show(.claudeMax).detail.contains("%"))

        // Signing back in does not bring it back without a new reading.
        rig.login = "synthetic-one"
        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.reply(.claudeMax, .failure(MacQuotaError.unavailable))
        #expect(rig.show(.claudeMax).primary == "--")
        #expect(rig.checks.count == 1)
    }

    @Test(arguments: [MacQuotaError.invalidData, .unavailable, .timedOut, .cancelled, .rateLimited])
    func codexFailureClearsItsValueWithoutACheck(error: MacQuotaError) async {
        let rig = Rig()
        rig.configure([.codex])
        await rig.reply(.codex)
        rig.monitor.request(.codex, session: .unlocked)
        await rig.reply(.codex, .failure(error))
        #expect(rig.show(.codex).primary == "--")
        #expect(!rig.show(.codex).detail.contains("%"))
        #expect(rig.checks.isEmpty)
        #expect(rig.calls.count == 2)
    }

    @Test func loginIsNotCheckedAfterTheConsoleChanged() async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.until { rig.calls.count == 2 }
        rig.live = .locked
        await rig.reply(.claudeMax, .failure(MacQuotaError.unavailable))
        #expect(rig.checks.isEmpty)
        rig.configure([.claudeMax])
        #expect(rig.isLoading(.claudeMax))
        #expect(rig.show(.claudeMax).primary == "--")
    }

    @Test func lockDuringTheCheckDropsTheValue() async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        rig.onCheck = { rig.configure([.claudeMax], .locked) }
        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.until { rig.calls.count == 2 }
        await rig.answer(.claudeMax, .failure(MacQuotaError.unavailable))
        // The read for the locked screen starts only after the cancelled one, including its check, has ended.
        await rig.until { rig.calls.count == 3 }
        #expect(rig.checks == [.claudeMax])
        #expect(rig.isLoading(.claudeMax))
        #expect(rig.show(.claudeMax).primary == "--")
        await rig.reply(.claudeMax, used: 30)
        #expect(rig.show(.claudeMax).primary == "5h 70%")
    }

    @Test(arguments: [MacQuotaError.notInstalled, .signedOut, .wrongAccount, .untrusted])
    func lostAccountClearsItsValue(error: MacQuotaError) async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.reply(.claudeMax, .failure(error))
        #expect(rig.show(.claudeMax).primary == "--")

        // A later temporary error must not bring it back.
        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.reply(.claudeMax, .failure(MacQuotaError.timedOut))
        #expect(rig.show(.claudeMax).primary == "--")
        #expect(rig.show(.claudeMax).countdown == "시간 초과")
        #expect(rig.checks.isEmpty)
    }

    @Test func failureStaysWithItsAccount() async {
        let rig = Rig()
        rig.configure([.claudeMax, .codex])
        await rig.reply(.codex, .failure(MacQuotaError.notInstalled))
        #expect(rig.isLoading(.claudeMax))
        await rig.reply(.claudeMax)
        #expect(rig.show(.claudeMax).primary == "5h 80%")
        #expect(rig.show(.claudeMax).note == nil)
        #expect(rig.show(.codex).countdown == "설치 필요")
    }

    @Test func foreignErrorsAreNotShown() async {
        struct Raw: Error, CustomStringConvertible { let description = "synthetic-path" }
        let rig = Rig()
        rig.configure([.codex])
        await rig.reply(.codex, .failure(Raw()))
        #expect(rig.show(.codex).countdown == "정보 없음")
        #expect(!rig.show(.codex).detail.contains("synthetic-path"))
    }

    @Test func rereadingTheCacheKeepsItsAge() async {
        let rig = Rig()
        let cached = rig.sample(.claudeMax)
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax, .success(cached))
        for _ in 0..<2 {
            await rig.advance(300)
            await rig.reply(.claudeMax, .success(cached))
        }
        #expect(rig.calls.count == 3)
        #expect(rig.show(.claudeMax).note == "10분 전 값")
    }

    @Test func onlySamplesOfTheRequestedAccountCount() async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax, .success(rig.sample(.claudePro)))
        #expect(rig.show(.claudeMax).primary == "--")
        #expect(rig.show(.claudeMax).countdown == "형식 오류")
        #expect(rig.show(.claudePro).primary == "--")
    }

    @Test func newLoginReplacesTheOldValue() async {
        let rig = Rig()
        rig.configure([.claudeMax])
        await rig.reply(.claudeMax)
        rig.monitor.request(.claudeMax, session: .unlocked)
        await rig.reply(.claudeMax, .success(rig.sample(.claudeMax, used: 90, identity: "synthetic-two")))
        #expect(rig.show(.claudeMax).primary == "5h 10%")
        #expect(!rig.show(.claudeMax).detail.contains("synthetic"))
        #expect(!rig.show(.all).detail.contains("synthetic"))
    }
}
