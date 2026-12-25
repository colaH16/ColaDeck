import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// All values are synthetic. `now` is 2026-12-25T14:46:40Z.
private let now = Date(timeIntervalSince1970: 1_798_210_000)
private let hour: TimeInterval = 3600
private let day: TimeInterval = 86400

private func sample(_ account: MacQuotaAccount = .claudeMax, age: TimeInterval = 60) -> MacQuotaSample {
    MacQuotaSample(
        account: account, identity: "synthetic-identity", measuredAt: now.addingTimeInterval(-age),
        windows: [
            MacQuotaWindow(minutes: 300, usedPercent: 20, resetAt: now.addingTimeInterval(3 * hour + 25 * 60)),
            MacQuotaWindow(minutes: 10080, usedPercent: 16, resetAt: now.addingTimeInterval(4 * day + 2 * hour))
        ]
    )
}

private func present(
    _ sample: MacQuotaSample?, target: QuotaTarget = .claudeMax, from source: QuotaSource?,
    error: MacQuotaError? = nil, loading: Bool = false, message: String? = nil
) -> QuotaPresentation {
    .make(target: target, reading: QuotaReading(sample: sample, error: error, loading: loading),
          source: source, message: message, now: now)
}

private func text(_ result: QuotaPresentation) -> String {
    [result.account, result.primary, result.countdown, result.secondary, result.note, result.detail]
        .compactMap { $0 }.joined(separator: "\n")
}

struct QuotaSourcePresentationTests {
    // MARK: - Definite source

    @Test(arguments: [
        (.claudeMax, .claudeMax, "Max"), (.claudePro, .claudePro, "Pro"), (.codex, .codex, "Codex")
    ] as [(QuotaTarget, MacQuotaAccount, String)])
    func bothSourcesShowTheSameKey(target: QuotaTarget, account: MacQuotaAccount, name: String) {
        for source in [QuotaSource.mac, .ha] {
            let result = present(sample(account), target: target, from: source)
            #expect(result.account == name)
            #expect(result.primary == "5h 80%")
            #expect(result.countdown == "3시간 25분")
            #expect(result.secondary == "주84% 4일")
            #expect(result.note == nil)
            #expect(result.detail.contains("(1분 전)"))
            #expect(!text(result).contains("synthetic-identity"))
        }
    }

    @Test func detailNamesTheSource() {
        #expect(present(sample(), from: .mac).detail.contains("출처: Mac (Claude Code가 저장한 값)"))
        #expect(present(sample(.codex), target: .codex, from: .mac).detail.contains("출처: Mac (Codex CLI 조회)"))
        let accounts: [(QuotaTarget, MacQuotaAccount)] = [(.claudeMax, .claudeMax), (.codex, .codex)]
        for (target, account) in accounts {
            for value in [sample(account), nil] {
                let detail = present(value, target: target, from: .ha).detail
                #expect(detail.contains("출처: Home Assistant (저장된 측정값)"))
                #expect(!detail.contains("Claude Code"))
                #expect(!detail.contains("CLI"))
            }
        }
    }

    @Test func homeAssistantBecomesStaleLater() {
        #expect(present(sample(age: 599), from: .mac).note == nil)
        #expect(present(sample(age: 600), from: .mac).note == "10분 전 값")

        let fresh = present(sample(age: 899), from: .ha)
        #expect(fresh.note == nil)
        #expect(fresh.detail.contains("(14분 전)"))
        #expect(!fresh.detail.contains("오래된 값"))

        let stale = present(sample(age: 900), from: .ha)
        #expect(stale.note == "15분 전 값")
        #expect(stale.primary == "5h 80%")
        #expect(stale.detail.contains("오래된 값"))
        #expect(present(sample(age: -61), from: .ha).note == "시각 미상 값")
    }

