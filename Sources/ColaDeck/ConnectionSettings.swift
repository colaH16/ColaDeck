import Accessibility
import SwiftUI

// MARK: - Services

/// A service with its own saved login and its own startup choice.
enum LinkedService: String, CaseIterable, Identifiable {
    case home, discord, obs

    var id: Self { self }

    var title: String {
        switch self {
        case .home: "Home Assistant"
        case .discord: "Discord"
        case .obs: "OBS"
        }
    }

    var startupKey: String {
        switch self {
        case .home: StartupPolicy.haKey
        case .discord: StartupPolicy.discordKey
        case .obs: StartupPolicy.obsKey
        }
    }

    var deletionMessage: String {
        let secret = switch self {
        case .home: "주소와 토큰을"
        case .discord: "로그인 토큰을"
        case .obs: "포트와 비밀번호를"
        }
        let common = "키체인에서 \(title)의 \(secret) 삭제합니다. 삭제되면 현재 연결을 끊고 ‘ColaDeck을 열 때’ 자동 연결을 끕니다. 나중에 다시 로그인해도 자동 연결은 저절로 켜지지 않습니다.\n\n키 배치와 다른 설정은 그대로입니다. 삭제하지 못하면 아무것도 바꾸지 않습니다."
        return self == .home ? common + " 토큰 자체는 Home Assistant에서 따로 폐기하세요." : common
    }
}

enum LinkState {
    case off, connecting, connected, attention

    var title: String {
        switch self {
        case .off: "연결 안 됨"
        case .connecting: "연결 중"
        case .connected: "연결됨"
        case .attention: "확인 필요"
        }
    }

    var color: Color {
        switch self {
        case .off: .secondary
        case .connecting: .yellow
        case .connected: .green
        case .attention: .orange
        }
    }
}

extension HomeAssistant {
    var linkState: LinkState { ready ? .connected : serverID != nil ? .connecting : .off }
}

extension DiscordClient {
    var linkState: LinkState { warning ? .attention : ready ? .connected : active ? .connecting : .off }
}

extension OBSClient {
    var linkState: LinkState { ready ? .connected : active ? .connecting : .off }
}

// MARK: - Controls

/// The disconnect and delete decisions that all services share.
/// Disconnecting keeps the saved login and the startup choice. Deleting turns off
/// the startup choice of this service only, and only after the login is really gone.
@MainActor
final class ServiceControls: ObservableObject {
    let service: LinkedService
    @Published var isAskingToDelete = false
    /// What the last manual disconnect means for the next launch.
    @Published private(set) var notice: String?

    private let defaults: UserDefaults
    private let stop: @MainActor () -> Void
    private let delete: @MainActor (@escaping @MainActor () -> Void) -> Void

    init(_ service: LinkedService, defaults: UserDefaults, stop: @escaping @MainActor () -> Void,
         delete: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void) {
        self.service = service
        self.defaults = defaults
        self.stop = stop
        self.delete = delete
    }

    convenience init(home: HomeAssistant, defaults: UserDefaults = .standard) {
        self.init(.home, defaults: defaults, stop: { home.disconnect() }, delete: { home.forget(onDeleted: $0) })
    }

    convenience init(discord: DiscordClient, defaults: UserDefaults = .standard) {
        self.init(.discord, defaults: defaults, stop: { discord.disconnect() },
                  delete: { discord.forget(onDeleted: $0) })
    }

    convenience init(obs: OBSClient, defaults: UserDefaults = .standard) {
        self.init(.obs, defaults: defaults, stop: { obs.disconnect() }, delete: { obs.forget(onDeleted: $0) })
    }

    func disconnect() {
        stop()
        notice = defaults.bool(forKey: service.startupKey)
            ? "연결을 끊었습니다. 저장된 로그인과 시작 설정은 그대로이므로, 저장된 로그인이 있으면 다음에 ColaDeck을 열 때 다시 자동으로 연결합니다."
            : "연결을 끊었습니다. 저장된 로그인은 그대로이며, 다음에 ColaDeck을 열 때 자동으로 연결하지 않습니다."
    }

    func clearNotice() { notice = nil }

    func requestDeletion() { isAskingToDelete = true }
    func cancelDeletion() { isAskingToDelete = false }

