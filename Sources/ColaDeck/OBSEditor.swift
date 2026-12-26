import SwiftUI
import DeckCore

extension OBSAction {
    static let choices: [OBSAction] = [.launch, .buffer, .record]

    var menuTitle: String {
        switch self {
        case .launch: title
        case .buffer: "리플레이 시작·저장·종료"
        case .record: "녹화 시작·분할·종료"
        }
    }

    /// The menu title when the long press no longer stops the output.
    var singleTitle: String {
        switch self {
        case .launch: title
        case .buffer: "리플레이 시작·저장"
        case .record: "녹화 시작·분할"
        }
    }

    var title: String {
        switch self {
        case .launch: "OBS 실행"
        case .buffer: "리플레이 버퍼"
        case .record: "녹화"
        }
    }

    var symbol: String {
        switch self {
        case .launch: "video.fill"
        case .buffer: "arrow.triangle.2.circlepath"
        case .record: "record.circle"
        }
    }

    var face: FaceSuggestion { FaceSuggestion(title: title, symbol: symbol) }

    var singleHelp: String {
        switch self {
        case .launch: "OBS가 꺼져 있을 때 실행만 합니다."
        case .buffer: "버퍼를 시작하고, 이미 켜져 있으면 최근 구간을 저장합니다."
        case .record: "녹화를 시작하고, 녹화 중에는 파일을 분할합니다."
        }
    }

    /// Help for the integrated key, whose long press stops the output.
    func integratedHelp(timing: PressTiming) -> String {
        guard self != .launch else { return singleHelp }
        let stop = self == .buffer ? "저장 없이 버퍼를 종료합니다" : "녹화를 종료합니다"
        let long = PressTiming.inspectorSeconds(timing.long)
        if timing.actsWhileHeld {
            return "짧게 누르면 \(singleHelp) \(long)가 되면 손을 떼기 전에 \(stop). 취소할 수 없습니다."
        }
        let cancel = PressTiming.inspectorSeconds(timing.cancel)
        return "짧게 누르면 \(singleHelp) \(long) 이상 \(cancel) 미만으로 누른 뒤 떼면 \(stop). \(cancel)부터는 취소됩니다."
    }
}

extension TileDraft {
    /// Binds an action the user picked, and returns false if nothing changes.
    /// Names and icons follow the same rules as in `chooseDiscord`.
    mutating func chooseOBS(_ action: OBSAction, longPress: Bool) -> Bool {
        guard kind != .back, boundAction(longPress: longPress) != .obs(action) else { return false }
        var old: FaceSuggestion?
        if case .obs(let current)? = boundAction(longPress: longPress) { old = current.face }
        suggest(action.face, for: .obs(action), replacing: old, longPress: longPress)
        bind(.obs(action), longPress: longPress)
        return true
    }
}

struct OBSEditor: View {
    @ObservedObject var model: EditorModel
    var longPress = false

    private var current: OBSAction? {
        guard case .obs(let value)? = model.draft.boundAction(longPress: longPress) else { return nil }
        return value
    }

    private var isIntegrated: Bool {
        !longPress && model.draft.longAction == nil && !model.draft.suppressDefaultLong
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("OBS", selection: Binding(get: { current }, set: { choose($0) })) {
                if current == nil { Text("동작 선택").tag(nil as OBSAction?) }
                ForEach(OBSAction.choices, id: \.self) { item in
                    Text(isIntegrated ? item.menuTitle : item.singleTitle).tag(Optional(item))
                }
            }
            if let current { details(current) }
        }
    }

    @ViewBuilder private func details(_ action: OBSAction) -> some View {
        if isIntegrated, let state = model.longPressState {
            let help = action.integratedHelp(timing: state.timing)
            note(state.needsConfirmation ? "저장 확인 후: \(help)" : help)
        } else {
            note(action.singleHelp)
        }
        if action != .launch {
            note("OBS가 꺼져 있으면 첫 누름으로 실행만 합니다. 잠금 중에는 제어할 수 없습니다.")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func choose(_ action: OBSAction?) {
        var draft = model.draft
        guard let action, draft.chooseOBS(action, longPress: longPress) else { return }
        model.draft = draft
    }
}
