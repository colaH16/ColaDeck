import Accessibility
import AppKit
import DeckCore
import SwiftUI

// MARK: - Session

/// The unsaved input of the settings sheet, and every decision about applying or closing it.
@MainActor
final class LongPressSession: ObservableObject, QuitReviewable {
    /// The first switch to common timing, waiting for consent to exactly this change.
    struct Transition: Equatable {
        let board: Board
        let settings: LongPressSettings
        let text: String
        let closes: Bool
    }

    enum CloseChoice {
        case apply, discard, keepEditing
    }

    @Published var draft: LongPressSettings {
        didSet {
            // A press is never judged by a mix of old and new settings.
            if draft != oldValue {
                notice = nil
                practice.interrupt(at: now())
            }
        }
    }
    /// Kept on this Mac, separate from the board. Has no effect until applied.
    @Published var strength: FeedbackStrength {
        didSet { if strength != oldValue { notice = nil } }
    }
    @Published private(set) var savedStrength: FeedbackStrength
    /// The board the user is looking at. Changes are only applied to this one.
    @Published private(set) var board: Board
    @Published private(set) var transition: Transition?
    @Published private(set) var notice: EditorStatus?
    @Published private(set) var practice = PressPractice()
    @Published private(set) var isFinished = false
    @Published var isAskingToClose = false

    private let model: EditorModel
    private let defaults: UserDefaults
    private let center: NotificationCenter
    private let now: () -> TimeInterval

    init(model: EditorModel, defaults: UserDefaults = .standard, center: NotificationCenter = .default,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.model = model
        self.defaults = defaults
        self.center = center
        self.now = now
        let saved = FeedbackStrength.load(from: defaults)
        strength = saved
        savedStrength = saved
        board = model.layout
        draft = model.layout.timing
    }

    var isLegacy: Bool { !board.usesCommonTiming }
    var isTimingDirty: Bool { draft != board.timing }
    var isStrengthDirty: Bool { strength != savedStrength }
    var isDirty: Bool { isTimingDirty || isStrengthDirty }
    /// Needs no board change, so it never switches a legacy board to common timing.
    var changesStrengthOnly: Bool { isStrengthDirty && !isTimingDirty }
    /// A legacy board can switch to common timing without changing any value.
    var canApplyTiming: Bool { !model.readOnly && draft.isValid && (isTimingDirty || isLegacy) }
    var canApply: Bool { changesStrengthOnly || canApplyTiming }

    // MARK: Applying

    func apply(closing: Bool = false) {
        isAskingToClose = false
        guard transition == nil else { return }
        guard changesStrengthOnly else {
            applyTiming(closing: closing)
            return
        }
        guard saveStrength() else {
            notice = EditorStatus(kind: .failure, text: "표시 세기를 저장하지 못했습니다. 선택한 값은 그대로 있습니다.")
            return
        }
        notice = EditorStatus(kind: .success, text: "표시 세기를 적용했습니다.")
        if closing { isFinished = true }
    }

    /// Applies the timing, and a changed strength with it. A legacy board is compared first,
    /// even if no value was changed.
    func applyTiming(closing: Bool = false) {
        guard transition == nil else { return }
        guard !refresh() else {
            warn("배치가 바뀌어 적용하지 않았습니다. 현재 값을 확인하고 다시 적용하세요.")
            return
        }
        guard !model.readOnly else {
            warn("지금은 배치를 저장할 수 없어 적용하지 않았습니다.")
            return
        }
        guard draft.isValid else {
            warn("시간 범위가 올바르지 않아 적용하지 않았습니다.")
            return
        }
        guard canApplyTiming else {
            if closing { isFinished = true }
            return
        }
        interruptPractice()
        if isLegacy {
            notice = nil
            transition = Transition(board: board, settings: draft,
                                    text: TimingComparison.settingsText(board: board, proposed: draft),
                                    closes: closing)
        } else {
            commit(draft, expected: board, closing: closing)
        }
    }