    func confirmDeletion() {
        isAskingToDelete = false
        notice = nil
        // Keeps `self` until the deletion ends, even if the sheet is closed before.
        delete { self.defaults.set(false, forKey: self.service.startupKey) }
    }
}

// MARK: - Shared sections

struct SettingsNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Shows what the last manual disconnect means for the next launch.
struct DisconnectNotice: View {
    @ObservedObject var controls: ServiceControls

    var body: some View {
        if let notice = controls.notice {
            Label { Text(verbatim: notice) } icon: { Image(systemName: "info.circle") }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .onAppear { AccessibilityNotification.Announcement(notice).post() }
        }
    }
}

/// Connects with the saved login or deletes it. The startup choice is only shown here.
@MainActor
struct SavedLoginSection: View {
    @ObservedObject private var controls: ServiceControls
    @AppStorage private var connectsOnLaunch: Bool
    private let canConnect: Bool
    private let isBusy: Bool
    private let notice: String
    private let connect: () -> Void

    init(controls: ServiceControls, canConnect: Bool, isBusy: Bool, notice: String = "",
         connect: @escaping () -> Void) {
        self.controls = controls
        self.canConnect = canConnect
        self.isBusy = isBusy
        self.notice = notice
        self.connect = connect
        _connectsOnLaunch = AppStorage(wrappedValue: false, controls.service.startupKey)
    }

    var body: some View {
        Section("저장된 로그인") {
            HStack {
                Button("저장된 로그인으로 연결") {
                    controls.clearNotice()
                    connect()
                }
                .disabled(!canConnect || isBusy)
                Spacer()
                if isBusy {
                    ProgressView().controlSize(.small).accessibilityLabel("키체인 처리 중")
                }
                Button("저장된 로그인 삭제…", role: .destructive) { controls.requestDeletion() }
                    .disabled(isBusy)
                    .confirmationDialog("저장된 \(controls.service.title) 로그인을 삭제할까요?",
                                        isPresented: $controls.isAskingToDelete, titleVisibility: .visible) {
                        Button("삭제", role: .destructive) { controls.confirmDeletion() }
                        Button("취소", role: .cancel) { controls.cancelDeletion() }
                    } message: {
                        Text(verbatim: controls.service.deletionMessage)
                    }
            }
            if !notice.isEmpty { SettingsNote(notice) }
            LabeledContent("ColaDeck을 열 때 자동 연결", value: connectsOnLaunch ? "켜짐" : "꺼짐")
            SettingsNote("자동 연결은 ‘설정 > 시작 설정’에서 바꿉니다. 연결을 해제해도 저장된 로그인과 이 설정은 그대로입니다.")
        }
    }
}

// MARK: - Sheet

@MainActor
struct ConnectionSettings: View {
    let home: HomeAssistant
    let discord: DiscordClient
    let obs: OBSClient
    @State private(set) var selection: LinkedService
    @Environment(\.dismiss) private var dismiss

    /// `selection` is the service shown first. Showing one never connects it.
    init(home: HomeAssistant, discord: DiscordClient, obs: OBSClient, selection: LinkedService = .home) {
        self.home = home
        self.discord = discord
        self.obs = obs
        _selection = State(initialValue: selection)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("연결 설정")
                .font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .accessibilityAddTraits(.isHeader)
            Divider()
            HStack(spacing: 0) {
                services.frame(width: 190)
                Divider()
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 760, height: 620)
    }

    private var services: some View {
        List(selection: Binding<LinkedService?>(
            get: { selection },
            // A click on the empty part of the list keeps the current service.
            set: { if let service = $0 { selection = service } }
        )) {
            ServiceRow(service: .home, client: home) { $0.linkState }.tag(LinkedService.home)
            ServiceRow(service: .discord, client: discord) { $0.linkState }.tag(LinkedService.discord)
            ServiceRow(service: .obs, client: obs) { $0.linkState }.tag(LinkedService.obs)
        }
        .listStyle(.sidebar)
        .accessibilityLabel("서비스")
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .home: HASettings(home: home)
        case .discord: DiscordSettings(discord: discord)
        case .obs: OBSSettings(obs: obs)
        }
    }
}

@MainActor
private struct ServiceRow<Client: ObservableObject>: View {
    let service: LinkedService
    @ObservedObject var client: Client
    let link: @MainActor (Client) -> LinkState

    var body: some View {
        let state = link(client)
        HStack(spacing: 9) {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(state.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.title)
                Text(state.title).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
