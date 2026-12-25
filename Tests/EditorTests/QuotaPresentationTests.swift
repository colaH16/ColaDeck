import Foundation
import Testing
@testable import ColaDeck

// All values are synthetic. `now` is 2026-12-25T14:46:40Z.
private let now = Date(timeIntervalSince1970: 1_798_210_000)
private let minute: TimeInterval = 60
private let hour: TimeInterval = 3600
private let day: TimeInterval = 86400

private func window(_ minutes: Int, used: Double, resetIn seconds: TimeInterval?) -> MacQuotaWindow {
    MacQuotaWindow(minutes: minutes, usedPercent: used, resetAt: seconds.map { now.addingTimeInterval($0) })
}

private let session = window(300, used: 20, resetIn: 3 * hour + 25 * minute)
private let weekly = window(10080, used: 16, resetIn: 4 * day + 2 * hour)

private func sample(
    _ windows: [MacQuotaWindow] = [session, weekly], account: MacQuotaAccount = .claudeMax, age: TimeInterval = 60
) -> MacQuotaSample {
    MacQuotaSample(
        account: account, identity: "synthetic-identity", measuredAt: now.addingTimeInterval(-age), windows: windows
    )
}

private func present(
    _ sample: MacQuotaSample?, account: MacQuotaAccount = .claudeMax, error: MacQuotaError? = nil,
    loading: Bool = false, at date: Date = now, note: String? = nil
) -> QuotaPresentation {
    .make(account: account, sample: sample, error: error, loading: loading, now: date, note: note)
}

struct QuotaPresentationTests {
    // MARK: - Windows

    @Test func shortWindowLeadsAndWeeklyFollows() {
        let result = present(sample())
        #expect(result.account == "Max")
        #expect(result.primary == "5h 80%")
        #expect(result.countdown == "3시간 25분")
        #expect(result.secondary == "주84% 4일")
        #expect(result.note == nil)
        #expect(result.detail.contains("Claude Max 사용량"))
        #expect(result.detail.contains("출처: Claude Code가 저장한 값"))
        #expect(result.detail.contains("5시간 한도: 80% 남음"))
        #expect(result.detail.contains("(3시간 25분 남음)"))
        #expect(result.detail.contains("주간 한도: 84% 남음"))
        #expect(result.detail.contains("(4일 2시간 남음)"))
        #expect(result.detail.contains("(1분 전)"))
        #expect(!result.detail.contains("synthetic-identity"))
    }

    @Test func singleWeeklyWindowIsPrimary() {
        let weekly = window(10080, used: 41, resetIn: 4 * day + 18 * hour)
        let result = present(sample([weekly], account: .codex), account: .codex)
        #expect(result.account == "Codex")
        #expect(result.primary == "주 59%")
        #expect(result.countdown == "4일 18시간")
        #expect(result.secondary == nil)
        #expect(result.detail.contains("출처: Codex CLI 조회"))
        #expect(!result.detail.contains("5시간"))
    }

    @Test func expiryAffectsOnlyItsOwnWindow() {
        let expired = present(sample([window(300, used: 20, resetIn: 0), weekly]))
        #expect(expired.primary == "5h --")
        #expect(expired.countdown == "갱신 대기")
        #expect(expired.secondary == "주84% 4일")
        #expect(expired.detail.contains("5시간 한도: 갱신 대기"))
        #expect(!expired.detail.contains("80%"))

        let other = present(sample([session, window(10080, used: 16, resetIn: -1)]))
        #expect(other.primary == "5h 80%")
        #expect(other.secondary == "주 대기")
        #expect(other.detail.contains("주간 한도: 갱신 대기"))
    }

    @Test func missingResetKeepsPercent() {
        let result = present(sample([window(300, used: 20, resetIn: nil), window(10080, used: 0, resetIn: nil)]))
        #expect(result.primary == "5h 80%")
        #expect(result.countdown == "초기화 미정")
        #expect(result.secondary == "주100%미정")
        #expect(result.detail.contains("80% 남음, 초기화 미정"))
    }