    func confirmTransition() {
        guard let pending = transition else { return }
        transition = nil
        guard pending.settings == draft else {
            warn("확인하는 동안 값이 바뀌어 적용하지 않았습니다. 다시 적용하세요.")
            return
        }
        commit(pending.settings, expected: pending.board, closing: pending.closes)
    }

    func cancelTransition() {
        guard transition != nil else { return }
        transition = nil
        notice = EditorStatus(kind: .info, text: "적용을 취소했습니다. 입력한 값은 그대로 있습니다.")
    }

    private func commit(_ settings: LongPressSettings, expected: Board, closing: Bool) {
        let before = model.status
        guard model.applyTiming(settings, expected: expected) else {
            let reason = model.status == before ? "" : " \(model.status.text)"
            refresh()
            notice = EditorStatus(kind: .failure, text: "적용하지 못했습니다. 입력한 값은 그대로 있습니다.\(reason)")
            return
        }
        board = model.layout
        draft = board.timing
        let changesStrength = isStrengthDirty
        guard !changesStrength || saveStrength() else {
            notice = EditorStatus(kind: .failure,
                                  text: "누르기 시간은 적용했지만 표시 세기는 저장하지 못했습니다. 선택한 값은 그대로 있습니다.")
            return
        }
        notice = EditorStatus(kind: .success, text: changesStrength ? "누르기 시간과 표시 세기를 적용했습니다."
                              : "누르기 시간을 적용했습니다.")
        if closing { isFinished = true }
    }

    /// Returns whether the strength will really be used from now on. Otherwise it stays unsaved input.
    private func saveStrength() -> Bool {
        strength.save(to: defaults, center: center)
        guard FeedbackStrength.load(from: defaults) == strength else { return false }
        savedStrength = strength
        return true
    }

    /// Follows a board changed elsewhere, keeping unsaved input. Returns whether it had changed.
    @discardableResult
    func refresh() -> Bool {
        let latest = model.layout
        guard latest != board else { return false }
        let wasDirty = isTimingDirty
        board = latest
        if !wasDirty { draft = latest.timing }
        if transition != nil {
            transition = nil
            warn("확인하는 동안 배치가 바뀌어 적용하지 않았습니다. 다시 적용하세요.")
        }
        return true
    }

    private func warn(_ text: String) {
        notice = EditorStatus(kind: .warning, text: text)
    }

    // MARK: Closing

    func requestClose() {
        guard transition == nil else { return }
        interruptPractice()
        if isDirty {
            isAskingToClose = true
        } else {
            isFinished = true
        }
    }

    /// An open comparison would block the question. Applying shows it again.
    func askBeforeQuit() {
        cancelTransition()
        requestClose()
    }

    func close(_ choice: CloseChoice) {
        isAskingToClose = false
        switch choice {
        case .apply:
            apply(closing: true)
        case .discard:
            draft = board.timing
            strength = savedStrength
            isFinished = true
        case .keepEditing:
            break
        }
    }

    // MARK: Practice

    func beginPractice(at time: TimeInterval) { practice.begin(at: time, settings: draft) }
    func releasePractice(at time: TimeInterval) { practice.release(at: time) }

    func interruptPractice() {
        if practice.isPressed { practice.interrupt(at: now()) }
    }
}

// MARK: - Sheet

@MainActor
struct LongPressSettingsView: View {
    @ObservedObject var model: EditorModel
    @StateObject private var session: LongPressSession
    @Environment(\.dismiss) private var dismiss

    init(model: EditorModel) {
        self.model = model
        _session = StateObject(wrappedValue: LongPressSession(model: model))
    }

