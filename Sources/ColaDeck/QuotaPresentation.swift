import Foundation

/// Usage text for a 72px key, plus a full description for the editor and accessibility.
/// Widths are counted in columns: ASCII is one, Hangul is two.
struct QuotaPresentation: Hashable, Sendable {
    let account: String
    let primary: String
    let countdown: String
    let secondary: String?
    let note: String?
    let detail: String

    static let staleAfter: TimeInterval = 10 * 60
    static let secondaryColumns = 10
    static let noteColumns = 14

    static func make(
        account: MacQuotaAccount, sample: MacQuotaSample?, error: MacQuotaError?,
        loading: Bool, now: Date, note: String? = nil
    ) -> Self {
        let message = note.flatMap(cleaned)
        guard let sample = usable(sample, for: account, error: error) else {
            return empty(account: account, error: error, loading: loading, message: message)
        }
        let windows = sample.windows.sorted { $0.minutes < $1.minutes }
        let elapsed = now.timeIntervalSince(sample.measuredAt)
        let age = ageText(elapsed)
        let isStale = !(-clockTolerance..<staleAfter).contains(elapsed)

        var lines = ["\(fullName(account)) 사용량", "출처: \(source(account))"]
        lines += windows.map { describe($0, measuredAt: sample.measuredAt, now: now) }
        lines.append("측정: \(clock(sample.measuredAt)) (\(age))")
        if isStale { lines.append("오래된 값: 현재 사용량과 다를 수 있음") }
        lines += statusLines(account: account, error: error, loading: loading, message: message)

        return Self(
            account: shortName(account),
            primary: primaryText(windows[0], measuredAt: sample.measuredAt, now: now),
            countdown: countdownText(windows[0], measuredAt: sample.measuredAt, now: now),
            secondary: windows.count > 1 ? secondaryText(windows[1], measuredAt: sample.measuredAt, now: now) : nil,
            note: noteText(age: age, isStale: isStale, error: error, loading: loading, message: message),
            detail: lines.joined(separator: "\n")
        )
    }

    // MARK: - Sample

    /// Small clock corrections are not treated as a measurement from the future.
    private static let clockTolerance: TimeInterval = 60

    /// Once the login is gone or different, the old numbers no longer belong to this key.
    private static func usable(
        _ sample: MacQuotaSample?, for account: MacQuotaAccount, error: MacQuotaError?
    ) -> MacQuotaSample? {
        guard let sample, sample.account == account, !sample.windows.isEmpty,
              error != .signedOut, error != .wrongAccount else { return nil }
        return sample
    }

    private static func empty(
        account: MacQuotaAccount, error: MacQuotaError?, loading: Bool, message: String?
    ) -> Self {
        let status = error.map { errorTitle($0, account: account) } ?? (loading ? "불러오는 중" : "측정값 없음")
        let lines = ["\(fullName(account)) 사용량", "출처: \(source(account))", "측정값 없음"]
            + statusLines(account: account, error: error, loading: loading, message: message)
        return Self(
            account: shortName(account),
            primary: "--",
            countdown: status,
            secondary: nil,
            note: message.map { clipped($0, to: noteColumns) } ?? (loading && error != nil ? "갱신 중" : nil),
            detail: lines.joined(separator: "\n")
        )
    }

    // MARK: - Key text

    private static func primaryText(_ window: MacQuotaWindow, measuredAt: Date, now: Date) -> String {
        let value = window.isExpired(at: now, measuredAt: measuredAt) ? nil : percent(window)
        return "\(shortLabel(window.minutes)) \(value ?? "--")"
    }

    private static func countdownText(_ window: MacQuotaWindow, measuredAt: Date, now: Date) -> String {
        if window.isExpired(at: now, measuredAt: measuredAt) { return "갱신 대기" }
        return minutesLeft(window, now: now).map(longDuration) ?? "초기화 미정"
    }

