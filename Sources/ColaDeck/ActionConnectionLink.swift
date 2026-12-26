import SwiftUI

// MARK: - Route

/// The settings behind an action. Nil for actions that need no connection of their own.
enum ConnectionRoute: Hashable, Identifiable {
    case service(LinkedService)
    case quota

    var id: Self { self }

    init?(_ service: ActionService) {
        switch service {
        case .ha: self = .service(.home)
        case .discord: self = .service(.discord)
        case .obs: self = .service(.obs)
        case .quota: self = .quota
        // The steps of a multi action can use several services, so there is no single one to open.
        case .unassigned, .standard, .folder, .previousPage, .nextPage, .multi, .local: return nil
        }
    }
}

extension LinkedService {
    /// What the connection means for assigning an action right now. Nil if nothing is in the way.
    func assignmentNote(_ state: LinkState) -> String? {
        switch (self, state) {
        case (_, .connected):
            nil
        case (.home, .connecting):
            "연결 중입니다. 연결이 끝나야 새 대상을 고를 수 있습니다."
        case (.home, _):
            "새 대상을 고르려면 먼저 연결하세요. 이미 할당한 동작은 그대로입니다."
        case (.discord, .attention):
            "동작은 할당할 수 있습니다. 마이크 상태는 연결 설정에서 확인하세요."
        case (.discord, _), (.obs, _):
            "연결 전에도 동작을 미리 할당할 수 있습니다. 제어는 연결된 뒤에 작동합니다."
        }
    }
}

// MARK: - View

/// Leads from the action of one gesture to the settings of its service. Only reads the clients: nothing
/// connects, runs or changes the key, and the settings open only with the button. They open directly over the
/// key instead of in the settings hub, so closing them leads back to the same search and unfinished choice.
@MainActor
struct ActionConnectionLink: View {
    let service: ActionService
    let home: HomeAssistant
    let discord: DiscordClient
    let obs: OBSClient
    let quota: QuotaCoordinator
    @State private var opened: ConnectionRoute?

    init(service: ActionService, home: HomeAssistant, discord: DiscordClient, obs: OBSClient,
         quota: QuotaCoordinator) {
        self.service = service
        self.home = home
        self.discord = discord
        self.obs = obs
        self.quota = quota
    }

    var body: some View {
        if let route = ConnectionRoute(service) {
            VStack(alignment: .leading, spacing: 0) { link(route) }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Outside of the switch below, so that a changed connection never closes the sheet.
                .sheet(item: $opened) { settings($0) }
        }
    }

    @ViewBuilder private func link(_ route: ConnectionRoute) -> some View {
        switch route {
        case .service(.home):
            ServiceLink(service: .home, client: home, link: { $0.linkState }, open: { opened = route })
        case .service(.discord):
            ServiceLink(service: .discord, client: discord, link: { $0.linkState }, open: { opened = route })
        case .service(.obs):
            ServiceLink(service: .obs, client: obs, link: { $0.linkState }, open: { opened = route })
        case .quota:
            Button("AI 사용량 설정…") { opened = route }
                .controlSize(.small)
                .help("계정별 사용량 출처를 확인하고 바꿉니다. 창을 열어도 새로 조회하지 않으며, 닫으면 이 키로 돌아옵니다.")
        }
    }

    @ViewBuilder private func settings(_ route: ConnectionRoute) -> some View {
        switch route {
        case .service(let selected):
            ConnectionSettings(home: home, discord: discord, obs: obs, selection: selected)
        case .quota:
            QuotaSettings(quota: quota, home: home)
        }
    }
}

/// Observes only the client of the chosen service.
@MainActor
private struct ServiceLink<Client: ObservableObject>: View {
    let service: LinkedService
    @ObservedObject var client: Client
    let link: @MainActor (Client) -> LinkState
    let open: @MainActor () -> Void

    var body: some View {
        let state = link(client)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(state.color)
                    .accessibilityHidden(true)
                Text(state.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(service.title) \(state.title)")
                Spacer(minLength: 6)
                Button("연결 설정…") { open() }
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel("\(service.title) 연결 설정 열기")
                    .help("\(service.title) 연결 설정을 엽니다. 창을 열어도 자동으로 연결하지 않으며, 닫으면 이 키로 돌아옵니다.")
            }
            if let note = service.assignmentNote(state) { SettingsNote(note) }
        }
    }
}
