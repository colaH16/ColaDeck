import DeckCore
import SwiftUI

/// AC-056. Used both before applying the profile and when repairing an inactive key later.
struct ImportDraftEditor: View {
    let draft: ImportDraft
    @ObservedObject var model: EditorModel
    let onChange: (ImportDraft) -> Void
    @EnvironmentObject private var home: HomeAssistant
    @State private var editing: ImportDraftStep?
    @State private var message: String?

    var body: some View {
        switch draft {
        case .media(let selected):
            Picker("미디어 동작", selection: Binding(
                get: { selected }, set: { onChange(.media($0)) }
            )) {
                Text("선택 안 함").tag(nil as MediaAction?)
                ForEach(MediaAction.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
            }
            if let selected { Text(selected.help).font(.caption).foregroundStyle(.secondary) }
        case .multi(let steps):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            if let command = step.command {
                                Text(verbatim: command.multiTitle)
                                if let text = Self.detail(command, in: steps) {
                                    Text(verbatim: text).font(.caption).foregroundStyle(.secondary)
                                }
                            } else {
                                Text(step.prompt).foregroundStyle(.orange)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if step.kind != .unsupported {
                            Button(step.command == nil ? "지정…" : "수정…") { editing = step }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("\(index + 1)단계 수정")
                        }
                    }
                }
                if let message { Text(message).foregroundStyle(.orange) }
                if draft.delayExceedsLimit {
                    Text("대기 시간 합계를 60초 미만으로 줄이세요.").foregroundStyle(.orange)
                } else if !draft.isComplete { Text("모든 단계를 확인해야 이 키를 승인할 수 있습니다.").font(.caption) }
            }
            .font(.callout)
            .sheet(item: $editing) { step in
                let prior = steps.prefix { $0.id != step.id }
                let earlier = prior.compactMap { item in item.command.map { MultiStep(id: item.id, command: $0) } }
                let origins = prior.enumerated().compactMap { index, item -> MultiStepOrigin? in
                    guard let path = item.command?.openedAppPath else { return nil }
                    return MultiStepOrigin(id: item.id, number: index + 1, name: MultiStepOrigin.appName(path))
                }
                MultiStepSheet(step: step.command.map { MultiStep(id: step.id, command: $0) },
                               earlier: earlier, board: model.layout, home: home, model: model,
                               imported: step, importedOrigins: origins) { replacement in
                    guard let next = draft.replacing(step.id, with: replacement.command) else {
                        message = "가져올 수 없는 설정입니다. 웹 주소에 추가 값이 있는지 확인하세요."
                        return
                    }
                    message = nil
                    onChange(next)
                }
            }
        }
    }

    nonisolated static func detail(_ command: MultiCommand, in steps: [ImportDraftStep]) -> String? {
        switch command {
        case .local(.openApp(let app), _): "\(app.path) · \(app.bundleID)"
        case .local(.file(let path), _), .local(.folder(let path), _), .local(.url(let path), _): path
        case .local(.shortcut(let binding), _):
            if case .application(let id, let path) = binding.target { "\(path) · \(id)" } else { nil }
        case .shortcut(_, let id):
            steps.firstIndex { $0.id == id }.map { "\($0 + 1)단계에서 연 앱으로 보냅니다." }
        case .local(.media(let media), _): media.help
        default: nil
        }
    }
}

private extension ImportDraftStep {
    var prompt: String {
        switch kind {
        case .shortcut: "단축키\(suggestedChord.map { " " + $0.label } ?? "") · 받는 앱 확인 필요"
        case .open: "열 대상 확인 필요"
        case .media: "미디어 동작 선택 필요"
        case .delay: "대기 시간 지정 필요"
        case .unsupported: "지원하지 않는 단계 · 목록 실행 불가"
        }
    }
}
