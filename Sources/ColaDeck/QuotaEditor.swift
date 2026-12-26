import DeckCore
import SwiftUI

// MARK: - Names

extension QuotaTarget {
    static let actionTitle = "AI 사용량 새로고침"
    static let symbol = "arrow.clockwise"

    var editorTitle: String {
        switch self {
        case .claudeMax: "Claude Max"
        case .claudePro: "Claude Pro"
        case .codex: "Codex"
        case .all: "모든 계정"
        }
    }

    /// What a key does, with its account.
    var refreshTitle: String { "\(Self.actionTitle)(\(editorTitle))" }

    /// The title suggested for a blank key.
    var suggestedTitle: String { self == .all ? "AI 사용량" : editorTitle }

    /// Where a refresh gets its values. The source itself is chosen per account, not per key.
    var sourceHelp: String {
        let source = self == .all ? "계정마다 선택한 출처" : "이 계정에 선택한 출처"
        return "\(source)에서 확인합니다. 모델은 호출하지 않습니다. 출처는 ‘설정 > AI 사용량 설정’에서 바꿉니다."
    }
}

// MARK: - Edits

extension TileDraft {
    /// Binds a refresh the user picked, without permission to run while locked. Returns false if
    /// nothing changes. Names follow the same rules as in `chooseOBS`.
    mutating func chooseQuota(_ target: QuotaTarget, longPress: Bool) -> Bool {
        guard kind != .back, !(longPress && isHoldKey) else { return false }
        if case .quota(let current)? = boundAction(longPress: longPress), current.target == target { return false }
        let new = KeyAction.quota(QuotaBinding(target))
        if !longPress, case .quota(let old)? = action, followsTap(new), title == old.target.suggestedTitle {
            title = target.suggestedTitle
        }
        suggest(title: target.suggestedTitle, symbol: QuotaTarget.symbol)
        bind(new, longPress: longPress)
        return true
    }
}

extension EditorModel {
    func chooseQuota(_ target: QuotaTarget, longPress: Bool) {
        guard !readOnly else { return }
        var updated = draft
        if updated.chooseQuota(target, longPress: longPress) { draft = updated }
    }

    /// Only opens the refresh. Its account is never picked for the user, so the key keeps its action,
    /// display and permissions until `chooseQuota`, and cannot be saved before that.
    /// A refresh that the gesture already has stays as it is.
    func openQuota(longPress: Bool, with modeSwitch: inout InputModeSwitch) {
        // A hold key takes no long press, so there would be no way to finish the choice.
        guard !readOnly, draft.kind != .back, !(longPress && draft.isHoldKey) else { return }
        if case .quota? = draft.boundAction(longPress: longPress) {
            modeSwitch.open(nil, longPress: longPress)
        } else {
            modeSwitch.open(.quota, longPress: longPress)
        }
        // The inspector keeps this up to date, but saving must not get ahead of it.
        setIncomplete(modeSwitch.isUnfinished(for: draft))
    }

    /// Whether this gesture may refresh while locked. Never decides whether a value is shown then.
    func setQuotaLocked(_ allowed: Bool, longPress: Bool) {
        var updated = draft
        guard !readOnly, updated.visible, case .quota(var binding)? = updated.boundAction(longPress: longPress),
              binding.allowLocked != allowed else { return }
        binding.allowLocked = allowed
        updated.bind(.quota(binding), longPress: longPress)
        draft = updated
    }
}

// MARK: - Views

private struct QuotaNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The account and lock permission of one gesture that refreshes AI usage. Without an account yet,
/// it only asks for one.
struct QuotaEditor: View {
    @ObservedObject var model: EditorModel
    let longPress: Bool

    private var binding: QuotaBinding? {
        guard case .quota(let value)? = model.draft.boundAction(longPress: longPress) else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("계정", selection: Binding(get: { binding?.target }, set: { choose($0) })) {
                if binding == nil { Text("계정 선택").tag(nil as QuotaTarget?) }
                ForEach(QuotaTarget.allCases, id: \.self) { Text($0.editorTitle).tag(Optional($0)) }
            }
            if let binding {
                QuotaNote(text: binding.target.sourceHelp)
                Toggle("잠금 중 조회 허용", isOn: Binding(
                    get: { binding.allowLocked }, set: { model.setQuotaLocked($0, longPress: longPress) }
                ))
                .disabled(!model.draft.visible)
                QuotaNote(text: model.draft.visible
                    ? "켜면 잠금 중에도 누구나 새로고침할 수 있습니다. 잠금 중 상태 표시를 허용해 저장한 계정만 조회하며, 이 설정으로 값이 보이지는 않습니다."
                    : "‘잠금 중 표시’를 먼저 켜세요.")
            }
        }
    }

    private func choose(_ target: QuotaTarget?) {
        guard let target else { return }
        model.chooseQuota(target, longPress: longPress)
    }
}

/// The last known usage of one account. Only reads the coordinator, and never starts a fetch.
struct QuotaReadout: View {
    @ObservedObject var monitor: QuotaCoordinator
    let target: QuotaTarget
    /// In the locked preview, for a key that may not show its value.
    let isHidden: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if isHidden {
                Text("잠금 중 숨김")
            } else {
                // Ages and remaining times also change without an event.
                TimelineView(.periodic(from: .now, by: DisplayRefresh.interval)) { _ in
                    Text(monitor.presentation(target, at: Date()).detail)
                        .font(.callout.monospacedDigit())
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            QuotaNote(text: "\(target.sourceHelp) 저장한 표시는 5분마다 자동으로 확인합니다.")
        }
    }
}