    /// Gives up the tenth, then the space, then the time until the text fits.
    private static func secondaryText(_ window: MacQuotaWindow, measuredAt: Date, now: Date) -> String {
        let label = shortLabel(window.minutes)
        if window.isExpired(at: now, measuredAt: measuredAt) { return "\(label) 대기" }
        guard let precise = percent(window), let whole = percent(window, tenths: false) else {
            return "\(label) --"
        }
        let time = minutesLeft(window, now: now).map(shortDuration) ?? "미정"
        let candidates = ["\(label)\(precise) \(time)", "\(label)\(whole) \(time)", "\(label)\(whole)\(time)"]
        return candidates.first { columns($0) <= secondaryColumns } ?? "\(label)\(whole)"
    }

    /// Old values always keep their age, whatever else is going on.
    private static func noteText(
        age: String, isStale: Bool, error: MacQuotaError?, loading: Bool, message: String?
    ) -> String? {
        let needsAge = isStale || error != nil
        if let message {
            if !needsAge { return clipped(message, to: noteColumns) }
            let text = "\(message) \(age)"
            if columns(text) <= noteColumns { return text }
        }
        if loading { return needsAge ? "↻ \(age)" : "갱신 중" }
        if let error { return "\(errorMark(error)) \(age)" }
        return isStale ? "\(age) 값" : nil
    }

    // MARK: - Detail

    private static func describe(_ window: MacQuotaWindow, measuredAt: Date, now: Date) -> String {
        let label = fullLabel(window.minutes)
        if window.isExpired(at: now, measuredAt: measuredAt) {
            let time = window.resetAt.map(clock) ?? unknownTime
            return "\(label): 갱신 대기 (초기화 시각 \(time)\(time == unknownTime ? "" : " 지남"))"
        }
        let usage = percent(window).map { "\($0) 남음" } ?? "사용량 확인 불가"
        guard let resetAt = window.resetAt, let left = minutesLeft(window, now: now) else {
            return "\(label): \(usage), 초기화 미정"
        }
        return "\(label): \(usage), \(clock(resetAt)) 초기화 (\(longDuration(left)) 남음)"
    }

    private static func statusLines(
        account: MacQuotaAccount, error: MacQuotaError?, loading: Bool, message: String?
    ) -> [String] {
        var lines: [String] = []
        if let error { lines.append("최근 확인 실패: \(errorTitle(error, account: account))") }
        if loading { lines.append("상태: 사용량 확인 중") }
        if let message { lines.append("안내: \(message)") }
        return lines
    }

    private static let unknownTime = "알 수 없음"

    private static func clock(_ date: Date) -> String { clockText(date, in: .current) }

    /// Dates outside years 1 to 9999 are not passed to the calendar.
    static func clockText(_ date: Date, in timeZone: TimeZone) -> String {
        guard (-62_135_596_800..<253_402_300_800).contains(date.timeIntervalSince1970) else { return unknownTime }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day,
              let hour = parts.hour, let minute = parts.minute else { return unknownTime }
        return "\(year)년 \(month)월 \(day)일 " + String(format: "%02d:%02d", hour, minute)
    }

    // MARK: - Names

    private static func shortName(_ account: MacQuotaAccount) -> String {
        switch account {
        case .claudeMax: "Max"
        case .claudePro: "Pro"
        case .codex: "Codex"
        }
    }

    private static func fullName(_ account: MacQuotaAccount) -> String {
        account == .codex ? "Codex" : "Claude \(shortName(account))"
    }

    private static func source(_ account: MacQuotaAccount) -> String {
        account == .codex ? "Codex CLI 조회" : "Claude Code가 저장한 값"
    }

    private static func errorTitle(_ error: MacQuotaError, account: MacQuotaAccount) -> String {
        switch error {
        case .notInstalled: account == .codex ? "설치 필요" : "프로필 없음"
        case .signedOut: "로그인 필요"
        case .wrongAccount: "계정 불일치"
        case .invalidData: "형식 오류"
        case .unavailable: "정보 없음"
        case .timedOut: "시간 초과"
        case .cancelled: "취소됨"
        case .rateLimited: "요청 제한"
        case .untrusted: "신뢰 확인 실패"
        }
    }

