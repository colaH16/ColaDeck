import AppKit
import ServiceManagement
import SwiftUI

/// The registration that opens ColaDeck when the user logs in to the Mac. macOS keeps it.
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var status: SMAppService.Status
    @Published private(set) var isBusy = false
    @Published private(set) var errorMessage: String?

    private let readStatus: @MainActor () -> SMAppService.Status
    private let update: @Sendable (Bool) async throws -> Void

    init(readStatus: @escaping @MainActor () -> SMAppService.Status = { SMAppService.mainApp.status },
         update: @escaping @Sendable (Bool) async throws -> Void = { try await LoginItem.updateMainApp($0) }) {
        self.readStatus = readStatus
        self.update = update
        status = readStatus()
    }

    // 승인 대기도 '등록됨'으로 표시해 사용자가 바로 해제할 수 있게 합니다.
    var isRegistered: Bool { status == .enabled || status == .requiresApproval }

    func refresh() {
        guard !isBusy else { return }
        let latest = readStatus()
        if latest != status { errorMessage = nil }
        status = latest
    }

    func set(_ enable: Bool) async {
        guard !isBusy, enable != isRegistered else { return }
        isBusy = true
        errorMessage = nil
        var failure: String?
        do {
            try await update(enable)
        } catch {
            failure = error.localizedDescription
        }
        status = readStatus()
        // 등록 직후의 승인 대기는 오류가 아니라 상태 안내로 표시합니다.
        if let failure, !(enable && isRegistered) {
            errorMessage = "로그인 항목을 \(enable ? "등록" : "해제")하지 못했습니다. \(failure)"
        }
        isBusy = false
    }

    // SMAppService 인스턴스가 액터 경계를 넘지 않도록 내부에서 가져옵니다.
    nonisolated static func updateMainApp(_ enable: Bool) async throws {
        if enable {
            try SMAppService.mainApp.register()
        } else {
            try await SMAppService.mainApp.unregister()
        }
    }
}

/// What the settings say about connecting devices when ColaDeck opens.
enum DeviceLaunchNote {
    static let place = "기기 자동 연결은 프로필 관리에서 설정할 수 있습니다."
    static let conditions = """
        프로필을 지정한 기기만 다음에 Mac 잠금이 풀린 상태로 ColaDeck을 열 때 연결합니다. \
        잠긴 상태로 열었거나 나중에 기기를 꽂았거나 같은 기종이 두 대면 직접 연결하세요.
        """
}

/// The login item and the services. The devices have their choices in the profile management window.
/// All of them are read once when ColaDeck opens, so changing one here never touches a live connection.
@MainActor
struct StartupSettings: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(StartupPolicy.haKey) private var connectHA = false
    @AppStorage(StartupPolicy.discordKey) private var connectDiscord = false
    @AppStorage(StartupPolicy.obsKey) private var connectOBS = false
    @StateObject private var login = LoginItem()

    private var statusText: String {
        switch login.status {
        case .enabled: "로그인 시 자동으로 실행됩니다."
        case .requiresApproval: "등록되었지만 시스템 설정의 승인이 필요합니다. 승인 전에는 자동 실행되지 않습니다."
        case .notRegistered: "로그인 항목에 등록되어 있지 않습니다."
        case .notFound: "로그인 항목을 찾을 수 없습니다. 켜지지 않으면 앱을 응용 프로그램 폴더로 옮긴 뒤 다시 시도하세요."
        @unknown default: "로그인 항목 상태를 확인할 수 없습니다."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("시작 설정")
                .font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 20)
                .accessibilityAddTraits(.isHeader)
            Form {
                loginSection
                deviceSection
                launchSection
                Section("알아 두기") {
                    note("여기서 켜거나 꺼도 지금 연결은 바뀌지 않습니다. 다음에 ColaDeck을 열 때부터 적용됩니다.")
                    note("서비스는 키체인에 저장된 로그인이 있을 때만 연결합니다. macOS가 키체인 접근 허용을 요청할 수 있습니다. 로그인은 ‘설정 > 연결 설정’에서 저장하거나 삭제하세요.")
                    note("Discord PTB나 OBS를 대신 실행하지는 않습니다. 꺼져 있으면 켜질 때까지 연결을 다시 시도합니다.")
                    note("ColaDeck을 열 때 Mac이 잠겨 있으면 Home Assistant와 Discord는 자동으로 연결하지 않습니다. OBS는 잠금을 푼 뒤 연결합니다.")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 520, height: 620)
        .onAppear { login.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login.refresh()
        }
    }

    private var loginSection: some View {
        Section("Mac에 로그인할 때") {
            Toggle("ColaDeck 실행", isOn: Binding(
                get: { login.isRegistered },
                set: { enable in Task { await login.set(enable) } }
            ))
            .disabled(login.isBusy)
            HStack {
                note(statusText)
                if login.isBusy { ProgressView().controlSize(.small) }
            }
            if let errorMessage = login.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if login.status == .requiresApproval || login.errorMessage != nil {
                Button("시스템 설정에서 로그인 항목 열기") {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        }
    }

    private var deviceSection: some View {
        Section("기기") {
            note(DeviceLaunchNote.place)
            // Opens a window of its own, which this sheet does not block.
            ProfileManagerButton().accessibilityIdentifier("startup.sheet.profiles")
            note(DeviceLaunchNote.conditions)
            note("Elgato가 실행 중이면 MK.2 연결을 건너뜁니다. Elgato 앱을 종료한 후 ‘MK.2 연결’을 누르세요.")
        }
    }

    private var launchSection: some View {
        Section("ColaDeck을 열 때") {
            note("직접 열거나 로그인할 때 실행되면, 켜 둔 서비스만 각각 따로 연결합니다.")
            Toggle("Home Assistant 자동 연결", isOn: $connectHA)
            Label("저장된 주소가 HTTP이면 토큰이 암호화되지 않은 채 전송되어 같은 네트워크에서 노출될 수 있습니다. 가능하면 HTTPS를 사용하세요.",
                  systemImage: "lock.open.trianglebadge.exclamationmark")
                .font(.callout)
                .foregroundStyle(.orange)
            Toggle("Discord 자동 연결", isOn: $connectDiscord)
            Toggle("OBS 자동 연결", isOn: $connectOBS)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
