import DeckCore
import SwiftUI

/// Replaces the board while it cannot be loaded. Details stay hidden until the Mac is unlocked.
struct BoardFailureView: View {
    @ObservedObject var model: EditorModel
    let diagnostic: BoardDiagnostic
    var device: DeckController? = nil
    @State private var restoring = false
    var copier = DiagnosticCopier.system

    @State private var unlocked = false
    @State private var outcome: DiagnosticCopier.Outcome?
    @State private var confirmsDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("배치를 열지 못해 보호 중입니다", systemImage: "lock.shield.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.orange)
            Text(model.grid == .mk2
                 ? "모든 키 동작과 배치 저장을 중지했습니다. 이전 배치나 예시 배치로 대신 실행하지 않습니다."
                 : "D200 배치 저장을 중지했습니다. MK.2 배치와 동작에는 영향이 없습니다.")
                .fixedSize(horizontal: false, vertical: true)
            if unlocked {
                if let device {
                    Button("백업에서 복구…", systemImage: "clock.arrow.circlepath") { restoring = true }
                        .sheet(isPresented: $restoring) {
                            SettingsHub(model: model, device: device, section: .backups)
                        }
                }
                details
            } else {
                Text("Mac 잠금을 해제하면 진단 내용이 표시됩니다.").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: diagnostic.id) { outcome = nil }
        .onChange(of: unlocked) { if !unlocked { confirmsDiscard = false } }
        .confirmationDialog("보관 중인 입력 \(model.preservedInputCount)곳을 버릴까요?",
                            isPresented: $confirmsDiscard, titleVisibility: .visible) {
            Button("버리고 다시 불러오기", role: .destructive) {
                guard isUnlocked() else { return }
                model.reload()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("배치를 다시 열지 못해도 입력은 사라지며, 되돌릴 수 없습니다.")
        }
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
        let preserved = model.preservedInputCount
        if preserved > 0 {
            HStack(spacing: 10) {
                Label("저장하지 않은 입력 \(preserved)곳을 보관 중입니다. 앱을 종료하면 사라집니다.", systemImage: "tray.full.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("버리고 다시 불러오기…", role: .destructive) {
                    guard isUnlocked() else { return }
                    confirmsDiscard = true
                }
                .fixedSize()
            }
        }
        HStack(spacing: 10) {
            Button(preserved > 0 ? "입력 유지하고 다시 불러오기" : "다시 불러오기") {
                guard isUnlocked() else { return }
                model.retryLoad()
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
        Text("진단 내용은 자동으로 전송하거나 복사하지 않으며, 파일로 저장하지 않습니다."
             + (model.grid == .mk2 ? " 배치를 불러온 뒤 MK.2를 직접 다시 연결하세요." : ""))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func isUnlocked() -> Bool {
        unlocked = ConsoleSession.current() == .unlocked
        return unlocked
    }
}