    @Test func missingResetHidesPercentOneLengthAfterMeasurement() {
        let kept = sample([window(300, used: 20, resetIn: nil), window(10080, used: 16, resetIn: nil)], age: 0)

        let before = present(kept, at: now.addingTimeInterval(5 * hour - 1))
        #expect(before.primary == "5h 80%")
        #expect(before.countdown == "초기화 미정")
        #expect(before.detail.contains("5시간 한도: 80% 남음, 초기화 미정"))

        let after = present(kept, at: now.addingTimeInterval(5 * hour))
        #expect(after.primary == "5h --")
        #expect(after.countdown == "갱신 대기")
        #expect(after.secondary == "주84% 미정")
        #expect(after.detail.contains("5시간 한도: 갱신 대기 (초기화 시각 알 수 없음)"))
        #expect(after.detail.contains("주간 한도: 84% 남음, 초기화 미정"))
        #expect(!after.detail.contains("80%"))

        #expect(present(kept, at: now.addingTimeInterval(7 * day - 1)).secondary == "주84% 미정")
        let last = present(kept, at: now.addingTimeInterval(7 * day))
        #expect(last.secondary == "주 대기")
        #expect(last.detail.contains("주간 한도: 갱신 대기 (초기화 시각 알 수 없음)"))
        #expect(!last.detail.contains("%"))
    }

    @Test func missingResetWithoutUsableBoundHidesPercent() {
        for length in [Int.min, -1, 0] {
            let result = present(sample([window(length, used: 20, resetIn: nil)]))
            #expect(result.primary == "한도 --")
            #expect(result.countdown == "갱신 대기")
            #expect(!result.detail.contains("%"))
        }
        for age in [TimeInterval.nan, .infinity, -.infinity] {
            let result = present(sample([window(300, used: 20, resetIn: nil)], age: age))
            #expect(result.primary == "5h --")
            #expect(!result.detail.contains("%"))
        }
        #expect(present(sample([window(.max, used: 20, resetIn: nil)])).primary == "한도 80%")
    }

    // MARK: - Clock

    @Test(arguments: [
        (1, "1분"), (60, "1분"), (61, "2분"), (3540, "59분"), (3541, "1시간"), (3600, "1시간"), (3601, "1시간 1분"),
        (86340, "23시간 59분"), (86341, "1일"), (86400, "1일"), (90000, "1일 1시간")
    ] as [(TimeInterval, String)])
    func countdownRoundsUpToTheMinute(seconds: TimeInterval, expected: String) {
        #expect(present(sample([window(300, used: 20, resetIn: seconds)])).countdown == expected)
    }

    @Test func countdownFollowsTheClockNotTheSample() {
        let kept = sample()
        #expect(present(kept, at: now.addingTimeInterval(59)).countdown == "3시간 25분")
        #expect(present(kept, at: now.addingTimeInterval(60)).countdown == "3시간 24분")
        #expect(present(kept, at: now.addingTimeInterval(3 * hour + 25 * minute - 1)).countdown == "1분")
        #expect(present(kept, at: now.addingTimeInterval(3 * hour + 25 * minute)).countdown == "갱신 대기")
    }

