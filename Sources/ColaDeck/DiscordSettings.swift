import SwiftUI

@MainActor
struct DiscordSettings: View {
    nonisolated static let developerPortal = URL(string: "https://discord.com/developers/applications")!

    @ObservedObject var discord: DiscordClient
    @StateObject private var controls: ServiceControls
    @State private var appID = ""
    @State private var saveLogin = false

    init(discord: DiscordClient) {
        self.discord = discord
        _controls = StateObject(wrappedValue: ServiceControls(discord: discord))
    }

    private var trimmedID: String { appID.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validID: Bool {
        (16...20).contains(trimmedID.utf8.count) && trimmedID.utf8.allSatisfy { (48...57).contains($0) }
    }
    private var locked: Bool { discord.active || discord.vaultBusy }

    var body: some View {
        Form {
            Section("상태") {
                Label {
                    Text(verbatim: discord.status)
                } icon: {
                    Image(systemName: discord.warning ? "exclamationmark.triangle.fill" : "circle.fill")
                        .foregroundStyle(discord.linkState.color)
                }
                if discord.warning {
                    SettingsNote("마이크 상태를 확인하지 못했습니다. Discord에서 실제 상태를 확인한 뒤 ‘다시 확인’을 누르세요.")
                }
                HStack {
                    Button("마이크 상태 다시 확인") { discord.recheck() }
                        .disabled(!discord.active)
                    Spacer()
                    Button(discord.active && !discord.ready ? "연결 취소" : "연결 해제") { controls.disconnect() }
                        .disabled(!discord.active)
                }
                DisconnectNotice(controls: controls)
                SettingsNote("연결한 뒤 Discord PTB가 꺼지면 ColaDeck이 실행 중인 동안 자동으로 다시 연결을 시도합니다.")
            }
            Section("새로 연결") {
                HStack {
                    TextField("애플리케이션 ID", text: $appID, prompt: Text("숫자 16~20자리"))
                        .autocorrectionDisabled()
                        .disabled(locked)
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
                    .disabled(locked)
                Button("Discord PTB로 연결") {
                    controls.clearNotice()
                    discord.connect(appID: trimmedID, save: saveLogin)
                }
                .disabled(locked || !validID)
                SettingsNote("PTB가 열리면 승인 요청을 확인하세요.")
                SettingsNote("개발자 포털에서 앱을 선택하고 General Information의 Application ID를 복사하세요. 개인 앱 소유자나 승인된 테스터로 로그인하세요.")
                SettingsNote("개발자 설정에서 리디렉션 주소로 http://localhost 를 등록하세요. 클라이언트 시크릿은 필요하지 않으며 입력해서도 안 됩니다.")
            }
            SavedLoginSection(controls: controls, canConnect: !discord.active, isBusy: discord.vaultBusy,
                              notice: discord.vaultNotice) { discord.restore() }
            Section("마이크 동작 안내") {
                SettingsNote("연결을 해제하거나 다시 연결하면 Discord의 마이크 설정이 바뀔 수 있습니다. 통화 전에 상태를 확인하세요.")
                SettingsNote("말하기 키는 Discord를 눌러서 말하기로 전환합니다. 누르는 동안만 말하고, 손을 떼면 이 모드를 유지하고 음소거합니다.")
                SettingsNote("임시 음소거 키는 음성 감지로 전환합니다. 원래 음소거였어도 손을 떼면 마이크가 열립니다. 방을 옮긴 경우 새 방에서 목소리가 들릴 수 있습니다.")
                SettingsNote("잠금 상태에서는 직접 허용한 동작만 실행됩니다.")
            }
        }
        .formStyle(.grouped)
    }
}
