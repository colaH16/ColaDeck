import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// The rules of the AI usage sheet against a fake coordinator. Never reads an account, the console or a server.
@MainActor
struct QuotaSettingsTests {
    private enum Call: Equatable {
        case select(QuotaSource, QuotaTarget), request(QuotaTarget, ConsoleSession)
        case compare(QuotaTarget), confirm(QuotaTarget), unlink(QuotaTarget)
    }

    @MainActor
    private final class FakeQuota: QuotaControlling {
        var calls: [Call] = []
        var accepts = true
        var console = ConsoleSession.unlocked
        var server: UUID? = UUID()
        var chosen = QuotaSource.mac
        var canConfirm = true
        var mac: MacQuotaSample? = FakeQuota.sample("mac")
        var ha: MacQuotaSample? = FakeQuota.sample("ha")

        static func sample(_ identity: String, at time: TimeInterval = 1_800_000_000,
                           used: Double = 20) -> MacQuotaSample {
            MacQuotaSample(account: .claudeMax, identity: identity, measuredAt: Date(timeIntervalSince1970: time),
                           windows: [MacQuotaWindow(minutes: 300, usedPercent: used, resetAt: nil)])
        }

        func status(_ target: QuotaTarget) -> QuotaStatus {
            QuotaStatus(mac: QuotaReading(sample: mac), ha: QuotaReading(sample: ha),
                        selected: QuotaReading(sample: mac), effective: .mac, paired: false,
                        canConfirm: canConfirm, message: nil)
        }

        func source(_ target: QuotaTarget) -> QuotaSource { chosen }

        func select(_ source: QuotaSource, for target: QuotaTarget) -> Bool { record(.select(source, target)) }
        func request(_ target: QuotaTarget, session: ConsoleSession) -> Bool { record(.request(target, session)) }
        func compare(_ target: QuotaTarget) -> Bool { record(.compare(target)) }
        func confirm(_ target: QuotaTarget) -> Bool { record(.confirm(target)) }
        func unlink(_ target: QuotaTarget) { _ = record(.unlink(target)) }

        private func record(_ call: Call) -> Bool {
            calls.append(call)
            return accepts
        }
    }

    private func open(_ quota: FakeQuota) -> QuotaSettingsSession {
        QuotaSettingsSession(quota: quota, server: { quota.server }, console: { quota.console })
    }

    @Test func openingAndSwitchingAccountsReadsNothing() {
        let quota = FakeQuota()
        let session = open(quota)
        for target in QuotaSettingsSession.accounts { session.target = target }
        #expect(quota.calls.isEmpty && session.notice == nil && session.review == nil)
        #expect(Set(QuotaSettingsSession.accounts) == Set(QuotaTarget.allCases).subtracting([.all]))
    }

    @Test func actionsApplyToTheShownAccountOnly() {
        let quota = FakeQuota()
        let session = open(quota)
        session.target = .codex
        session.select(.mac) // Already chosen.
        session.select(.ha)
        session.refresh()
        session.compare()
        session.unlink()
        #expect(quota.calls == [.select(.ha, .codex), .request(.codex, .unlocked), .compare(.codex), .unlink(.codex)])
    }

    @Test func nothingRunsUnlessUnlocked() throws {
        for console in [ConsoleSession.locked, .unknown] {
            let quota = FakeQuota()
            let session = open(quota)
            session.askToConfirm()
            let review = try #require(session.review)
            quota.console = console
            session.confirm(review)
            session.select(.automatic)
            session.refresh()
            session.compare()
            session.unlink()
            session.askToConfirm()
            #expect(quota.calls.isEmpty && session.review == nil)
            #expect(session.notice?.kind == .warning)
        }
    }

    @Test func refusedActionsAreReported() {
        let quota = FakeQuota()
        quota.accepts = false
        let session = open(quota)
        for action in [{ session.select(.ha) }, { session.refresh() }, { session.compare() }] {
            session.target = .codex
            session.target = .claudeMax
            #expect(session.notice == nil) // Switching accounts clears the last one.
            action()
            #expect(session.notice?.kind == .warning)
        }
    }

    // MARK: Confirmation

    @Test func onlyAnAnswerConfirmsThePair() throws {
        let quota = FakeQuota()
        let session = open(quota)
        session.askToConfirm()
        let review = try #require(session.review)
        #expect(quota.calls.isEmpty)
        session.cancelReview() // The alert may be dismissed before its button acts.
        #expect(quota.calls.isEmpty)
        session.confirm(review)
        #expect(quota.calls == [.confirm(.claudeMax)] && session.notice?.kind == .success)
    }

