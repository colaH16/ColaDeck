import DeckCore
import SwiftUI

extension DiscordAction {
    var title: String {
        switch self {
        case .mute: "음소거"
        case .deafen: "듣기 차단"
        case .talk: "누르는 동안 말하기"
        case .silence: "임시 음소거"
        }
    }
    var symbol: String {
        switch self {
        case .mute: "mic.fill"
        case .deafen: "headphones"
        case .talk: "waveform"
        case .silence: "mic.slash.fill"
        }
    }
    var face: FaceSuggestion { FaceSuggestion(title: title, symbol: symbol) }
}

extension TileDraft {
    /// Binds an action the user picked, and returns false if `mode` or the slot cannot hold it.
    /// Names and icons of new keys are replaced only if blank or left over from the previous Discord
    /// action, and a state that stays on the key keeps them.
    mutating func chooseDiscord(_ action: DiscordAction, mode: KeyInputMode, longPress: Bool) -> Bool {
        guard kind != .back, mode.allows(action), !(longPress && (mode == .hold || isHoldKey)) else { return false }
        var old: FaceSuggestion?
        if case .discord(let current)? = boundAction(longPress: longPress) {
            if current.action == action { return false }
            old = current.action.face
        }
        let new = KeyAction.discord(DiscordBinding(action))
        suggest(action.face, for: new, replacing: old, longPress: longPress)
        bind(new, longPress: longPress)
        return true
    }
}

struct DiscordEditor: View {
    @ObservedObject var model: EditorModel
    let longPress: Bool
    let mode: KeyInputMode
    let onSwitch: (KeyInputMode) -> Void

    /// Nil while the draft still holds an action of the other mode.
    private var binding: DiscordBinding? {
        guard case .discord(let value)? = model.draft.boundAction(longPress: longPress),
              mode.allows(value.action) else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Discord", selection: Binding(get: { binding?.action }, set: { choose($0) })) {
                if binding == nil { Text("동작 선택").tag(nil as DiscordAction?) }
                ForEach(DiscordAction.allCases, id: \.self) { action in
                    Text(action.title).selectionDisabled(!mode.allows(action)).tag(Optional(action))
                }
            }
            if let binding { details(binding.action) }
            if mode == .hold && model.draft.longAction != nil {
                note("동작을 고르면 길게 누르기 할당이 해제됩니다.", .orange)
            }
            modeHint
        }
    }

    @ViewBuilder private var modeHint: some View {
        switch mode {
        case .press:
            note("‘누르는 동안 말하기’와 ‘임시 음소거’는 입력 방식이 ‘누르는 동안’일 때만 고를 수 있습니다.", .secondary)
            Button("‘누르는 동안’으로 전환") { onSwitch(.hold) }.controlSize(.small)
        case .hold:
            note("‘음소거’, ‘듣기 차단’, 다른 서비스와 이동 동작, 길게 누르기는 ‘클릭 · 롱클릭’에서만 쓸 수 있습니다.", .secondary)
            Button("‘클릭 · 롱클릭’으로 전환") { onSwitch(.press) }.controlSize(.small)
        }
    }

    @ViewBuilder private func details(_ action: DiscordAction) -> some View {
        switch action {
        case .mute:
            Toggle("잠금 중 음소거 허용", isOn: Binding(
                get: { model.draft.visible && binding?.muteWhileLocked == true },
                set: { allowLocked($0) }
            )).disabled(!model.draft.visible)
            note("표시와 허용을 모두 켜면 누구나 잠금 중 마이크를 끌 수 있습니다. 다시 열 수는 없습니다.", .secondary)
        case .deafen:
            EmptyView()
        case .talk:
            note("눌러서 말하기로 전환합니다. 누르는 동안만 마이크를 열고 떼면 음소거합니다. 이동한 방에도 목소리가 들릴 수 있습니다.", .orange)
        case .silence:
            note("음성 감지로 전환합니다. 원래 음소거였어도 떼면 마이크가 열립니다. 이동한 방에도 목소리가 들릴 수 있습니다.", .orange)
        }
    }

    private func note(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    private func choose(_ action: DiscordAction?) {
        var draft = model.draft
        guard let action, draft.chooseDiscord(action, mode: mode, longPress: longPress) else { return }
        model.draft = draft
    }

    private func allowLocked(_ allowed: Bool) {
        var draft = model.draft
        guard draft.visible, var binding, binding.action == .mute else { return }
        binding.muteWhileLocked = allowed
        draft.bind(.discord(binding), longPress: longPress)
        model.draft = draft
    }
}