    @Test func statusAndMessageKeepTheAge() {
        for source in [QuotaSource.mac, .ha] {
            #expect(present(sample(), from: source, loading: true).note == "갱신 중")
            #expect(present(sample(), from: source, error: .timedOut).note == "지연 1분 전")
            #expect(present(sample(age: 1200), from: source, message: " 대기\n").note == "대기 20분 전")
            #expect(present(sample(), from: source, message: "다른 쪽 연결 끊김").detail.contains("안내: 다른 쪽 연결 끊김"))
        }
    }

    @Test func missingValuesDependOnTheSource() {
        #expect(present(nil, from: .mac, error: .notInstalled).countdown == "프로필 없음")
        #expect(present(nil, target: .codex, from: .mac, error: .notInstalled).countdown == "설치 필요")
        for target in [QuotaTarget.claudeMax, .codex] {
            let result = present(nil, target: target, from: .ha, error: .notInstalled)
            #expect(result.countdown == "센서 없음")
            #expect(result.detail.contains("최근 확인 실패: 센서 없음"))
        }
        for source in [QuotaSource.mac, .ha] {
            #expect(present(nil, from: source).countdown == "측정값 없음")
            #expect(present(nil, from: source, loading: true).countdown == "불러오는 중")
        }
    }

    @Test func unusableSamplesAreDropped() {
        for source in [QuotaSource.mac, .ha] {
            #expect(present(sample(.claudePro), from: source) == present(nil, from: source))
            for error in [MacQuotaError.signedOut, .wrongAccount] {
                #expect(present(sample(), from: source, error: error) == present(nil, from: source, error: error))
            }
        }
    }

    // MARK: - No definite source

    /// `.automatic` says how to choose, not what was chosen.
    @Test(arguments: [nil, .automatic] as [QuotaSource?])
    func undecidedSourceNeverShowsUsage(source: QuotaSource?) {
        for message in [nil, "같은 계정인지 확인하세요"] {
            for error in [nil, MacQuotaError.timedOut] {
                for loading in [false, true] {
                    let result = present(sample(), from: source, error: error, loading: loading, message: message)
                    #expect(result == present(nil, from: source, error: error, loading: loading, message: message))
                    #expect(result.account == "Max")
                    #expect(result.primary == "--")
                    #expect(result.secondary == nil)
                    #expect(!text(result).contains("%"))
                    #expect(!text(result).contains("synthetic-identity"))
                    #expect(!result.detail.contains("측정:"))
                    #expect(result.detail.contains("출처: 정해지지 않음"))
                }
            }
        }
    }

    @Test func pendingConfirmationComesBeforeOtherStatus() {
        let message = "Mac과 Home Assistant가 같은 계정인지 확인하세요"
        let result = present(sample(), from: nil, error: .timedOut, loading: true, message: message)
        #expect(result.countdown == "확인 필요")
        #expect(QuotaPresentation.columns(result.note ?? "") <= QuotaPresentation.noteColumns)
        #expect(result.detail.contains("사용량 표시 안 함"))
        #expect(result.detail.contains("안내: \(message)"))
        #expect(result.detail.contains("최근 확인 실패: 시간 초과"))
        #expect(result.detail.contains("사용량 확인 중"))
        #expect(present(nil, from: nil, message: "계정 바뀜").note == "계정 바뀜")
    }

    @Test func undecidedWithoutMessageShowsPlainStatus() {
        #expect(present(sample(), from: nil).countdown == "측정값 없음")
        #expect(present(sample(), from: nil, message: " \n").countdown == "측정값 없음")
        #expect(present(sample(), from: nil, loading: true).countdown == "불러오는 중")
        #expect(present(sample(), from: nil, error: .rateLimited).countdown == "요청 제한")
    }

    @Test func allAccountsNeverShowOneAccountsUsage() {
        for source in [QuotaSource.mac, .ha, .automatic] {
            let result = present(sample(), target: .all, from: source)
            #expect(result.account == "전체")
            #expect(result.primary == "--")
            #expect(!text(result).contains("%"))
        }
    }
}
