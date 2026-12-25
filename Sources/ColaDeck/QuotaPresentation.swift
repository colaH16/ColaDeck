import DeckCore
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
    /// Home Assistant measures about every 10 minutes, so its values may be a little older.
    static let homeAssistantStaleAfter: TimeInterval = 15 * 60
    static let secondaryColumns = 10
    static let noteColumns = 14

    static func make(
        account: MacQuotaAccount, sample: MacQuotaSample?, error: MacQuotaError?,
        loading: Bool, now: Date, note: String? = nil
    ) -> Self {
        make(account: account, origin: .local(account), sample: sample, error: error,
             loading: loading, now: now, message: note.flatMap(cleaned))
    }

    /// `source` is where `reading` came from. Without a definite one, no usage is shown at all, and a
    /// `message` then means that the user has to act. `.all` is not one account and never shows usage.
    static func make(
        target: QuotaTarget, reading: QuotaReading, source: QuotaSource?, message: String?, now: Date
    ) -> Self {
        guard let account = MacQuotaAccount(rawValue: target.rawValue) else {
            return Self(account: "전체", primary: "--", countdown: "계정별 확인", secondary: nil, note: nil,
                        detail: "모든 계정 사용량\n계정별로 확인하세요.")
        }
        let origin: Origin
        switch source {
        case .mac: origin = .mac(account)
        case .ha: origin = .homeAssistant
        case .automatic, nil:
            return empty(account: account, origin: .undecided, error: reading.error,
                         loading: reading.loading, message: message.flatMap(cleaned), needsAction: true)
        }
        return make(account: account, origin: origin, sample: reading.sample, error: reading.error,
                    loading: reading.loading, now: now, message: message.flatMap(cleaned))
    }

    /// `message` must already be cleaned.
    private static func make(
        account: MacQuotaAccount, origin: Origin, sample: MacQuotaSample?, error: MacQuotaError?,
        loading: Bool, now: Date, message: String?
    ) -> Self {
        guard let sample = usable(sample, for: account, error: error) else {
            return empty(account: account, origin: origin, error: error, loading: loading, message: message)
        }
        let windows = sample.windows.sorted { $0.minutes < $1.minutes }
        let elapsed = now.timeIntervalSince(sample.measuredAt)
        let age = ageText(elapsed)
        let isStale = Self.isStale(elapsed, origin: origin)

        var lines = ["\(fullName(account)) 사용량", "출처: \(origin.label)"]
        lines += windows.map { describe($0, measuredAt: sample.measuredAt, now: now) }
        lines.append("측정: \(clock(sample.measuredAt)) (\(age))")
        if isStale { lines.append("오래된 값: 현재 사용량과 다를 수 있음") }
        lines += statusLines(origin: origin, error: error, loading: loading, message: message)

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

    private static func isStale(_ elapsed: TimeInterval, origin: Origin) -> Bool {
        !(-clockTolerance..<origin.staleAfter).contains(elapsed)
    }

    /// Once the login is gone or different, the old numbers no longer belong to this key.
    private static func usable(
        _ sample: MacQuotaSample?, for account: MacQuotaAccount, error: MacQuotaError?
    ) -> MacQuotaSample? {
        guard let sample, sample.account == account, !sample.windows.isEmpty,
              error != .signedOut, error != .wrongAccount else { return nil }
        return sample
    }

    /// With `needsAction`, a message is about something only the user can resolve, and comes first.
    private static func empty(
        account: MacQuotaAccount, origin: Origin, error: MacQuotaError?, loading: Bool, message: String?,
        needsAction: Bool = false
    ) -> Self {
        let isBlocked = needsAction && message != nil
        let status = isBlocked ? "확인 필요"
            : error.map { errorTitle($0, origin: origin) } ?? (loading ? "불러오는 중" : "측정값 없음")
        let lines = ["\(fullName(account)) 사용량", "출처: \(origin.label)", isBlocked ? "사용량 표시 안 함" : "측정값 없음"]
            + statusLines(origin: origin, error: error, loading: loading, message: message)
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

    /// Two short lines per window, what is left and when it resets, then the measurement time.
    /// For comparing two sources in a narrow alert.
    static func comparisonLines(
        target: QuotaTarget, sample: MacQuotaSample, source: QuotaSource, now: Date, timeZone: TimeZone
    ) -> [String] {
        guard let account = MacQuotaAccount(rawValue: target.rawValue),
              let sample = usable(sample, for: account, error: nil) else { return ["측정값 없음"] }
        let origin: Origin = source == .ha ? .homeAssistant : .mac(account)
        let elapsed = now.timeIntervalSince(sample.measuredAt)

        var lines = sample.windows.sorted { $0.minutes < $1.minutes }.flatMap { window -> [String] in
            let label = lengthLabel(window.minutes)
            let reset = window.resetAt.flatMap { shortClock($0, now: now, in: timeZone) }
            let isExpired = window.isExpired(at: now, measuredAt: sample.measuredAt)
            let usage = isExpired ? "갱신 대기" : percent(window) ?? "사용량 확인 불가"
            let time = reset.map { isExpired ? "\($0) 지남" : $0 } ?? "미정"
            return ["\(label) 잔여  \(usage)", "\(label) 초기화  \(time)"]
        }
        let measured = shortClock(sample.measuredAt, now: now, in: timeZone) ?? unknownTime
        lines.append("측정: \(measured) (\(ageText(elapsed)))")
        if isStale(elapsed, origin: origin) { lines.append("오래된 값: 현재와 다를 수 있음") }
        return lines
    }

    private static func statusLines(
        origin: Origin, error: MacQuotaError?, loading: Bool, message: String?
    ) -> [String] {
        var lines: [String] = []
        if let error { lines.append("최근 확인 실패: \(errorTitle(error, origin: origin))") }
        if loading { lines.append("상태: 사용량 확인 중") }
        if let message { lines.append("안내: \(message)") }
        return lines
    }

    private static let unknownTime = "알 수 없음"

    private static func clock(_ date: Date) -> String { clockText(date, in: .current) }

    static func clockText(_ date: Date, in timeZone: TimeZone) -> String {
        guard let parts = clockParts(date, in: timeZone) else { return unknownTime }
        return "\(parts.year)년 \(parts.month)월 \(parts.day)일 "
            + String(format: "%02d:%02d", parts.hour, parts.minute)
    }

    /// "MM/dd HH:mm", with the year only when it is not the current one.
    private static func shortClock(_ date: Date, now: Date, in timeZone: TimeZone) -> String? {
        guard let parts = clockParts(date, in: timeZone) else { return nil }
        let text = String(format: "%02d/%02d %02d:%02d", parts.month, parts.day, parts.hour, parts.minute)
        return parts.year == clockParts(now, in: timeZone)?.year ? text : "\(parts.year)/\(text)"
    }

    /// Dates outside years 1 to 9999 are not passed to the calendar.
    private static func clockParts(
        _ date: Date, in timeZone: TimeZone
    ) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int)? {
        guard (-62_135_596_800..<253_402_300_800).contains(date.timeIntervalSince1970) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day,
              let hour = parts.hour, let minute = parts.minute else { return nil }
        return (year, month, day, hour, minute)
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

    /// Everything that depends on where a value was measured.
    private struct Origin {
        let label: String
        let staleAfter: TimeInterval
        /// The title of `.notInstalled`.
        let missing: String

        /// For callers that know only this Mac, where naming it adds nothing.
        static func local(_ account: MacQuotaAccount) -> Self {
            account == .codex
                ? Self(label: "Codex CLI 조회", staleAfter: QuotaPresentation.staleAfter, missing: "설치 필요")
                : Self(label: "Claude Code가 저장한 값", staleAfter: QuotaPresentation.staleAfter, missing: "프로필 없음")
        }

        static func mac(_ account: MacQuotaAccount) -> Self {
            let base = Self.local(account)
            return Self(label: "Mac (\(base.label))", staleAfter: base.staleAfter, missing: base.missing)
        }

        static let homeAssistant = Self(
            label: "Home Assistant (저장된 측정값)",
            staleAfter: QuotaPresentation.homeAssistantStaleAfter, missing: "센서 없음"
        )

        static let undecided = Self(
            label: "정해지지 않음", staleAfter: QuotaPresentation.staleAfter, missing: "정보 없음"
        )
    }

    private static func errorTitle(_ error: MacQuotaError, origin: Origin) -> String {
        switch error {
        case .notInstalled: origin.missing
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
        minutes > 0 ? "\(lengthLabel(minutes)) 한도" : lengthLabel(minutes)
    }

    private static func lengthLabel(_ minutes: Int) -> String {
        switch minutes {
        case ...0: "한도"
        case 10080: "주간"
        case _ where minutes % 1440 == 0: "\(minutes / 1440)일"
        case _ where minutes % 60 == 0: "\(minutes / 60)시간"
        default: "\(minutes)분"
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