    var body: some View {
        // Not a Group, which could report appearing and disappearing whenever its content is switched.
        ZStack {
            // Shown in place, because a second sheet may be dropped while the close dialog goes away.
            if let transition = session.transition {
                TransitionReview(session: session, transition: transition)
            } else {
                settings
            }
        }
        .frame(width: 560, height: 660)
        .interactiveDismissDisabled(session.isDirty || session.transition != nil)
        .confirmationDialog("적용하지 않은 변경이 있습니다", isPresented: $session.isAskingToClose) {
            Button("적용") { session.close(.apply) }
            Button("버리기", role: .destructive) { session.close(.discard) }
            Button("계속 편집", role: .cancel) { session.close(.keepEditing) }
        } message: {
            Text(session.draft.isValid ? "바꾼 설정을 적용할까요?"
                 : "시간 범위가 올바르지 않아 지금 값은 적용할 수 없습니다. 계속 편집하거나 버리세요.")
        }
        .onAppear { OpenSettings.shared.opened(session) }
        .onDisappear { OpenSettings.shared.closed(session) }
        .onChange(of: model.layout) { session.refresh() }
        .onChange(of: session.isFinished) { if session.isFinished { dismiss() } }
        .onChange(of: session.notice) {
            if let notice = session.notice { AccessibilityNotification.Announcement(notice.text).post() }
        }
    }