    @Test func incompletePairCannotBeAskedAbout() {
        let changes: [(FakeQuota) -> Void] = [
            { $0.canConfirm = false }, { $0.mac = nil }, { $0.ha = nil }, { $0.server = nil }
        ]
        for change in changes {
            let quota = FakeQuota()
            change(quota)
            let session = open(quota)
            session.askToConfirm()
            #expect(session.review == nil && session.notice?.kind == .warning)
        }
    }

    @Test func answerForAnotherStateIsDropped() throws {
        let changes: [(FakeQuota) -> Void] = [
            { $0.mac = FakeQuota.sample("other") },
            { $0.ha = FakeQuota.sample("other") },
            { $0.ha = FakeQuota.sample("ha", at: 1_800_000_060) },
            { $0.mac = FakeQuota.sample("mac", used: 21) },
            { $0.server = UUID() },
            { $0.server = nil },
            { $0.ha = nil },
            { $0.canConfirm = false }
        ]
        for change in changes {
            let quota = FakeQuota()
            let session = open(quota)
            session.askToConfirm()
            let review = try #require(session.review)
            change(quota)
            session.confirm(review)
            #expect(quota.calls.isEmpty && session.review == nil)
            #expect(session.notice?.kind == .warning)
        }
    }

    @Test func answerForAnotherAccountIsDropped() throws {
        let quota = FakeQuota()
        let session = open(quota)
        session.askToConfirm()
        let review = try #require(session.review)
        session.target = .claudePro
        #expect(session.review == nil)
        session.confirm(review)
        #expect(quota.calls.isEmpty && session.notice?.kind == .warning)
    }

    @Test func refusedConfirmationIsNotReportedAsSuccess() throws {
        let quota = FakeQuota()
        let session = open(quota)
        session.askToConfirm()
        let review = try #require(session.review)
        quota.accepts = false
        session.confirm(review)
        #expect(quota.calls == [.confirm(.claudeMax)] && session.notice?.kind == .warning)
    }

    // MARK: Text

    @Test func guidanceDoesNotClaimOneSourceForEveryKey() {
        for target in QuotaTarget.allCases {
            #expect(!target.sourceHelp.contains("CLI") && !target.sourceHelp.contains("Claude Code"))
        }
        #expect(Set(QuotaSource.allCases.map(\.settingsTitle)).count == QuotaSource.allCases.count)
        #expect(QuotaSource.mac.settingsHelp(.codex) != QuotaSource.mac.settingsHelp(.claudeMax))
    }

    @Test func homeAssistantHelpPromisesOnlyStoredValues() {
        for target in QuotaSettingsSession.accounts {
            let help = QuotaSource.ha.settingsHelp(target)
            #expect(help.contains("저장된 값을 읽기만 합니다"))
            #expect(help.contains("새 수집을 요청하지 않으며"))
        }
    }

    @Test func pausedAutomaticMessageIsNotRepeatedInTheKeySummary() {
        for message in ["계정 확인 필요", "변경됨, 재확인", "계정 불일치"] {
            let status = QuotaStatus(mac: QuotaReading(), ha: QuotaReading(), selected: QuotaReading(),
                                     effective: nil, paired: false, canConfirm: false, message: message)
            let shown = QuotaPresentation.make(target: .claudeMax, reading: status.selected, source: status.effective,
                                               message: status.message, now: Date(timeIntervalSince1970: 1_800_000_000))
            #expect(shown.note == message) // The key itself still says why.
            #expect(QuotaSettings.keySummary(shown, status: status) == "-- · 확인 필요")
        }
    }

    @Test func keySummaryKeepsTheNoteOfAShownValue() throws {
        let reading = QuotaReading(sample: FakeQuota.sample("mac"))
        let status = QuotaStatus(mac: reading, ha: QuotaReading(), selected: reading,
                                 effective: .mac, paired: true, canConfirm: false, message: nil)
        let shown = QuotaPresentation.make(target: .claudeMax, reading: reading, source: .mac, message: nil,
                                           now: Date(timeIntervalSince1970: 1_800_000_000 + 20 * 60))
        let note = try #require(shown.note)
        #expect(QuotaSettings.keySummary(shown, status: status).hasSuffix(" · \(note)"))
    }
}
