import Accessibility
import DeckCore
import SwiftUI

// MARK: - Names

extension QuotaSource {
    var settingsTitle: String {
        switch self {
        case .mac: "Mac"
        case .ha: "Home Assistant"
        case .automatic: "자동"
        }
    }

    /// What choosing this source means for one account.
    func settingsHelp(_ target: QuotaTarget) -> String {
        switch self {
        case .mac where target == .codex: "이 Mac의 Codex CLI로 온라인 조회합니다. 모델은 호출하지 않습니다."
        case .mac: "이 Mac에서 Claude Code가 저장한 값을 다시 읽기만 합니다. 새 사용량을 조회하지는 않습니다."
        case .ha: "Home Assistant에 저장된 값을 읽기만 합니다. 서버에 새 수집을 요청하지 않으며, 이 Mac에서도 조회하지 않습니다."
        case .automatic: "Mac과 Home Assistant 중 더 최근에 측정한 값 하나를 그대로 씁니다. 두 값을 섞지 않으며, 같은 계정임을 확인해야 동작합니다."
        }
    }
}

// MARK: - Session

/// What the sheet needs from the coordinator.
@MainActor
protocol QuotaControlling: AnyObject {
    func status(_ target: QuotaTarget) -> QuotaStatus
    func source(_ target: QuotaTarget) -> QuotaSource
    func select(_ source: QuotaSource, for target: QuotaTarget) -> Bool
    func request(_ target: QuotaTarget, session: ConsoleSession) -> Bool
    func compare(_ target: QuotaTarget) -> Bool
    func confirm(_ target: QuotaTarget) -> Bool
    func unlink(_ target: QuotaTarget)
}

extension QuotaCoordinator: QuotaControlling {}

/// Exactly what the user was shown when asked whether both sides are the same account.
/// Holds account digests, so it is never displayed, logged or saved as a whole.
struct QuotaPairReview: Equatable {
    let target: QuotaTarget
    let mac: MacQuotaSample
    let ha: MacQuotaSample
    private let server: UUID

    /// Nil while there is no pair that may be confirmed.
    init?(_ target: QuotaTarget, status: QuotaStatus, server: UUID?) {
        guard status.canConfirm, let mac = status.mac.sample, let ha = status.ha.sample, let server else { return nil }
        self.target = target
        self.mac = mac
        self.ha = ha
        self.server = server
    }
}

/// The actions of the sheet. Opening it or switching accounts never reads any usage, and every action
/// checks the console again, because the sheet stays open while the Mac is locked.
@MainActor
final class QuotaSettingsSession: ObservableObject {
    static let accounts: [QuotaTarget] = [.claudeMax, .claudePro, .codex]

    @Published var target = QuotaSettingsSession.accounts[0] {
        didSet {
            guard target != oldValue else { return }
            notice = nil
            review = nil
        }
    }
    @Published private(set) var review: QuotaPairReview?
    @Published private(set) var notice: EditorStatus?

    private let quota: any QuotaControlling
    private let server: @MainActor () -> UUID?
    private let console: @MainActor () -> ConsoleSession

    init(quota: any QuotaControlling, server: @escaping @MainActor () -> UUID?,
         console: @escaping @MainActor () -> ConsoleSession) {
        self.quota = quota
        self.server = server
        self.console = console
    }

    var isUnlocked: Bool { console() == .unlocked }

    func select(_ source: QuotaSource) {
        guard begin(), source != quota.source(target) else { return }
        if !quota.select(source, for: target) { fail("출처를 바꾸지 못했습니다. 잠시 후 다시 시도하세요.") }
    }

    func refresh() {
        guard begin() else { return }
        if !quota.request(target, session: .unlocked) {
            fail("지금은 조회할 수 없습니다. 선택한 출처의 상태를 확인하세요.")
        }
    }

    func compare() {
        guard begin() else { return }
        if !quota.compare(target) {
            fail("지금은 조회할 수 없습니다. Home Assistant 연결과 이 Mac의 로그인을 확인하세요.")
        }
    }

    /// Opens the question for the pair that is shown right now.
    func askToConfirm() {
        guard begin() else { return }
        review = currentReview
        if review == nil { fail("지금은 확인할 수 없습니다. ‘양쪽 조회’로 두 값을 먼저 불러오세요.") }
    }

    func cancelReview() { review = nil }

    /// Takes the answered question itself, since the alert may already have been dismissed.
    func confirm(_ answered: QuotaPairReview) {
        review = nil
        guard begin() else { return }
        guard answered.target == target, answered == currentReview else {
            return fail("확인하는 동안 값이나 계정이 바뀌어 연결하지 않았습니다. 다시 살펴본 뒤 확인하세요.")
        }
        if quota.confirm(target) {
            notice = EditorStatus(kind: .success, text: "같은 계정으로 연결했습니다.")
        } else {
            fail("연결하지 못했습니다. ‘양쪽 조회’ 후 다시 확인하세요.")
        }
    }