    private var settings: some View {
        VStack(spacing: 0) {
            Text("일반 설정")
                .font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 20)
                .accessibilityAddTraits(.isHeader)
            Form {
                if session.isLegacy { legacySection }
                timingSection
                comparisonSection
                PracticeSection(session: session)
            }
            .formStyle(.grouped)
            Divider()
            footer
        }
    }

    // MARK: Sections

    private var legacySection: some View {
        Section("현재 상태") {
            Label("이 배치는 기존 누르기 시간을 사용합니다", systemImage: "clock.arrow.circlepath")
                .foregroundStyle(.orange)
            Note("OBS 녹화·버퍼 키는 \(seconds(PressTiming.legacyOBS.long)) 이상 \(seconds(PressTiming.legacyOBS.cancel)) 미만에서 떼면, 에어컨 키는 \(seconds(PressTiming.legacyClimate.long))가 되면 바로 길게 동작합니다.")
            Note("아래 값은 공통 시간으로 바꿔야 적용됩니다. 값을 고치지 않아도 바꿀 수 있으며, 먼저 키마다 달라지는 점을 보여 드립니다.")
            Button("달라지는 키 비교하고 바꾸기…") { session.applyTiming() }
                .disabled(!session.canApplyTiming)
        }
    }

    private var timingSection: some View {
        Section("길게 누르기") {
            Note("모든 시간은 키를 처음 누른 순간부터 잽니다.")
            TimeControl(title: "롱클릭 인식 시간", value: $session.draft.recognition,
                        range: LongPressSettings.recognitionRange)
            TimeControl(title: "롱클릭 취소 타이밍 기본값 설정", value: $session.draft.cancellation,
                        range: LongPressSettings.cancellationRange)
            Toggle("길게 누르기 취소를 기본으로 사용", isOn: $session.draft.cancellationEnabled)
            if !session.draft.isValid {
                Label("취소 타이밍은 인식 시간보다 0.01초 이상 길어야 합니다. 이 값은 적용할 수 없습니다.",
                      systemImage: "exclamationmark.octagon.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if session.draft.cancellationEnabled {
                Note("\(seconds(session.draft.recognition)) 미만에서 떼면 짧게, 그 뒤 \(seconds(session.draft.cancellation)) 미만에서 떼면 길게 실행합니다. \(seconds(session.draft.cancellation))부터는 취소됩니다.")
            } else {
                Label("\(seconds(session.draft.recognition))가 되면 누르고 있는 동안 바로 실행하며 취소할 수 없습니다. 녹화 중지 같은 동작도 즉시 실행됩니다.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            Note("키에서 따로 정한 취소 설정이 기본값보다 우선하며, 취소 타이밍은 취소를 켠 키에 쓰입니다. 짧게 누르기만 있는 키와 누르는 동안만 적용되는 Discord 키는 지연되지 않습니다.")
        }
    }

    private var comparisonSection: some View {
        Section("적용 전 확인") {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Text("항목")
                    Text("현재 적용")
                    Text("변경할 값")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Divider()
                row("인식 시간", current: currentRecognition, draft: seconds(session.draft.recognition),
                    changed: session.isLegacy || session.draft.recognition != session.board.timing.recognition)
                row("취소 타이밍", current: currentCancellation, draft: seconds(session.draft.cancellation),
                    changed: session.isLegacy || session.draft.cancellation != session.board.timing.cancellation)
                row("기본 취소", current: session.isLegacy ? "키 종류별 기존 방식" : toggle(session.board.timing),
                    draft: toggle(session.draft),
                    changed: session.isLegacy
                        || session.draft.cancellationEnabled != session.board.timing.cancellationEnabled)
            }
            Note("‘적용’을 누르기 전에는 저장하지 않습니다. 적용하면 이 배치의 모든 페이지와 폴더에 반영됩니다.")
        }
    }

    private var currentRecognition: String {
        guard session.isLegacy else { return seconds(session.board.timing.recognition) }
        return "OBS \(seconds(PressTiming.legacyOBS.long)) · 에어컨 \(seconds(PressTiming.legacyClimate.long))"
    }

    private var currentCancellation: String {
        guard session.isLegacy else { return seconds(session.board.timing.cancellation) }
        return "OBS \(seconds(PressTiming.legacyOBS.cancel)) · 에어컨 없음"
    }

    private func toggle(_ settings: LongPressSettings) -> String {
        settings.cancellationEnabled ? "사용" : "사용 안 함 · 즉시 실행"
    }

    private func row(_ title: String, current: String, draft: String, changed: Bool) -> some View {
        GridRow {
            Text(title)
            Text(current).foregroundStyle(.secondary)
            HStack(spacing: 5) {
                Text(draft).fontWeight(changed ? .semibold : .regular)
                if changed {
                    Image(systemName: "pencil.circle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel("변경됨")
                }
            }
        }
        .monospacedDigit()
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let notice = session.notice {
                Label(notice.text, systemImage: symbol(notice.kind))
                    .font(.callout)
                    .foregroundStyle(color(notice.kind))
                    .lineLimit(3)
                    .help(notice.text)
            } else if model.readOnly {
                Label("지금은 배치를 저장할 수 없습니다.", systemImage: "lock.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else if session.isDirty {
                Label("적용하지 않은 변경이 있습니다.", systemImage: "pencil.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("닫기") { session.requestClose() }
                .keyboardShortcut(.cancelAction)
            Button(applyTitle) { session.apply() }
                .buttonStyle(.borderedProminent)
                .disabled(!session.canApply)
        }
        .padding(14)
    }

    private var applyTitle: String { session.isLegacy ? "공통 시간으로 바꿔 적용…" : "적용" }

    private func symbol(_ kind: EditorStatus.Kind) -> String {
        switch kind {
        case .info: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failure: "xmark.octagon.fill"
        }
    }

    private func color(_ kind: EditorStatus.Kind) -> Color {
        switch kind {
        case .info: .secondary
        case .success: .green
        case .warning: .orange
        case .failure: .red
        }
    }
}

/// Lists what the switch to common timing changes. Nothing is saved until it is confirmed.
private struct TransitionReview: View {
    @ObservedObject var session: LongPressSession
    let transition: LongPressSession.Transition

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("누르기 시간이 바뀝니다")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text("기존 시간 대신 공통 시간을 씁니다. 달라지는 키를 확인하세요. 확인하기 전에는 아무것도 저장하지 않습니다.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !transition.settings.cancellationEnabled {
                Label("기본 취소를 껐습니다. 인식 시간이 되면 떼지 않아도 바로 실행됩니다.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            ScrollView(.vertical) {
                Text(transition.text)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
            HStack {
                Spacer()
                Button("돌아가기", role: .cancel) { session.cancelTransition() }
                    .keyboardShortcut(.cancelAction)
                Button("시간을 바꾸고 적용") { session.confirmTransition() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }
}

// MARK: - Controls

private func seconds(_ centiseconds: Int) -> String {
    seconds(Double(centiseconds) / 100)
}

private func seconds(_ value: TimeInterval) -> String {
    String(format: "%.2f초", value)
}

private struct Note: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A slider for coarse changes and a stepper for single steps of 0.01 seconds.
private struct TimeControl: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).accessibilityHidden(true)
                Spacer()
                Text(seconds(value))
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .accessibilityHidden(true)
                Stepper(title, value: $value, in: range)
                    .labelsHidden()
                    .accessibilityLabel("\(title) 미세 조정")
                    .accessibilityValue(seconds(value))
                    .help("0.01초씩 조정")
            }
            // Without `step`, which would draw a tick mark for every 0.01 seconds.
            Slider(value: position, in: Double(range.lowerBound)...Double(range.upperBound)) {
                Text(title)
            } minimumValueLabel: {
                Text(seconds(range.lowerBound)).font(.caption).foregroundStyle(.secondary)
            } maximumValueLabel: {
                Text(seconds(range.upperBound)).font(.caption).foregroundStyle(.secondary)
            }
            .labelsHidden()
            .accessibilityLabel(title)
            .accessibilityValue(seconds(value))
        }
    }

    private var position: Binding<Double> {
        Binding(
            get: { Double(value) },
            set: { new in
                let rounded = Int(new.rounded())
                if rounded != value { value = rounded }
            }
        )
    }
}

// MARK: - Practice

private struct PracticeSection: View {
    @ObservedObject var session: LongPressSession

    var body: some View {
        Section("누르기 연습") {
            Note("위에서 편집 중인 값으로 판정합니다. 화면에서만 연습하며 실제 키 동작은 실행하지 않습니다.")
            // Runs only while the button is down.
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !session.practice.isPressed)) { _ in
                let now = ProcessInfo.processInfo.systemUptime
                PracticePad(stage: session.practice.stage(at: now), elapsed: session.practice.elapsed(at: now),
                            settings: session.draft)
            }
            .overlay {
                PressArea(isEnabled: session.draft.isValid,
                          onPress: { session.beginPractice(at: $0) },
                          onRelease: { session.releasePractice(at: $0) },
                          onLeave: { session.interruptPractice() })
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("누르기 연습 영역")
            .accessibilityValue(session.practice.attempts.first.map { "최근 결과: \($0.summary)" } ?? "아직 연습하지 않음")
            .accessibilityHint("마우스로 누르고 있다가 떼면 결과를 보여 줍니다.")
            .onDisappear { session.interruptPractice() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                session.interruptPractice()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                session.interruptPractice()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                session.interruptPractice()
            }
            attempts
        }
    }

    @ViewBuilder private var attempts: some View {
        if session.practice.attempts.isEmpty {
            Note("최근 시도가 여기에 표시됩니다.")
        } else {
            VStack(alignment: .leading, spacing: 7) {
                Text("최근 시도").font(.caption).foregroundStyle(.secondary)
                ForEach(session.practice.attempts) { attempt in
                    HStack {
                        Label(attempt.summary, systemImage: attempt.outcome.symbol)
                            .foregroundStyle(attempt.outcome.color)
                        Spacer()
                        Text(attempt.basis).font(.caption).foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

private struct PracticePad: View {
    let stage: PressPractice.Stage
    let elapsed: TimeInterval
    let settings: LongPressSettings

    var body: some View {
        VStack(spacing: 10) {
            Label(settings.isValid ? stage.title : "시간 범위를 먼저 바로잡으세요",
                  systemImage: settings.isValid ? stage.symbol : "nosign")
                .font(.headline)
                .foregroundStyle(stage.color)
            Text(PressPractice.text(elapsed))
                .font(.system(size: 30, weight: .semibold, design: .rounded))
                .monospacedDigit()
            if settings.isValid {
                PracticeBar(elapsed: elapsed, timing: .configured(settings), color: stage.color)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 138)
        .background(RoundedRectangle(cornerRadius: 12).fill(stage.color.opacity(stage == .idle ? 0.07 : 0.16)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(stage.color.opacity(0.5)))
    }
}

/// Marks where the long press is recognized and, if it can be, cancelled.
private struct PracticeBar: View {
    let elapsed: TimeInterval
    let timing: PressTiming
    let color: Color

    private var total: TimeInterval { timing.cancel.isFinite ? timing.cancel * 1.15 : timing.long * 1.6 }

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(color).frame(width: proxy.size.width * fraction(elapsed))
                    mark.offset(x: proxy.size.width * fraction(timing.long))
                    if timing.cancel.isFinite {
                        mark.offset(x: proxy.size.width * fraction(timing.cancel))
                    }
                }
            }
            .frame(height: 10)
            HStack {
                Text("인식 \(seconds(timing.long))")
                Spacer()
                Text(timing.cancel.isFinite ? "취소 \(seconds(timing.cancel))" : "취소 없음 · 즉시 실행")
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
    }

    private var mark: some View {
        Rectangle().fill(.primary).frame(width: 2)
    }

    private func fraction(_ time: TimeInterval) -> CGFloat {
        CGFloat(min(1, max(0, time / total)))
    }
}

private extension PressPractice.Stage {
    var title: String {
        switch self {
        case .idle: "여기를 마우스로 누르고 계세요"
        case .short: "짧게 · 지금 떼면 짧게 실행"
        case .armed: "길게 · 지금 떼면 길게 실행"
        case .ran: "길게 실행됨 · 떼도 다시 실행하지 않음"
        case .cancelled: "취소됨 · 떼도 실행하지 않음"
        }
    }

    var symbol: String {
        switch self {
        case .idle: "cursorarrow.click"
        case .short: "hand.tap"
        case .armed: "hand.tap.fill"
        case .ran: "bolt.fill"
        case .cancelled: "xmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .idle: .secondary
        case .short: .blue
        case .armed: .orange
        case .ran: .green
        case .cancelled: .red
        }
    }
}

private extension PressPractice.Outcome {
    var title: String {
        switch self {
        case .short: "짧게 실행"
        case .long: "길게 실행"
        case .immediateLong: "누르는 중 길게 실행"
        case .cancelled: "취소"
        case .interrupted: "연습 중단"
        }
    }

    var symbol: String {
        switch self {
        case .short: PressPractice.Stage.short.symbol
        case .long: PressPractice.Stage.armed.symbol
        case .immediateLong: PressPractice.Stage.ran.symbol
        case .cancelled: PressPractice.Stage.cancelled.symbol
        case .interrupted: "pause.circle"
        }
    }

    var color: Color {
        switch self {
        case .short: PressPractice.Stage.short.color
        case .long: PressPractice.Stage.armed.color
        case .immediateLong: PressPractice.Stage.ran.color
        case .cancelled: PressPractice.Stage.cancelled.color
        case .interrupted: .secondary
        }
    }
}

private extension PressPractice.Attempt {
    var summary: String {
        guard let released else { return "떼기 전 중단 · \(outcome.title)" }
        return "\(PressPractice.text(released))에 뗌 · \(outcome.title)"
    }

    var basis: String {
        let cancel = settings.cancellationEnabled ? "취소 \(seconds(settings.cancellation))" : "취소 없음"
        return "기준: 인식 \(seconds(settings.recognition)) · \(cancel)"
    }
}

/// Reports presses with the time of the event itself, so a busy main thread cannot distort them.
private struct PressArea: NSViewRepresentable {
    let isEnabled: Bool
    let onPress: (TimeInterval) -> Void
    let onRelease: (TimeInterval) -> Void
    let onLeave: () -> Void

    func makeNSView(context: Context) -> PressView { PressView(area: self) }
    func updateNSView(_ view: PressView, context: Context) { view.area = self }

    final class PressView: NSView {
        var area: PressArea
        private var isDown = false

        init(area: PressArea) {
            self.area = area
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            guard area.isEnabled else { return }
            isDown = true
            area.onPress(event.timestamp)
        }

        override func mouseDragged(with event: NSEvent) {
            guard isDown, !bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            isDown = false
            area.onLeave()
        }

        override func mouseUp(with event: NSEvent) {
            guard isDown else { return }
            isDown = false
            area.onRelease(event.timestamp)
        }
    }
}
