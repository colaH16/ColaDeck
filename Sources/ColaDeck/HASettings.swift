import SwiftUI

struct HASettings: View {
    @ObservedObject var home: HomeAssistant
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var token = ""
    @State private var allowLocalHTTP = false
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
            Text("HTTPS 주소 또는 집 안의 사설 IPv4 주소와 장기 액세스 토큰을 입력하세요.")
            TextField("https://ha.example.org", text: Binding(
                get: { address }, set: { address = $0; allowLocalHTTP = false }))
            SecureField("장기 액세스 토큰", text: Binding(
                get: { token }, set: { token = $0; allowLocalHTTP = false }))
            if address.lowercased().hasPrefix("http:") {
                if HACredentials.canAllowLocalHTTP(address) {
                    Toggle("이 연결에 사설 IP의 HTTP 허용", isOn: $allowLocalHTTP)
                    Text("토큰과 명령이 암호화되지 않습니다. 신뢰할 수 있는 집 안에서만 사용하세요. 잠금 중에도 이 주소로 재연결하며 키체인에 저장하면 허용도 유지됩니다.")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("HTTP에는 10.x.x.x, 172.16~31.x.x, 192.168.x.x 형식의 IP를 직접 입력하세요.")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
            if home.usingLocalHTTP {
                Label("현재 연결은 암호화되지 않은 HTTP입니다.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            HStack {
                Button("새 연결") {
                    do {
                        guard ConsoleSession.current() == .unlocked else { error = "잠금을 풀고 다시 시도하세요."; return }
                        let credentials = try HACredentials(address: address, token: token, allowLocalHTTP: allowLocalHTTP)
                        token = ""
                        allowLocalHTTP = false
                        error = ""
                        home.connect(credentials)
                    } catch { self.error = "서버 주소, HTTP 허용 여부와 토큰 형식을 확인하세요." }
                }.disabled(address.isEmpty || token.isEmpty ||
                    (address.lowercased().hasPrefix("http:") && !allowLocalHTTP)).buttonStyle(.borderedProminent)
                Button("연결 해제") { token = ""; allowLocalHTTP = false; error = ""; home.disconnect() }
                    .disabled(home.serverID == nil)
            }
            Text("새 연결은 기존 키와 자동으로 연결되지 않습니다. 앱을 다시 열 때는 저장된 연결을 사용하세요.")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("저장된 연결 사용") { token = ""; allowLocalHTTP = false; error = ""; Task { await home.restore() } }
                Button("키체인에 저장") { saving = true }.disabled(!home.ready)
                    .confirmationDialog("현재 연결로 저장된 연결을 교체할까요?", isPresented: $saving, titleVisibility: .visible) {
                        Button("저장") { Task { await home.save() } }
                    }
                Button("저장된 연결 삭제", role: .destructive) { deleting = true }
                    .confirmationDialog("연결을 끊고 이 맥에 저장한 토큰을 삭제할까요?", isPresented: $deleting, titleVisibility: .visible) {
                        Button("삭제", role: .destructive) { token = ""; allowLocalHTTP = false; Task { await home.forget() } }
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
        .onDisappear { token = ""; allowLocalHTTP = false }
    }
}
