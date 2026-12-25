import SwiftUI

/// Replaces the board while it cannot be loaded. Details stay hidden until the Mac is unlocked.
struct BoardFailureView: View {
    @ObservedObject var model: EditorModel
    let diagnostic: BoardDiagnostic
    var copier = DiagnosticCopier.system

    @State private var unlocked = false
    @State private var outcome: DiagnosticCopier.Outcome?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("배치를 열지 못해 보호 중입니다", systemImage: "lock.shield.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.orange)
            Text("모든 키 동작과 배치 저장을 중지했습니다. 이전 배치나 예시 배치로 대신 실행하지 않습니다.")
                .fixedSize(horizontal: false, vertical: true)
            if unlocked {
                details
            } else {
                Text("Mac 잠금을 해제하면 진단 내용이 표시됩니다.").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: diagnostic.id) { outcome = nil }
        .task {
            while !Task.isCancelled {
                let current = ConsoleSession.current() == .unlocked
                if unlocked != current { unlocked = current }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @ViewBuilder private var details: some View {
        ScrollView(.vertical) {
            Text(verbatim: diagnostic.summary)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        }
        .frame(maxHeight: 230)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.3)))
        .accessibilityLabel("진단 내용")
        HStack(spacing: 10) {
            Button("다시 불러오기") {
                guard isUnlocked() else { return }
                model.reload()
            }
            .buttonStyle(.borderedProminent)
            Button("진단 내용 복사") {
                guard isUnlocked() else { return }
                outcome = copier.copy(diagnostic)
            }
            if let outcome {
                Label(outcome.text, systemImage: outcome == .copied ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(outcome == .copied ? Color.green : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        Text("진단 내용은 자동으로 전송하거나 복사하지 않으며, 파일로 저장하지 않습니다. 배치를 불러온 뒤 MK.2를 직접 다시 연결하세요.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func isUnlocked() -> Bool {
        unlocked = ConsoleSession.current() == .unlocked
        return unlocked
    }
}