    private static func errorMark(_ error: MacQuotaError) -> String {
        switch error {
        case .timedOut: "지연"
        case .cancelled: "취소"
        case .rateLimited: "제한"
        default: "오류"
        }
    }

    /// At most four columns. Lengths that would need more are not rounded to a wrong one.
    private static func shortLabel(_ minutes: Int) -> String {
        let label = switch minutes {
        case ...0: "한도"
        case 10080: "주"
        case _ where minutes % 1440 == 0: "\(minutes / 1440)d"
        case _ where minutes % 60 == 0: "\(minutes / 60)h"
        default: "\(minutes)m"
        }
        return columns(label) <= 4 ? label : "한도"
    }

    private static func fullLabel(_ minutes: Int) -> String {
        switch minutes {
        case ...0: "한도"
        case 10080: "주간 한도"
        case _ where minutes % 1440 == 0: "\(minutes / 1440)일 한도"
        case _ where minutes % 60 == 0: "\(minutes / 60)시간 한도"
        default: "\(minutes)분 한도"
        }
    }

    // MARK: - Numbers

    /// 0% and 100% are only shown when exact. Values that are not a percentage give nil.
    private static func percent(_ window: MacQuotaWindow, tenths: Bool = true) -> String? {
        guard (0...100).contains(window.usedPercent) else { return nil }
        let scale = tenths ? 10 : 1
        var units = Int((window.remainingPercent * Double(scale)).rounded())
        if window.usedPercent > 0 { units = min(units, 100 * scale - 1) }
        if window.usedPercent < 100 { units = max(units, 1) }
        let fraction = units % scale
        return fraction == 0 ? "\(units / scale)%" : "\(units / scale).\(fraction)%"
    }

    /// Rounded up, so a window that has not reset yet never shows zero minutes.
    private static func minutesLeft(_ window: MacQuotaWindow, now: Date) -> Int? {
        guard let seconds = window.resetAt?.timeIntervalSince(now), seconds.isFinite, seconds > 0 else { return nil }
        return wholeMinutes((seconds / 60).rounded(.up))
    }

    /// Capped far above anything displayed, so that converting never traps.
    private static func wholeMinutes(_ value: Double) -> Int {
        Int(min(value, 1_000_000_000))
    }

    private static func longDuration(_ minutes: Int) -> String {
        let days = minutes / 1440, hours = minutes / 60 % 24, rest = minutes % 60
        if days > 999 { return "999일+" }
        if days > 0 { return hours > 0 ? "\(days)일 \(hours)시간" : "\(days)일" }
        if hours > 0 { return rest > 0 ? "\(hours)시간 \(rest)분" : "\(hours)시간" }
        return "\(rest)분"
    }

    private static func shortDuration(_ minutes: Int) -> String {
        if minutes >= 1000 * 1440 { return "999일+" }
        if minutes >= 1440 { return "\(minutes / 1440)일" }
        return minutes >= 60 ? "\(minutes / 60)h" : "\(minutes)m"
    }

    private static func ageText(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= -clockTolerance else { return "시각 미상" }
        let minutes = wholeMinutes((max(seconds, 0) / 60).rounded(.down))
        if minutes < 1 { return "방금" }
        if minutes < 60 { return "\(minutes)분 전" }
        if minutes < 1440 { return "\(minutes / 60)시간 전" }
        return "\(shortDuration(minutes)) 전"
    }

    // MARK: - Fitting

    static func columns(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
    }

    private static func cleaned(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    private static func clipped(_ text: String, to limit: Int) -> String {
        guard columns(text) > limit else { return text }
        var result = ""
        for character in text {
            guard columns(result + String(character) + "…") <= limit else { break }
            result.append(character)
        }
        return result + "…"
    }
}