    @Test func clockUsesTheGivenTimeZone() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let seoul = try #require(TimeZone(secondsFromGMT: 9 * 3600))
        #expect(QuotaPresentation.clockText(now, in: utc) == "2026년 12월 25일 14:46")
        #expect(QuotaPresentation.clockText(now, in: seoul) == "2026년 12월 25일 23:46")
        for seconds in [Double.nan, .infinity, -.infinity, 1e300] {
            #expect(QuotaPresentation.clockText(Date(timeIntervalSince1970: seconds), in: utc) == "알 수 없음")
        }
    }

    // MARK: - Percent

    @Test(arguments: [
        (0, "100%"), (0.01, "99.9%"), (0.4, "99.6%"), (19.9, "80.1%"), (41.3, "58.7%"),
        (15.04, "85%"), (99.99, "0.1%"), (100, "0%")
    ] as [(Double, String)])
    func percentKeepsTenthsWithoutFalseExtremes(used: Double, expected: String) {
        #expect(present(sample([window(300, used: used, resetIn: hour)])).primary == "5h \(expected)")
    }

    @Test(arguments: [
        (15.5, 4 * day, "주85% 4일"), (90.5, 4 * day, "주9.5% 4일"), (15.5, 23 * hour, "주85% 23h"),
        (0.2, 6 * day, "주99% 6일"), (16, 59 * minute, "주84% 59m"), (0, 6 * day, "주100% 6일")
    ] as [(Double, TimeInterval, String)])
    func secondaryDropsTenthsOnlyWhenTooWide(used: Double, seconds: TimeInterval, expected: String) {
        let result = present(sample([session, window(10080, used: used, resetIn: seconds)]))
        #expect(result.secondary == expected)
    }

    @Test(arguments: [Double.nan, .infinity, -1, 101])
    func invalidPercentIsNotShown(used: Double) {
        let result = present(sample([window(300, used: used, resetIn: hour), window(10080, used: used, resetIn: day)]))
        #expect(result.primary == "5h --")
        #expect(result.secondary == "주 --")
        #expect(!result.detail.contains("%"))
    }

    // MARK: - Missing values

    @Test func missingSampleShowsNoNumbers() {
        let idle = present(nil)
        #expect(idle.primary == "--")
        #expect(idle.countdown == "측정값 없음")
        #expect(idle.secondary == nil)
        #expect(idle.note == nil)
        #expect(!idle.detail.contains("%"))
        #expect(present(nil, loading: true).countdown == "불러오는 중")

        let retrying = present(nil, error: .timedOut, loading: true)
        #expect(retrying.countdown == "시간 초과")
        #expect(retrying.note == "갱신 중")
    }

    @Test func unusableSamplesAreDropped() {
        #expect(present(sample(account: .claudePro)) == present(nil))
        #expect(present(sample([])) == present(nil))
        for error in [MacQuotaError.signedOut, .wrongAccount] {
            #expect(present(sample(), error: error) == present(nil, error: error))
        }
    }

    @Test(arguments: [
        (.notInstalled, "프로필 없음"), (.signedOut, "로그인 필요"), (.wrongAccount, "계정 불일치"),
        (.invalidData, "형식 오류"), (.unavailable, "정보 없음"), (.timedOut, "시간 초과"),
        (.cancelled, "취소됨"), (.rateLimited, "요청 제한"), (.untrusted, "신뢰 확인 실패")
    ] as [(MacQuotaError, String)])
    func errorsHaveShortTitles(error: MacQuotaError, expected: String) {
        let result = present(nil, error: error)
        #expect(result.primary == "--")
        #expect(result.countdown == expected)
        #expect(result.detail.contains("최근 확인 실패: \(expected)"))
    }

    @Test func missingCodexNeedsInstall() {
        #expect(present(nil, account: .codex, error: .notInstalled).countdown == "설치 필요")
    }

    // MARK: - Age and status

    @Test func becomesStaleTenMinutesAfterMeasurement() {
        let fresh = present(sample(age: 599))
        #expect(fresh.note == nil)
        #expect(!fresh.detail.contains("오래된 값"))

        let stale = present(sample(age: 600))
        #expect(stale.note == "10분 전 값")
        #expect(stale.primary == "5h 80%")
        #expect(stale.detail.contains("오래된 값"))
        #expect(present(sample(age: 5 * hour)).note == "5시간 전 값")
        #expect(present(sample(age: 3 * day)).note == "3일 전 값")
    }

    @Test func rereadingTheSameMeasurementDoesNotRefreshIt() {
        #expect(present(sample(age: 0)).note == nil)
        #expect(present(sample(age: 0), at: now.addingTimeInterval(660)).note == "11분 전 값")
    }

    @Test func staleAgeSurvivesLoadingAndFailure() {
        let old = sample(age: 720)
        #expect(present(old, loading: true).note == "↻ 12분 전")
        #expect(present(old, error: .unavailable).note == "오류 12분 전")
        #expect(present(old, error: .timedOut).note == "지연 12분 전")
        #expect(present(old, error: .rateLimited).note == "제한 12분 전")
        let both = present(old, error: .unavailable, loading: true)
        #expect(both.note == "↻ 12분 전")
        #expect(both.detail.contains("최근 확인 실패: 정보 없음"))
        #expect(both.detail.contains("사용량 확인 중"))
        #expect(both.detail.contains("오래된 값"))
    }

    @Test func freshValuesShowStatus() {
        #expect(present(sample(), loading: true).note == "갱신 중")
        #expect(present(sample(), error: .cancelled).note == "취소 1분 전")
        #expect(present(sample(age: 30), error: .invalidData).note == "오류 방금")
    }

    @Test func callerNoteNeverHidesTheAge() {
        #expect(present(sample(), note: " 갱신\n완료 ").note == "갱신 완료")
        #expect(present(sample(), note: "  ").note == nil)
        #expect(present(sample(age: 720), note: "대기").note == "대기 12분 전")

        let long = present(sample(age: 720), note: "잠시 후 다시 시도")
        #expect(long.note == "12분 전 값")
        #expect(long.detail.contains("안내: 잠시 후 다시 시도"))
        #expect(present(sample(), note: "잠시 후 다시 시도").note == "잠시 후 다시…")
    }

    @Test func measurementFromTheFutureIsMarked() {
        #expect(present(sample(age: -60)).note == nil)
        #expect(present(sample(age: -61)).note == "시각 미상 값")
    }

    // MARK: - Limits

    @Test func unusualLengthsStayHonest() {
        #expect(present(sample([window(1440, used: 20, resetIn: hour)])).primary == "1d 80%")
        #expect(present(sample([window(90, used: 20, resetIn: hour)])).primary == "90m 80%")
        let odd = present(sample([window(1441, used: 20, resetIn: hour)]))
        #expect(odd.primary == "한도 80%")
        #expect(odd.detail.contains("1441분 한도"))
    }

    @Test func absurdValuesStayWithinTheKey() {
        let lengths = [Int.min, -1, 0, 1, 300, 10080, 43200, Int.max]
        let resets: [TimeInterval?] = [nil, .nan, .infinity, -.infinity, 1e300, -1e300, 1, 1000 * day]
        let ages: [TimeInterval] = [0, 600, 23 * hour, 1e300, -1e300, .nan, .infinity]
        let states: [(MacQuotaError?, Bool)] = [(nil, false), (nil, true), (.unavailable, false)]
        for length in lengths {
            for reset in resets {
                for age in ages {
                    let item = window(length, used: 0, resetIn: reset)
                    for (error, loading) in states {
                        let result = present(sample([item, item], age: age), error: error, loading: loading)
                        #expect(QuotaPresentation.columns(result.primary) <= 16)
                        #expect(QuotaPresentation.columns(result.countdown) <= 16)
                        #expect(QuotaPresentation.columns(result.secondary ?? "") <= QuotaPresentation.secondaryColumns)
                        #expect(QuotaPresentation.columns(result.note ?? "") <= QuotaPresentation.noteColumns)
                    }
                }
            }
        }
        #expect(present(sample([window(300, used: 0, resetIn: 1000 * day)])).countdown == "999일+")
        #expect(present(sample([window(300, used: 0, resetIn: .nan)])).countdown == "초기화 미정")
    }
}
