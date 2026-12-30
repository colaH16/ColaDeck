import DeckCore
import SwiftUI

/// What a restore would leave to check, before it is applied.
struct RestoreOutcomeRows: View {
    let preview: RestorePreview

    var body: some View {
        if !preview.outcomeSummary.isEmpty {
            Label(preview.outcomeSummary, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
        ForEach(preview.targets, id: \.target) { result in
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "\(RestoreOutcome.unverified) · \(result.target.title)").fontWeight(.medium)
                Text("동작은 그대로 복원합니다. \(result.cause.text)").font(.caption)
                // Tells targets with the same name apart.
                Text(verbatim: (result.target.path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text(verbatim: "사용 위치 \(result.locations.count)곳\n" + result.locations.map(\.text).joined(separator: "\n"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        ForEach(Array(preview.keyResults.enumerated()), id: \.offset) { _, result in
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "\(result.outcome) · \(result.title)").fontWeight(.medium)
                Text(result.retained ? "백업 키를 온전히 복원할 수 없어 현재 키를 그대로 둡니다."
                     : "아래 연결은 복원하지 않습니다. 복원한 뒤 다시 지정하세요.").font(.caption)
                Text(verbatim: result.place + "\n" + result.fields.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Shown in the editor while a restore has left something to check.
struct RestoreIssueBadge: View {
    @ObservedObject var tracker: RestoreIssueTracker
    @ObservedObject var model: EditorModel
    @State private var isOpen = false

    var body: some View {
        // A container of its own, so the open list survives solving its last item.
        HStack(spacing: 0) {
            if !model.isProtected && !model.preview && !tracker.items.isEmpty {
                Button { isOpen = true } label: {
                    Label("복원 확인 \(tracker.items.count)건", systemImage: "exclamationmark.arrow.circlepath")
                        .foregroundStyle(.orange)
                }
                .fixedSize()
                .disabled(model.diagnostic != nil)
                .help("백업 복원 후 확인하거나 다시 지정할 항목을 봅니다.")
                .accessibilityIdentifier("restore.issues")
            }
        }
        .sheet(isPresented: $isOpen) { RestoreIssueSheet(tracker: tracker, model: model) }
    }
}

private struct RestoreIssueSheet: View {
    @ObservedObject var tracker: RestoreIssueTracker
    @ObservedObject var model: EditorModel
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("복원 후 확인할 항목").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text("위치를 누르면 해당 키를 편집기에서 엽니다. 동작은 실행하지 않고 저장하지 않은 입력도 유지합니다.")
                .font(.callout).foregroundStyle(.secondary)
            if model.isProtected || model.preview { EmptyView() } else if tracker.items.isEmpty {
                Label("확인할 항목이 없습니다.", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(tracker.items) { row($0) }.accessibilityIdentifier("restore.issues.list")
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.orange) }
            HStack {
                Button("대상 다시 확인") { tracker.revalidate() }
                Spacer()
                Button("닫기", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 580, height: 480)
        .onChange(of: model.isProtected) { if model.isProtected { dismiss() } }
        .onAppear { tracker.revalidate() }
    }

    private func row(_ item: RestoreIssueItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: "\(item.outcome) · \(item.title)").fontWeight(.medium)
                Spacer(minLength: 8)
                Button("목록에서 제거") { tracker.dismiss(item) }
                    .controlSize(.small)
                    .help("키는 바꾸지 않고 이 알림만 지웁니다.")
            }
            Text(verbatim: item.detail).font(.caption).foregroundStyle(.secondary)
            ForEach(Array(item.locations.enumerated()), id: \.offset) { _, location in
                if location.slots.count == 1, let slot = location.slots.first {
                    link(location.text, to: slot)
                } else {
                    Text(verbatim: location.text).font(.caption)
                    ForEach(location.slots, id: \.self) { slot in
                        link(BoardPlace.location(of: slot.index, on: slot.page, in: model.layout), to: slot)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func link(_ text: String, to slot: EditorSlot) -> some View {
        Button {
            if model.openRestoredKey(slot) { dismiss() } else { problem = model.status.text }
        } label: {
            Label { Text(verbatim: text) } icon: { Image(systemName: "arrow.right.circle") }
        }
        .buttonStyle(.link)
        .font(.caption)
        .accessibilityHint("이 키를 편집기에서 엽니다.")
    }
}
