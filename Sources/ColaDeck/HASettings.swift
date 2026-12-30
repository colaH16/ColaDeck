import AppKit
import SwiftUI

/// Opens the Home Assistant page for creating a token, only when clicked. Never handles a token.
enum HAProfileLink {
    enum Outcome: Equatable, Sendable {
        case opened, locked, stale, failed

        var message: String {
            switch self {
            case .opened: ""
            case .locked: "잠금을 풀고 다시 시도하세요."
            case .stale: "주소 또는 HTTP 허용 여부가 바뀌었습니다. 표시된 주소를 확인하고 다시 누르세요."
            case .failed: "브라우저를 열지 못했습니다. 위 경로를 따라 Home Assistant에서 직접 여세요."
            }
        }
    }

    static let steps = "Home Assistant 왼쪽 아래 내 프로필 → 보안 → 맨 아래 ‘장기 액세스 토큰’ → ‘토큰 만들기’"
    static let httpWarning = "HTTP 페이지에서 로그인하면 아이디와 비밀번호가 암호화되지 않습니다. 신뢰할 수 있는 집 안에서만 여세요."

    /// `shown` is the destination on screen; it opens only if the current input still produces it.
    @MainActor
    static func open(
        shown: URL, address: String, allowLocalHTTP: Bool,
        session: @MainActor () -> ConsoleSession = { ConsoleSession.current() },
        using opener: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Outcome {
        guard session() == .unlocked else { return .locked }
        guard let current = HACredentials.profileSecurityURL(address: address, allowLocalHTTP: allowLocalHTTP),
              current == shown else { return .stale }
        return opener(current) ? .opened : .failed
    }
}

@MainActor
struct HASettings: View {
    @ObservedObject var home: HomeAssistant
    @StateObject private var controls: ServiceControls
    @State private var address = ""
    @State private var token = ""
    @State private var allowLocalHTTP = false
    @State private var error = ""
    @State private var linkError = ""
    @State private var saving = false

    init(home: HomeAssistant) {
        self.home = home
        _controls = StateObject(wrappedValue: ServiceControls(home: home))
    }

    private var usesHTTP: Bool { address.lowercased().hasPrefix("http:") }
    private var profileURL: URL? {
        HACredentials.profileSecurityURL(address: address, allowLocalHTTP: allowLocalHTTP)
    }
    private var canConnect: Bool {
        !home.vaultBusy && !address.isEmpty && !token.isEmpty && (!usesHTTP || allowLocalHTTP)
    }

    var body: some View {
        Form {
            statusSection
            connectSection
            SavedLoginSection(controls: controls, canConnect: true, isBusy: home.vaultBusy) {
                clearInput()
                Task { await home.restore() }
            }
            Section("보안 안내") {
                SettingsNote("연결하는 동안 토큰을 메모리에 보관합니다. 잠금 중에는 키체인을 다시 읽지 않습니다. 토큰 자체는 HA에서 폐기할 수 있습니다.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: profileURL) { linkError = "" }
        .onDisappear {
            token = ""
            allowLocalHTTP = false
            linkError = ""
        }
    }

    private var statusSection: some View {
        Section("상태") {
            HStack {
                Label {
                    Text(verbatim: home.status)
                } icon: {
                    Image(systemName: "circle.fill").foregroundStyle(home.linkState.color)
                }
                Spacer()
                if home.isWaitingToRetry {
                    Button("지금 다시 시도") { home.retryNow() }
                }
                Button(home.serverID != nil && !home.ready ? "연결 취소" : "연결 해제") {
                    clearInput()
                    controls.disconnect()
                }
                .disabled(home.serverID == nil)
            }
            DisconnectNotice(controls: controls)
            if !home.notice.isEmpty { SettingsNote(home.notice) }
            if home.usingLocalHTTP {
                Label("현재 연결은 암호화되지 않은 HTTP입니다.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            Button("현재 연결을 키체인에 저장…") { saving = true }
                .disabled(!home.ready || home.vaultBusy)
                .confirmationDialog("현재 연결로 저장된 연결을 교체할까요?", isPresented: $saving, titleVisibility: .visible) {
                    Button("저장") { Task { await home.save() } }
                    Button("취소", role: .cancel) {}
                }
        }
    }

    private var connectSection: some View {
        Section("새로 연결") {
            TextField("주소", text: Binding(
                get: { address }, set: { address = $0; allowLocalHTTP = false }),
                prompt: Text(verbatim: "https://ha.example.org"))
                .autocorrectionDisabled()
            SecureField("장기 액세스 토큰", text: Binding(
                get: { token }, set: { token = $0; allowLocalHTTP = false }))
            SettingsNote(HAProfileLink.steps)
            if usesHTTP {
                if HACredentials.canAllowLocalHTTP(address) {
                    Toggle("이 연결에 사설 IP의 HTTP 허용", isOn: $allowLocalHTTP)
                    Text("토큰과 명령이 암호화되지 않습니다. 신뢰할 수 있는 집 안에서만 사용하세요. 잠금 중에도 이 주소로 재연결하며 키체인에 저장하면 허용도 유지됩니다.")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("HTTP에는 10.x.x.x, 172.16~31.x.x, 192.168.x.x 형식의 IP를 직접 입력하세요.")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
            profileLink
            Button("Home Assistant에 연결", action: connect)
                .disabled(!canConnect)
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red) }
            SettingsNote("HTTPS 주소 또는 집 안의 사설 IPv4 주소와 장기 액세스 토큰을 입력하세요.")
            SettingsNote("새 연결은 기존 키와 자동으로 연결되지 않습니다. 앱을 다시 열 때는 저장된 연결을 사용하세요.")
        }
    }

    @ViewBuilder private var profileLink: some View {
        if let shown = profileURL {
            VStack(alignment: .leading, spacing: 4) {
                Button { openProfile(shown) } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("브라우저에서 보안 페이지 열기")
                            Text(verbatim: shown.absoluteString)
                                .font(.caption)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } icon: {
                        Image(systemName: "arrow.up.right.square")
                    }
                }
                .buttonStyle(.link)
                if shown.scheme == "http" {
                    Text(HAProfileLink.httpWarning)
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if !linkError.isEmpty {
                    Text(linkError)
                        .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            SettingsNote("올바른 주소를 입력하면 보안 페이지 링크가 표시됩니다. HTTP 주소는 먼저 허용해야 합니다.")
        }
    }

    private func openProfile(_ shown: URL) {
        linkError = HAProfileLink.open(shown: shown, address: address, allowLocalHTTP: allowLocalHTTP).message
    }

    private func connect() {
        do {
            guard ConsoleSession.current() == .unlocked else { error = "잠금을 풀고 다시 시도하세요."; return }
            let credentials = try HACredentials(address: address, token: token, allowLocalHTTP: allowLocalHTTP)
            clearInput()
            controls.clearNotice()
            home.connect(credentials)
        } catch { self.error = "서버 주소, HTTP 허용 여부와 토큰 형식을 확인하세요." }
    }

    private func clearInput() {
        token = ""
        allowLocalHTTP = false
        error = ""
    }
}