    func unlink() {
        guard begin() else { return }
        quota.unlink(target)
        notice = EditorStatus(kind: .info, text: "계정 연결을 해제하고 출처를 Mac으로 되돌렸습니다. 로그인은 그대로입니다.")
    }

    private var currentReview: QuotaPairReview? {
        QuotaPairReview(target, status: quota.status(target), server: server())
    }

    private func begin() -> Bool {
        notice = nil
        if isUnlocked { return true }
        review = nil
        fail("Mac의 잠금을 푼 뒤 다시 시도하세요.")
        return false
    }

    private func fail(_ text: String) { notice = EditorStatus(kind: .warning, text: text) }
}

// MARK: - Sheet

@MainActor
struct QuotaSettings: View {
    @ObservedObject private var quota: QuotaCoordinator
    @StateObject private var session: QuotaSettingsSession
    /// Follows the console, so that values and controls also disappear without an event.
    @State private var isUnlocked = false
    @Environment(\.dismiss) private var dismiss

    init(quota: QuotaCoordinator, home: HomeAssistant,
         console: @escaping @MainActor () -> ConsoleSession = { ConsoleSession.current() }) {
        _quota = ObservedObject(wrappedValue: quota)
        _session = StateObject(wrappedValue: QuotaSettingsSession(quota: quota, server: { home.serverID },
                                                                  console: console))
    }

