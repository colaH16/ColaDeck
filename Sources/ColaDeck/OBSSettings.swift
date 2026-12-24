import SwiftUI

struct OBSSettings: View {
    @ObservedObject var obs: OBSClient
    @Environment(\.dismiss) private var dismiss
    @AppStorage("restoreOBSOnLaunch") private var restoreOnLaunch = false
    // Typed values live only in view state and are never persisted here.
    @State private var portText = "4455"
    @State private var password = ""
    @State private var saveLogin = false
    @State private var confirmDelete = false

    private var trimmedPort: String { portText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var port: UInt16? {
        guard trimmedPort.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = UInt16(trimmedPort), value > 0 else { return nil }
        return value
    }
    private var locked: Bool { obs.active || obs.vaultBusy }
    private var canConnect: Bool { !locked && port != nil && !password.isEmpty }
    private var statusColor: Color {
        if obs.ready { return .green }
        return obs.active ? .yellow : .secondary
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("상태") {
                    HStack {
                        Label {
                            Text(verbatim: obs.status)
                        } icon: {
                            Image(systemName: "circle.fill").foregroundStyle(statusColor)
                        }
                        Spacer()
                        Button(obs.active && !obs.ready ? "연결 취소" : "연결 해제") { obs.disconnect() }
                            .disabled(!obs.active)
                    }
                    if obs.ready {
                        if !obs.state.recordNotice.isEmpty { note("녹화 · " + obs.state.recordNotice) }
                        if !obs.state.bufferNotice.isEmpty { note("버퍼 · " + obs.state.bufferNotice) }
                    }
                    note("연결 후 OBS를 재시작하면 ColaDeck이 실행 중인 동안 자동으로 다시 연결을 시도합니다. 아래의 앱 시작 시 자동 연결 설정과는 별개입니다.")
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
                    note("OBS의 도구 > WebSocket 서버 설정에서 서버와 인증을 모두 켠 뒤, 표시되는 포트와 비밀번호를 입력하세요.")
                    note("저장을 선택하면 인증에 성공한 뒤에만 포트와 비밀번호를 키체인에 저장합니다.")
                }
                Section("저장된 로그인") {
                    Toggle("앱 시작 시 자동으로 연결", isOn: $restoreOnLaunch)
                    note("자동 연결은 키체인에 저장된 로그인이 있을 때만 작동합니다. 이 설정을 켜도 로그인 정보가 저장되지는 않습니다.")
                    HStack {
                        Button("저장된 로그인으로 연결") { obs.restore() }
                        Spacer()
                        if obs.vaultBusy {
                            ProgressView().controlSize(.small).accessibilityLabel("키체인 처리 중")
                        }
                        Button("저장된 로그인 삭제…", role: .destructive) { confirmDelete = true }
                    }
                    .disabled(locked)
                    if !obs.vaultNotice.isEmpty { note(obs.vaultNotice) }
                }
                Section("보안 안내") {
                    note("ColaDeck은 이 Mac의 OBS(127.0.0.1)에만 연결합니다. 하지만 OBS 서버가 다른 기기의 접속을 받는 것까지 막지는 않습니다.")
                    note("OBS에서 인증을 항상 켜 두고 강력한 비밀번호를 사용하세요. 필요하면 macOS 방화벽에서 OBS로 들어오는 연결을 차단하세요.")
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
        .onDisappear { password = "" }
        .confirmationDialog("저장된 로그인을 삭제할까요?", isPresented: $confirmDelete) {
            Button("삭제", role: .destructive) {
                guard !locked else { return }
                restoreOnLaunch = false
                obs.forget()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("앱 시작 시 자동 연결도 함께 꺼집니다.")
        }
    }

    private func connect() {
        guard canConnect, let port else { return }
        let secret = password
        password = ""
        obs.connect(port: port, password: secret, remember: saveLogin)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
