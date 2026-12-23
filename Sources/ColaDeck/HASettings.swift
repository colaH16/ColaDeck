import SwiftUI

struct HASettings: View {
    @ObservedObject var home: HomeAssistant
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var token = ""
    @State private var error = ""
    @State private var deleting = false
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Home Assistant", systemImage: "house.fill").font(.title2.bold())
                Spacer()
                Text(home.status).foregroundStyle(home.ready ? Color.green : .secondary)
            }
            Text("직접 신뢰하는 서버의 HTTPS 주소와 장기 액세스 토큰을 입력하세요.")
            TextField("https://ha.example.org", text: $address)
            SecureField("장기 액세스 토큰", text: $token)
            HStack {
                Button("새 연결") {
                    do {
                        guard ConsoleSession.current() == .unlocked else { error = "잠금을 풀고 다시 시도하세요."; return }
                        let credentials = try HACredentials(address: address, token: token)
                        token = ""
                        error = ""
                        home.connect(credentials)
                    } catch { self.error = "HTTPS 서버 주소와 토큰 형식을 확인하세요." }
                }.disabled(address.isEmpty || token.isEmpty).buttonStyle(.borderedProminent)
                Button("연결 해제") { token = ""; error = ""; home.disconnect() }
                    .disabled(home.serverID == nil)
            }
            Text("새 연결은 기존 키와 자동으로 연결되지 않습니다. 앱을 다시 열 때는 저장된 연결을 사용하세요.")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("저장된 연결 사용") { token = ""; error = ""; Task { await home.restore() } }
                Button("키체인에 저장") { saving = true }.disabled(!home.ready)
                    .confirmationDialog("현재 연결로 저장된 연결을 교체할까요?", isPresented: $saving, titleVisibility: .visible) {
                        Button("저장") { Task { await home.save() } }
                    }
                Button("저장된 연결 삭제", role: .destructive) { deleting = true }
                    .confirmationDialog("연결을 끊고 이 맥에 저장한 토큰을 삭제할까요?", isPresented: $deleting, titleVisibility: .visible) {
                        Button("삭제", role: .destructive) { token = ""; Task { await home.forget() } }
                    }
            }
            Text("연결하는 동안 토큰을 메모리에 보관합니다. 잠금 중에는 키체인을 다시 읽지 않습니다. 토큰 자체는 HA에서 폐기할 수 있습니다.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Text(error.isEmpty ? home.notice : error).foregroundStyle(.secondary)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(24)
        .frame(width: 540)
        .onDisappear { token = "" }
    }
}
