import SwiftUI

struct DiscordSettings: View {
    static let developerPortal = URL(string: "https://discord.com/developers/applications")!

    @ObservedObject var discord: DiscordClient
    @Environment(\.dismiss) private var dismiss
    @AppStorage("restoreDiscordOnLaunch") private var restoreOnLaunch = false
    @State private var appID = ""
    @State private var saveLogin = false
    @State private var confirmDelete = false

    private var trimmedID: String { appID.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validID: Bool {
        (16...20).contains(trimmedID.utf8.count) && trimmedID.utf8.allSatisfy { (48...57).contains($0) }
    }
    private var statusColor: Color {
        if discord.warning { return .orange }
        if discord.ready { return .green }
        return discord.active ? .yellow : .secondary
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("상태") {
                    Label {
                        Text(verbatim: discord.status)
                    } icon: {
                        Image(systemName: discord.warning ? "exclamationmark.triangle.fill" : "circle.fill")
                            .foregroundStyle(statusColor)
                    }
                    if discord.warning {
                        note("마이크 상태를 확인하지 못했습니다. Discord에서 실제 상태를 확인한 뒤 ‘다시 확인’을 누르세요.")
                    }
                    HStack {
                        Button("마이크 상태 다시 확인") { discord.recheck() }
                            .disabled(!discord.active)
                        Spacer()
                        Button(discord.active && !discord.ready ? "연결 취소" : "연결 해제") { discord.disconnect() }
                            .disabled(!discord.active)
                    }
                }
                Section("새로 연결") {
                    HStack {
                        TextField("애플리케이션 ID", text: $appID, prompt: Text("숫자 16~20자리"))
                            .autocorrectionDisabled()
                            .disabled(discord.active)
                        Link(destination: Self.developerPortal) {
                            Label("개발자 포털 열기", systemImage: "arrow.up.right.square")
                        }
                        .buttonStyle(.link)
                        .fixedSize()
                    }
                    if !trimmedID.isEmpty && !validID {
                        Text("애플리케이션 ID는 16~20자리 숫자여야 합니다.").font(.caption).foregroundStyle(.red)
                    }
                    Toggle("로그인 정보를 키체인에 저장", isOn: $saveLogin).toggleStyle(.checkbox)
                        .disabled(discord.active)
                    Button("Discord PTB로 연결") { discord.connect(appID: trimmedID, save: saveLogin) }
                        .disabled(discord.active || !validID)
                    note("PTB가 열리면 승인 요청을 확인하세요.")
                    note("개발자 포털에서 앱을 선택하고 General Information의 Application ID를 복사하세요. 개인 앱 소유자나 승인된 테스터로 로그인하세요.")
                    note("개발자 설정에서 리디렉션 주소로 http://localhost 를 등록하세요. 클라이언트 시크릿은 필요하지 않으며 입력해서도 안 됩니다.")
                }
                Section("저장된 로그인") {
                    Toggle("앱 시작 시 자동으로 연결", isOn: $restoreOnLaunch)
                    note("자동 연결은 키체인에 저장된 로그인이 있을 때만 작동합니다.")
                    HStack {
                        Button("저장된 로그인으로 연결") { discord.restore() }
                        Spacer()
                        Button("저장된 로그인 삭제…", role: .destructive) { confirmDelete = true }
                    }
                    .disabled(discord.active)
                }
                Section("마이크 동작 안내") {
                    note("연결을 해제하거나 다시 연결하면 Discord의 마이크 설정이 바뀔 수 있습니다. 통화 전에 상태를 확인하세요.")
                    note("말하기 키는 Discord를 눌러서 말하기로 전환합니다. 누르는 동안만 말하고, 손을 떼면 이 모드를 유지하고 음소거합니다.")
                    note("임시 음소거 키는 음성 감지로 전환합니다. 원래 음소거였어도 손을 떼면 마이크가 열립니다. 방을 옮긴 경우 새 방에서 목소리가 들릴 수 있습니다.")
                    note("잠금 상태에서는 직접 허용한 동작만 실행됩니다.")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 540, height: 580)
        .confirmationDialog("저장된 로그인을 삭제할까요?", isPresented: $confirmDelete) {
            Button("삭제", role: .destructive) {
                guard !discord.active else { return }
                restoreOnLaunch = false
                discord.forget()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("앱 시작 시 자동 연결도 함께 꺼집니다.")
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