    private var target: QuotaTarget { session.target }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if isUnlocked {
                settings(quota.status(target), source: quota.source(target))
            } else {
                ContentUnavailableView("잠금 중 숨김", systemImage: "lock.fill",
                                       description: Text("Mac의 잠금을 풀면 사용량과 설정이 다시 보입니다."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .frame(width: 680, height: 660)
        .onAppear { isUnlocked = session.isUnlocked }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let current = session.isUnlocked
                if current != isUnlocked { isUnlocked = current }
                if !current, session.review != nil { session.cancelReview() }
            }
        }
        .onChange(of: session.notice) {
            if let notice = session.notice { AccessibilityNotification.Announcement(notice.text).post() }
        }
        .alert("두 값이 같은 계정의 것인가요?", isPresented: isReviewing, presenting: session.review) { review in
            Button("같은 계정입니다") { session.confirm(review) }
            Button("취소", role: .cancel) { session.cancelReview() }
        } message: { review in
            Text(verbatim: question(review))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("AI 사용량 설정")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Picker("계정", selection: $session.target) {
                ForEach(QuotaSettingsSession.accounts, id: \.self) { Text($0.editorTitle).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!isUnlocked)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let notice = session.notice {
                Label(notice.text, systemImage: symbol(notice.kind))
                    .font(.callout)
                    .foregroundStyle(color(notice.kind))
                    .lineLimit(3)
            }
            Spacer(minLength: 12)
            Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(14)
    }

    private func settings(_ status: QuotaStatus, source: QuotaSource) -> some View {
        Form {
            sourceSection(status, source: source)
            comparisonSection(status)
            pairSection(status, source: source)
        }
        .formStyle(.grouped)
    }

    // MARK: Source

    private func sourceSection(_ status: QuotaStatus, source: QuotaSource) -> some View {
        Section("\(target.editorTitle) 출처") {
            Picker("선택한 출처", selection: Binding(get: { source }, set: { session.select($0) })) {
                ForEach(QuotaSource.allCases, id: \.self) { Text($0.settingsTitle).tag($0) }
            }
            .pickerStyle(.segmented)
            SettingsNote("\(source.settingsHelp(target)) 이 계정을 쓰는 모든 키에 함께 적용됩니다.")
            LabeledContent("현재 쓰는 값", value: status.effective?.settingsTitle ?? "없음 · 표시 보류")
            LabeledContent("키 표시") {
                TimelineView(.periodic(from: .now, by: DisplayRefresh.interval)) { _ in
                    Text(verbatim: Self.keySummary(quota.presentation(target, at: Date()), status: status))
                        .monospacedDigit()
                }
            }
            if let message = status.message {
                Label { Text(verbatim: message) } icon: { Image(systemName: "exclamationmark.circle") }
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if status.selected.loading { progress("선택한 출처 조회 중") }
                Button("선택한 출처 새로고침") { session.refresh() }
                    .help("‘\(source.settingsTitle)’ 설정에 따라 \(target.editorTitle) 사용량을 지금 조회합니다.")
            }
        }
    }

    // MARK: Comparison

    private func comparisonSection(_ status: QuotaStatus) -> some View {
        Section("측정값 비교") {
            TimelineView(.periodic(from: .now, by: DisplayRefresh.interval)) { _ in
                let now = Date()
                HStack(alignment: .top, spacing: 16) {
                    column(.mac, status.mac, isUsed: status.effective == .mac, now: now)
                    Divider()
                    column(.ha, status.ha, isUsed: status.effective == .ha, now: now)
                }
            }
            HStack {
                SettingsNote("이 창을 열거나 계정을 바꿔도 새로 조회하지 않습니다. ‘양쪽 조회’는 선택한 출처와 관계없이 두 곳을 한 번 조회합니다.")
                Spacer(minLength: 12)
                Button("양쪽 조회") { session.compare() }
                    .help("Mac과 Home Assistant의 \(target.editorTitle) 사용량을 지금 한 번씩 조회합니다.")
            }
        }
    }

    private func column(_ source: QuotaSource, _ reading: QuotaReading, isUsed: Bool, now: Date) -> some View {
        let shown = QuotaPresentation.make(target: target, reading: reading, source: source, message: nil, now: now)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(source.settingsTitle).font(.headline)
                if isUsed {
                    Label("사용 중", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if reading.loading { progress("\(source.settingsTitle) 조회 중") }
            }
            Text(verbatim: shown.detail)
                .font(.callout.monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    // MARK: Pair

    private func pairSection(_ status: QuotaStatus, source: QuotaSource) -> some View {
        Section("자동 선택을 위한 계정 확인") {
            LabeledContent("상태") {
                Label(status.paired ? "사용자가 같은 계정으로 확인함" : "확인 안 됨",
                      systemImage: status.paired ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.questionmark")
                    .foregroundStyle(status.paired ? Color.green : source == .automatic ? Color.orange : Color.secondary)
            }
            SettingsNote("ColaDeck은 Mac과 Home Assistant의 로그인이 같은 계정인지 스스로 증명할 수 없어 직접 확인을 받습니다. 확인한 뒤에는 어느 한쪽의 계정이나 서버가 바뀌었는지만 자동으로 검사하며, 바뀌면 자동 선택을 멈추고 다시 확인을 받습니다.")
            HStack {
                Button("같은 계정으로 확인…") { session.askToConfirm() }
                    .disabled(!status.canConfirm)
                    .help(status.canConfirm ? "표시된 두 값이 같은 계정의 것인지 확인합니다." : "양쪽의 값을 모두 불러와야 확인할 수 있습니다.")
                Spacer()
                Button("계정 연결 해제") { session.unlink() }
                    .disabled(!status.paired)
                    .help("확인 기록을 지우고 출처를 Mac으로 되돌립니다. 로그인과 키 배치는 그대로입니다.")
            }
        }
    }

    private var isReviewing: Binding<Bool> {
        Binding(get: { session.review != nil }, set: { if !$0, session.review != nil { session.cancelReview() } })
    }

    private func question(_ review: QuotaPairReview) -> String {
        let sides = [(QuotaSource.mac, review.mac), (.ha, review.ha)].map { source, sample in
            let shown = QuotaPresentation.make(target: review.target, reading: QuotaReading(sample: sample),
                                               source: source, message: nil, now: Date())
            let time = QuotaPresentation.clockText(sample.measuredAt, in: .current)
            return "\(source.settingsTitle): \(Self.summary(shown))\n\(time) 측정"
        }
        return """
        \(review.target.editorTitle)

        \(sides.joined(separator: "\n\n"))

        사용량이 비슷해도 다른 계정일 수 있습니다. 양쪽에 같은 계정으로 로그인했는지 직접 확인한 경우에만 계속하세요.
        """
    }

    // MARK: Parts

    /// Leaves out the note of a paused automatic choice, because the same message is shown right below.
    static func keySummary(_ quota: QuotaPresentation, status: QuotaStatus) -> String {
        let isRepeated = status.effective == nil && quota.note == status.message
        return summary(quota, showsNote: !isRepeated)
    }

    private static func summary(_ quota: QuotaPresentation, showsNote: Bool = true) -> String {
        [quota.primary, quota.countdown, quota.secondary, showsNote ? quota.note : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func progress(_ label: String) -> some View {
        ProgressView().controlSize(.small).accessibilityLabel(label)
    }

    private func symbol(_ kind: EditorStatus.Kind) -> String {
        switch kind {
        case .info: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning, .failure: "exclamationmark.triangle.fill"
        }
    }

    private func color(_ kind: EditorStatus.Kind) -> Color {
        switch kind {
        case .info: .secondary
        case .success: .green
        case .warning, .failure: .orange
        }
    }
}
