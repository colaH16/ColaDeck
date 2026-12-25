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

    // MARK: Pairing question

    /// 2026-12-25 14:46 UTC, 23:46 in Seoul.
    private let now = Date(timeIntervalSince1970: 1_798_209_960)
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let seoul = TimeZone(secondsFromGMT: 9 * 3600)!
    private let server = UUID()

    /// `resetIn` is in seconds from `now`.
    private func window(_ minutes: Int, used: Double = 20, resetIn: TimeInterval?) -> MacQuotaWindow {
        MacQuotaWindow(minutes: minutes, usedPercent: used, resetAt: resetIn.map { now.addingTimeInterval($0) })
    }

    private func question(
        mac: [MacQuotaWindow], macAge: TimeInterval = 60, ha: [MacQuotaWindow], haAge: TimeInterval = 60,
        at time: Date? = nil, in timeZone: TimeZone? = nil
    ) throws -> String {
        func reading(_ identity: String, _ windows: [MacQuotaWindow], _ age: TimeInterval) -> QuotaReading {
            QuotaReading(sample: MacQuotaSample(account: .claudeMax, identity: identity,
                                                measuredAt: now.addingTimeInterval(-age), windows: windows))
        }
        let local = reading("private-mac-digest", mac, macAge)
        let status = QuotaStatus(mac: local, ha: reading("private-ha-digest", ha, haAge), selected: local,
                                 effective: .mac, paired: false, canConfirm: true, message: nil)
        let review = try #require(QuotaPairReview(.claudeMax, status: status, server: server))
        return QuotaSettings.question(review, now: time ?? now, timeZone: timeZone ?? seoul)
    }

    /// The lines below the heading of each source.
    private func sides(_ text: String) throws -> (mac: [String], ha: [String]) {
        let blocks = text.components(separatedBy: "\n\n").map { $0.components(separatedBy: "\n") }
        try #require(blocks.count == 4)
        #expect(blocks[1].first == "Mac" && blocks[2].first == "Home Assistant")
        return (Array(blocks[1].dropFirst()), Array(blocks[2].dropFirst()))
    }

    @Test func pairingQuestionListsBothSourcesInTheSameOrder() throws {
        let text = try question(
            mac: [window(300, used: 44.8, resetIn: 12_240), window(10080, used: 20, resetIn: 5 * 86400)],
            macAge: 3 * 60,
            ha: [window(10080, used: 20.5, resetIn: 5 * 86400), window(300, used: 45, resetIn: 12_240)],
            haAge: 14 * 60
        )
        #expect(text == """
        Claude Max 남은 사용량

        Mac
        5시간 잔여  55.2%
        5시간 초기화  12/26 03:10
        주간 잔여  80%
        주간 초기화  12/30 23:46
        측정: 12/25 23:43 (3분 전)

        Home Assistant
        5시간 잔여  55%
        5시간 초기화  12/26 03:10
        주간 잔여  79.5%
        주간 초기화  12/30 23:46
        측정: 12/25 23:32 (14분 전)

        사용량이 비슷해도 다른 계정일 수 있습니다. 양쪽에 같은 계정으로 로그인했는지 직접 확인한 경우에만 계속하세요.
        """)
    }

    @Test func pairingQuestionUsesOneTimeZoneAndAddsTheYearOnlyWhenItDiffers() throws {
        // 2026-12-31 20:00 UTC is already the next year in Seoul.
        let weekly = [window(10080, resetIn: 537_240)]
        for (timeZone, reset, measured) in [(utc, "12/31 20:00", "12/25 14:45"),
                                            (seoul, "2027/01/01 05:00", "12/25 23:45")] {
            let shown = try sides(question(mac: weekly, ha: weekly, in: timeZone))
            #expect(shown.mac == ["주간 잔여  80%", "주간 초기화  \(reset)", "측정: \(measured) (1분 전)"])
            #expect(shown.ha == shown.mac)
        }
        let later = try question(mac: weekly, ha: weekly, at: now.addingTimeInterval(8 * 86400))
        #expect(later.contains("측정: 2026/12/25 23:45"))
    }

    @Test func pairingQuestionWarnsPerSourceAboutOldValues() throws {
        let windows = [window(300, resetIn: 3600)]
        let warning = "오래된 값: 현재와 다를 수 있음"
        for (minutes, mac, ha) in [(9.0, false, false), (10.0, true, false),
                                   (14.0, true, false), (15.0, true, true)] {
            let shown = try sides(question(mac: windows, macAge: minutes * 60, ha: windows, haAge: minutes * 60))
            #expect((shown.mac.last == warning) == mac && (shown.ha.last == warning) == ha)
            #expect(shown.mac.prefix(2) == ["5시간 잔여  80%", "5시간 초기화  12/26 00:46"])
            #expect(shown.ha.prefix(2) == shown.mac.prefix(2))
        }
    }

    @Test func pairingQuestionShowsTwoLinesForEachProvidedWindowOnly() throws {
        let shown = try sides(question(
            mac: [window(300, resetIn: 3600), window(10080, resetIn: 86400)],
            ha: [window(10080, resetIn: 86400), window(1440, resetIn: 7200), window(90, resetIn: 60)]
        ))
        for (lines, lengths) in [(shown.mac, ["5시간", "주간"]), (shown.ha, ["90분", "1일", "주간"])] {
            // The last line is the measurement time. Two spaces separate each name from its one value.
            let fields = lines.dropLast().map { $0.components(separatedBy: "  ") }
            #expect(fields.map { $0[0] } == lengths.flatMap { ["\($0) 잔여", "\($0) 초기화"] })
            #expect(fields.allSatisfy { $0.count == 2 && $0[1].contains("%") == $0[0].hasSuffix("잔여") })
            #expect(lines.last?.hasPrefix("측정: ") == true)
        }
        #expect(try sides(question(mac: [], ha: [window(300, resetIn: 3600)])).mac == ["측정값 없음"])
    }

    @Test func pairingQuestionKeepsMissingAndExpiredResetsApart() throws {
        let shown = try sides(question(
            mac: [window(300, resetIn: -60), window(10080, resetIn: nil)],
            ha: [window(300, resetIn: nil), window(10080, used: .nan, resetIn: 86400)], haAge: 6 * 3600
        ))
        #expect(shown.mac.prefix(4) == ["5시간 잔여  갱신 대기", "5시간 초기화  12/25 23:45 지남",
                                        "주간 잔여  80%", "주간 초기화  미정"])
        // Without a reset time, a value older than its own window is not current either.
        #expect(shown.ha.prefix(4) == ["5시간 잔여  갱신 대기", "5시간 초기화  미정",
                                       "주간 잔여  사용량 확인 불가", "주간 초기화  12/26 23:46"])
    }

    @Test func pairingQuestionIsShortAndHidesPrivateIdentifiers() throws {
        let windows = [window(300, used: 44.8, resetIn: 3600), window(10080, used: 44.8, resetIn: 7 * 86400)]
        let text = try question(mac: windows, macAge: 3600, ha: windows, haAge: 3600)
        #expect(!text.contains("digest") && !text.contains(server.uuidString))
        for line in text.components(separatedBy: "\n").dropLast() { // The caution is a paragraph and may wrap.
            #expect(QuotaPresentation.columns(line) <= 30)
        }
    }
}
