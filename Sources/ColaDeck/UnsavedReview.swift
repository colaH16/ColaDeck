import Accessibility
import SwiftUI

// MARK: - Edit bar

/// Undo, redo and all unsaved input of the board, on any page.
struct EditBar: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var session: EditorSession
    let issues: RestoreIssueTracker

    var body: some View {
        let count = model.unsavedLocations.count
        HStack(spacing: 8) {
            button("실행 취소", symbol: "arrow.uturn.backward", keys: "⌘Z", target: session.undoTarget(in: model),
                   command: .undo)
            button("다시 실행", symbol: "arrow.uturn.forward", keys: "⇧⌘Z", target: session.redoTarget(in: model),
                   command: .redo)
            Spacer(minLength: 8)
            RestoreIssueBadge(tracker: issues, model: model)
            Button { session.startReview() } label: {
                Label(count == 0 ? "저장 안 된 입력 없음" : "저장 안 됨 \(count)곳",
                      systemImage: count == 0 ? "checkmark.circle" : "pencil.circle.fill")
                    .foregroundStyle(count == 0 ? Color.secondary : Color.orange)
            }
            .fixedSize()
            .disabled(count == 0)
            .help("저장하지 않은 키의 위치를 확인합니다.")
            Button("모두 저장") { session.saveAll(in: model) }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .fixedSize()
                .disabled(count == 0 || model.readOnly)
                .help(model.saveAllBlock ?? "모든 페이지와 폴더의 입력을 저장합니다. (⌥⌘S)")
        }
        .controlSize(.small)
        .font(.system(size: 11))
        .padding(.horizontal, 18)
        .frame(height: 32)
        .background(HistoryKeys { perform($0) })
    }

    private func button(_ name: String, symbol: String, keys: String, target: String?,
                        command: HistoryCommand) -> some View {
        let text = target.map { "\(name): \($0)" } ?? name
        return Button { _ = perform(command) } label: {
            Label(text, systemImage: symbol).lineLimit(1).truncationMode(.middle)
        }
        .disabled(target == nil)
        .help("\(text) (\(keys))")
        .accessibilityLabel(text)
    }

    private func perform(_ command: HistoryCommand) -> Bool {
        guard session.perform(command, in: model) else { return false }
        if model.historyWarning == nil { AccessibilityNotification.Announcement(model.status.text).post() }
        return true
    }
}

// MARK: - Review

/// Lists the unsaved input, by itself or before the board is reloaded.
struct UnsavedReviewSheet: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var session: EditorSession
    let purpose: EditorSession.Purpose

    var body: some View {
        if model.timingComparison != nil {
            TimingComparisonSheet(model: model) { session.confirmTiming(in: model) }
        } else {
            review
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(purpose == .reload ? "저장하지 않은 입력이 있습니다" : "저장하지 않은 입력")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text(purpose == .reload ? "다시 불러오면 아래 입력이 사라집니다." : "저장하기 전에는 기기에 반영되지 않습니다.")
                .foregroundStyle(.secondary)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(model.unsavedLocations.enumerated()), id: \.offset) { _, location in
                        row(location)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
            if let reason = session.failure ?? model.saveAllBlock {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            buttons
        }
        .padding(20)
        .frame(width: 520, height: 420)
        .onChange(of: session.failure, initial: true) {
            if let reason = session.failure { AccessibilityNotification.Announcement(reason).post() }
        }
    }

    private func row(_ location: String) -> some View {
        HStack {
            Text(location).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if !model.isProtected, session.slot(of: location, in: model) != nil {
                Button("열기") { session.open(location, in: model) }
                    .controlSize(.small)
                    .accessibilityLabel("\(location) 열기")
            }
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            Button(purpose == .reload ? "취소" : "닫기", role: .cancel) { session.dismissSheet(in: model) }
                .keyboardShortcut(.cancelAction)
            if purpose == .reload {
                Button("버리고 다시 불러오기", role: .destructive) { session.discardAndReload(model) }
            }
            if model.saveAllBlock == nil {
                Button(purpose == .reload ? "모두 저장 후 다시 불러오기" : "모두 저장") { session.saveAll(in: model) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

// MARK: - History warning

/// Undoing or redoing would give keys back what they may do while the Mac is locked.
struct HistoryWarningSheet: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(model.historyHasTargetWarnings ? "복원 대상과 권한을 확인하세요" : "잠금 중 권한을 되살릴까요?", systemImage: "lock.trianglebadge.exclamationmark.fill")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            ScrollView(.vertical) {
                Text(model.historyWarning ?? "")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("확인하기 전에는 아무것도 바꾸지 않습니다.").foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("취소", role: .cancel) { model.cancelHistory() }
                    .keyboardShortcut(.cancelAction)
                Button(model.historyHasTargetWarnings ? "확인 후 적용" : "권한 되살리기") { model.confirmHistory() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460, height: 260)
    }
}
