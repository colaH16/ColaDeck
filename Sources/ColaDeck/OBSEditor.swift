import SwiftUI
import DeckCore

extension OBSAction {
    static let choices: [OBSAction] = [.launch, .buffer, .record]

    // Keep the original value in v3, even when editing the title of a legacy key.
    var unified: OBSAction { self == .saveReplay ? .buffer : self }

    var menuTitle: String {
        switch self {
        case .launch: title
        case .buffer, .saveReplay: "리플레이 시작·저장·종료"
        case .record: "녹화 시작·분할·종료"
        }
    }

    var title: String {
        switch self {
        case .launch: "OBS 실행"
        case .buffer: "리플레이 버퍼"
        case .saveReplay: "리플레이 저장"
        case .record: "녹화"
        }
    }

    var symbol: String {
        switch self {
        case .launch: "video.fill"
        case .buffer: "arrow.triangle.2.circlepath"
        case .saveReplay: "square.and.arrow.down.fill"
        case .record: "record.circle"
        }
    }

    var help: String {
        switch self {
        case .launch: "OBS가 꺼져 있을 때 실행만 합니다."
        case .buffer, .saveReplay:
            "짧게 누르면 버퍼를 시작하고, 이미 켜져 있으면 최근 구간을 저장합니다. 1.5초 이상 4초 미만에 떼면 저장 없이 버퍼를 종료합니다. 4초까지 누르면 취소됩니다."
        case .record: "짧게 누르면 녹화를 시작하고, 녹화 중에는 파일을 분할합니다. 1.5초 이상 누른 뒤 떼면 녹화를 종료합니다. 4초까지 계속 누르면 취소됩니다."
        }
    }
}

struct OBSEditor: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("OBS", selection: Binding(get: { model.draft.obs?.unified }, set: { action in
                var draft = model.draft
                guard draft.kind == .regular, draft.ha == nil, draft.discord == nil,
                      draft.obs?.unified != action else { return }
                if let action {
                    if draft.title.isEmpty || draft.title == draft.obs?.title { draft.title = action.title }
                    if draft.symbol == draft.obs?.symbol || draft.symbol == TileDraft.blank.symbol {
                        draft.symbol = action.symbol
                    }
                }
                draft.action = action.map(KeyAction.obs)
                model.draft = draft
            })) {
                Text("없음").tag(nil as OBSAction?)
                ForEach(OBSAction.choices, id: \.self) { item in
                    Text(item.menuTitle).tag(Optional(item))
                }
            }
            if let action = model.draft.obs {
                Text(action.help).font(.caption).foregroundStyle(.secondary)
                if action != .launch {
                    Text("OBS가 꺼져 있으면 첫 누름으로 실행만 합니다. 잠금 중에는 제어할 수 없습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !model.usesV3 {
                        Label("저장하면 배치가 v3로 전환됩니다. 기존 파일은 사본으로 보관합니다. 구버전에서는 사본 시점까지만 복구할 수 있습니다.", systemImage: "externaldrive.badge.timemachine")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        }
    }
}
