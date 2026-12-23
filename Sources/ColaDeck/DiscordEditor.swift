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
}

struct DiscordEditor: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Discord", selection: Binding(get: { model.draft.discord?.action }, set: { action in
                var draft = model.draft
                guard draft.kind == .regular, draft.ha == nil, action != draft.discord?.action else { return }
                draft.discord = action.map { DiscordBinding($0) }
                if let action {
                    draft.title = action.title
                    draft.symbol = action.symbol
                }
                model.draft = draft
            })) {
                Text("없음").tag(nil as DiscordAction?)
                ForEach(DiscordAction.allCases, id: \.self) { action in
                    Text(action.title).tag(Optional(action))
                }
            }
            if let binding = model.draft.discord {
                if binding.action == .mute {
                    Toggle("잠금 중 음소거 허용", isOn: Binding(
                        get: { model.draft.discord?.muteWhileLocked == true },
                        set: { if model.draft.visible { model.draft.discord?.muteWhileLocked = $0 } }
                    )).disabled(!model.draft.visible)
                    Text("표시와 허용을 모두 켜면 누구나 잠금 중 마이크를 끌 수 있습니다. 다시 열 수는 없습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if binding.action.temporary {
                    Text(binding.action == .talk
                         ? "눌러서 말하기로 전환합니다. 누르는 동안만 마이크를 열고 떼면 음소거합니다. 이동한 방에도 목소리가 들릴 수 있습니다."
                         : "음성 감지로 전환합니다. 원래 음소거였어도 떼면 마이크가 열립니다. 이동한 방에도 목소리가 들릴 수 있습니다.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }
}
