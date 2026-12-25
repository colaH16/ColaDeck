import SwiftUI

@MainActor
struct OBSSettings: View {
    @ObservedObject var obs: OBSClient
    @StateObject private var controls: ServiceControls
    // Typed values live only in view state and are never persisted here.
    @State private var portText = "4455"
    @State private var password = ""
    @State private var saveLogin = false

    init(obs: OBSClient) {
        self.obs = obs
        _controls = StateObject(wrappedValue: ServiceControls(obs: obs))
    }

    private var trimmedPort: String { portText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var port: UInt16? {
        guard trimmedPort.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = UInt16(trimmedPort), value > 0 else { return nil }
        return value
    }
    private var locked: Bool { obs.active || obs.vaultBusy }
    private var canConnect: Bool { !locked && port != nil && !password.isEmpty }

    var body: some View {
        Form {
            Section("상태") {
                HStack {
                    Label {
                        Text(verbatim: obs.status)
                    } icon: {
                        Image(systemName: "circle.fill").foregroundStyle(obs.linkState.color)
                    }
                    Spacer()
                    Button(obs.active && !obs.ready ? "연결 취소" : "연결 해제") { controls.disconnect() }
                        .disabled(!obs.active)
                }
                DisconnectNotice(controls: controls)
                if obs.ready {
                    if !obs.state.recordNotice.isEmpty { SettingsNote("녹화 · " + obs.state.recordNotice) }
                    if !obs.state.bufferNotice.isEmpty { SettingsNote("버퍼 · " + obs.state.bufferNotice) }
                }
                SettingsNote("연결 후 OBS를 재시작하면 ColaDeck이 실행 중인 동안 자동으로 다시 연결을 시도합니다. ColaDeck을 열 때의 자동 연결 설정과는 별개입니다.")
            }
            Section("새로 연결") {
                LabeledContent("호스트") {
                    Text(verbatim: "127.0.0.1").monospacedDigit()
                }
                TextField("포트", text: $portText, prompt: Text(verbatim: "4455"))
                    .autocorrectionDisabled()
                    .disabled(locked)
                if port == nil {
                    Text("포트는 1~65535 사이의 숫자여야 합니다.").font(.caption).foregroundStyle(.red)
                }
                SecureField("서버 비밀번호", text: $password, prompt: Text("OBS WebSocket 비밀번호"))
                    .disabled(locked)
                    .onSubmit(connect)
                Toggle("로그인 정보를 키체인에 저장", isOn: $saveLogin).toggleStyle(.checkbox)
                    .disabled(locked)
                Button("OBS에 연결", action: connect)
                    .disabled(!canConnect)
                SettingsNote("OBS의 도구 > WebSocket 서버 설정에서 서버와 인증을 모두 켠 뒤, 표시되는 포트와 비밀번호를 입력하세요.")
                SettingsNote("저장을 선택하면 인증에 성공한 뒤에만 포트와 비밀번호를 키체인에 저장합니다.")
            }
            SavedLoginSection(controls: controls, canConnect: !obs.active, isBusy: obs.vaultBusy,
                              notice: obs.vaultNotice) { obs.restore() }
            Section("보안 안내") {
                SettingsNote("ColaDeck은 이 Mac의 OBS(127.0.0.1)에만 연결합니다. 하지만 OBS 서버가 다른 기기의 접속을 받는 것까지 막지는 않습니다.")
                SettingsNote("OBS에서 인증을 항상 켜 두고 강력한 비밀번호를 사용하세요. 필요하면 macOS 방화벽에서 OBS로 들어오는 연결을 차단하세요.")
            }
        }
        .formStyle(.grouped)
        .onDisappear { password = "" }
    }

    private func connect() {
        guard canConnect, let port else { return }
        let secret = password
        password = ""
        controls.clearNotice()
        obs.connect(port: port, password: secret, remember: saveLogin)
    }
}
