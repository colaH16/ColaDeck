import Accessibility
import AppKit
import ServiceManagement
import SwiftUI

// MARK: - State

/// What a connection is for. Chosen before connecting and never changed while connected.
/// Has nothing to do with collecting diagnostic records.
enum D200LinkMode: CaseIterable {
    case normal, diagnostic

    var title: String {
        switch self {
        case .normal: "일반 연결"
        case .diagnostic: "진단 연결"
        }
    }

    /// Connecting always asks first, hence the ellipsis.
    func command(pair: Bool = false) -> String { "\(pair ? "D200 두 대" : "D200") \(title)…" }

    var note: String {
        switch self {
        case .normal: "MK.2처럼 저장한 동작을 실행합니다. Mac 잠금 중에는 허용한 키만 표시하고 실행합니다."
        case .diagnostic: "화면 표시와 키 인식만 확인합니다. 페이지·폴더 이동을 포함해 어떤 동작도 실행하지 않습니다. Mac 잠금 중에는 검은 화면을 전송합니다."
        }
    }

    var symbol: String {
        switch self {
        case .normal: "cable.connector"
        case .diagnostic: "stethoscope"
        }
    }

    static let changeNote = "연결 방식을 바꾸려면 먼저 D200 연결을 해제하세요."
}

enum D200Command: Equatable {
    case connect, disconnect

    /// The main command connects for normal use. The diagnostic connection has its own.
    var title: String {
        switch self {
        case .connect: D200LinkMode.normal.command()
        case .disconnect: "D200 연결 해제"
        }
    }
}

/// What the settings and the menu bar need to know about the D200. Separate from the MK.2 in every respect.
struct D200Link: Equatable {
    var status = ""
    var isConnected = false
    var isBusy = false
    /// The helper is registered and approved.
    var isHelperReady = false
    /// Of the current connection. Nil without one.
    var mode: D200LinkMode?

    var command: D200Command { isConnected ? .disconnect : .connect }
    /// Disconnecting stays possible while busy, so a stuck connection never holds the device.
    var canPerform: Bool { isConnected || (!isBusy && isHelperReady) }
    /// In either mode. Another mode needs a disconnect first.
    var canConnect: Bool { command == .connect && canPerform }

    /// Names the device where the status of the MK.2 is shown as well.
    var menuTitle: String {
        let text = status.isEmpty ? "D200" : status.hasPrefix("D200") ? status : "D200 · \(status)"
        guard let mode, !text.contains(mode.title) else { return text }
        return "\(text) · \(mode.title)"
    }
}

extension D200Link {
    @MainActor
    init(_ controller: D200Controller) {
        let isConnected = controller.canDisconnect
        // Of two devices, only the second one may be left.
        let isNormal = controller.normalMode || controller.companion?.normalMode == true
        self.init(status: controller.status, isConnected: isConnected, isBusy: controller.busy,
                  isHelperReady: controller.serviceStatus == .enabled,
                  mode: isConnected ? (isNormal ? .normal : .diagnostic) : nil)
    }
}

// MARK: - Confirmations

enum D200Notice {
    /// For the first use guide, before a mode is chosen.
    static let modes = "일반 연결은 저장한 동작을 실행하고, 진단 연결은 화면 표시와 키 인식만 확인합니다. 버튼으로 연결할 때 방식을 고릅니다."

    static func connectTitle(_ mode: D200LinkMode) -> String {
        switch mode {
        case .normal: "D200을 일반 연결할까요?"
        case .diagnostic: "D200을 진단 연결할까요?"
        }
    }

    static func connectMessage(_ mode: D200LinkMode) -> String {
        let purpose = switch mode {
        case .normal: """
            • 키를 누르면 저장한 동작을 실제로 실행합니다.
            • Mac 잠금 중에는 잠금 중 표시와 실행을 허용한 키만 사용할 수 있습니다.
            """
        case .diagnostic: """
            • 화면 표시와 키 인식만 확인합니다. 페이지·폴더 이동을 포함해 어떤 동작도 실행하지 않습니다.
            • Mac 잠금 중에는 검은 화면을 전송합니다.
            """
        }
        return """
            보호를 시작하기 전이나 끝난 뒤, 보호에 실패했을 때 D200의 기본 키보드 매크로가 \
            다른 앱에 입력될 수 있습니다. 완전한 격리는 보장할 수 없습니다.

            \(purpose)
            • 작업을 저장하고 다른 앱의 입력란을 닫으세요.
            • 연결 상태에 ‘D200 연결됨’이 나올 때까지 D200의 키를 누르지 마세요.
            • 화면을 전송하는 동안 누른 키는 무시될 수 있습니다. 모두 뗀 뒤 다시 누르세요.
            • Mac을 잠가도 전송에 실패하면 이전 화면이 남을 수 있습니다.
            """
    }

    static let registerTitle = "D200 헬퍼를 등록할까요?"
    static let registerMessage = """
        D200 연결에 필요한 백그라운드 항목을 macOS에 등록합니다. \
        등록한 뒤 시스템 설정의 로그인 항목에서 ColaDeck을 직접 허용해야 할 수 있습니다. \
        등록만으로는 D200에 연결하지 않습니다.
        """

    static let removeTitle = "D200 헬퍼 등록을 해제할까요?"
    static let removeMessage = "다시 등록할 때까지 D200에 연결할 수 없습니다. 프로필과 MK.2 연결은 그대로입니다."

    /// For the menu bar, which has no window to attach a sheet to.
    @MainActor
    static func confirmConnection(_ mode: D200LinkMode) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = connectTitle(mode)
        alert.informativeText = connectMessage(mode)
        // Return must not connect: it could come from a macro of the D200 itself.
        alert.addButton(withTitle: mode.title).keyEquivalent = ""
        alert.addButton(withTitle: "취소").keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }
}

enum D200Helper {
    static func isRegistered(_ status: SMAppService.Status) -> Bool {
        status == .enabled || status == .requiresApproval
    }

    static func title(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: "사용 가능"
        case .requiresApproval: "승인 필요"
        case .notRegistered: "등록 안 됨"
        case .notFound: "찾을 수 없음"
        @unknown default: "확인할 수 없음"
        }
    }

    static func note(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: "등록하고 승인했습니다. 이제 D200에 연결할 수 있습니다. \(DeviceLaunchNote.place)"
        case .requiresApproval: "시스템 설정의 로그인 항목에서 ColaDeck을 허용한 뒤 돌아오면 상태를 다시 확인합니다."
        case .notRegistered: "D200에 연결하려면 먼저 헬퍼를 등록하세요. 자동으로 등록하지 않습니다."
        case .notFound: "아직 등록하지 않았거나 앱에서 헬퍼를 찾지 못했습니다. 등록되지 않으면 ColaDeck을 응용 프로그램 폴더로 옮긴 뒤 다시 시도하세요."
        @unknown default: "시스템 설정의 로그인 항목에서 상태를 확인하세요."
        }
    }
}

// MARK: - Editor header

/// Takes no space for profiles without a D200.
struct D200HeaderRow: View {
    @ObservedObject var controller: D200Controller
    let controls: EditorDeviceControls
    let onOpenSettings: () -> Void

    var body: some View {
        if controls.showsD200Row(isInUse: controller.connected || controller.busy
                                     || D200Helper.isRegistered(controller.serviceStatus)) {
            HStack(spacing: 12) {
                D200HeaderStatus(controller: controller, onOpenSettings: onOpenSettings)
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        }
    }
}

/// Observes the D200 apart from the header. Shows its status and never connects or registers anything.
struct D200HeaderStatus: View {
    @ObservedObject var controller: D200Controller
    let onOpenSettings: () -> Void

    var body: some View {
        let link = D200Link(controller)
        Label(link.menuTitle, systemImage: controller.connected ? (link.mode?.symbol ?? "cable.connector.slash")
              : "cable.connector.slash")
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .layoutPriority(1)
            .help(link.mode.map { "\(link.menuTitle)\n\($0.note)" } ?? link.menuTitle)
            .accessibilityLabel("D200 연결 상태")
            .accessibilityValue(link.menuTitle)
            .accessibilityIdentifier("d200.status")
        Button("기기 설정…", action: onOpenSettings)
            .fixedSize()
            .accessibilityLabel("D200 기기 설정")
            .help("D200 헬퍼, 연결과 진단을 엽니다. 창을 열어도 연결하지 않습니다.")
            .accessibilityIdentifier("d200.settings")
    }
}

// MARK: - Settings

/// The device section of the settings hub while the D200 is chosen there. Opening it only reads the helper status.
@MainActor
struct D200Settings<Facts: View>: View {
    @ObservedObject private var controller: D200Controller
    /// Without an assigned profile, nothing here connects. Everything else stays available.
    @ObservedObject private var workspace: EditorWorkspace
    private let facts: Facts
    let together: D200Together
    @State private var confirmsRegistration = false
    @State private var confirmsRemoval = false

    /// `controller` is the first one of `together`.
    init(controller: D200Controller, together: D200Together, workspace: EditorWorkspace, facts: Facts) {
        _controller = ObservedObject(wrappedValue: controller)
        _workspace = ObservedObject(wrappedValue: workspace)
        self.together = together
        self.facts = facts
    }

    var body: some View {
        Form {
            connection
            D200PairSection(together: together, controller: controller, workspace: workspace)
            helper
            recovery
            D200DiagnosticsView(diagnostics: controller.diagnostics)
            facts
        }
        .formStyle(.grouped)
        .onAppear { controller.refreshService() }
        // The approval happens in System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.refreshService()
        }
        .onChange(of: controller.status) {
            AccessibilityNotification.Announcement(D200Link(controller).menuTitle).post()
        }
    }

    private var connection: some View {
        let link = D200Link(controller)
        return Section("지금 연결") {
            LabeledContent("D200") {
                HStack(spacing: 8) {
                    if link.isBusy { ProgressView().controlSize(.small).accessibilityHidden(true) }
                    Text(link.status)
                }
            }
            .accessibilityElement(children: .combine)
            if let mode = link.mode {
                LabeledContent("연결 방식", value: mode.title)
                SettingsNote(mode.note)
            }
            if link.isConnected {
                Button(D200Command.disconnect.title) {
                    if D200Link(controller).isConnected { controller.disconnect() }
                }
                .accessibilityIdentifier("d200.command")
                SettingsNote(D200LinkMode.changeNote)
            }
            let isAssigned = workspace.assignment(on: .d200) != nil
            D200ModeButtons(isPair: false, isEnabled: link.canConnect && isAssigned,
                            hint: link.isConnected ? D200LinkMode.changeNote
                                : !isAssigned ? DeviceSettingsRow.unassignedNote(.d200)
                                : link.isHelperReady ? "" : "먼저 헬퍼를 등록하고 승인하세요.") { mode in
                guard D200Link(controller).canConnect, workspace.assignment(on: .d200) != nil else { return }
                switch mode {
                case .normal: controller.connectNormally()
                case .diagnostic: controller.connect()
                }
            }
            Label("기본 키보드 매크로가 다른 앱에 입력될 수 있으며, 완전한 격리는 보장하지 않습니다.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            SettingsNote("화면을 전송하는 동안 누른 키는 무시될 수 있습니다. Mac을 잠가도 전송에 실패하면 이전 화면이 남을 수 있습니다. MK.2와 따로 연결하고 해제합니다.")
            SettingsNote("연결 방식과 진단 기록은 별개입니다. 기록은 두 방식 모두에서 아래의 ‘30분 동안 수집’을 직접 눌러야 시작합니다.")
        }
    }

    private var helper: some View {
        let status = controller.serviceStatus
        let isRegistered = D200Helper.isRegistered(status)
        return Section("D200 헬퍼") {
            LabeledContent("상태", value: D200Helper.title(status))
            SettingsNote(D200Helper.note(status))
            HStack(spacing: 10) {
                if isRegistered {
                    Button("등록 해제…", role: .destructive) { confirmsRemoval = true }
                        .disabled(controller.busy || controller.connected)
                        .accessibilityLabel("D200 헬퍼 등록 해제")
                        .accessibilityHint(controller.connected ? "먼저 D200 연결을 해제하세요." : "")
                        .accessibilityIdentifier("d200.helper.remove")
                } else {
                    Button("헬퍼 등록…") { confirmsRegistration = true }
                        .disabled(controller.busy)
                        .accessibilityIdentifier("d200.helper.register")
                }
                Button("로그인 항목 열기") { SMAppService.openSystemSettingsLoginItems() }
                    .help("시스템 설정에서 헬퍼를 허용하거나 끕니다.")
                    .accessibilityIdentifier("d200.helper.loginItems")
            }
            // On the row, which stays while the buttons in it change with the status.
            .alert(D200Notice.registerTitle, isPresented: $confirmsRegistration) {
                Button("등록") {
                    guard !controller.busy, !D200Helper.isRegistered(controller.serviceStatus) else { return }
                    controller.registerHelper()
                }
                Button("취소", role: .cancel) {}.keyboardShortcut(.defaultAction)
            } message: {
                Text(D200Notice.registerMessage)
            }
            .background {
                Color.clear.alert(D200Notice.removeTitle, isPresented: $confirmsRemoval) {
                    Button("등록 해제", role: .destructive) {
                        guard !controller.busy, !controller.connected else { return }
                        controller.removeHelper()
                    }
                    Button("취소", role: .cancel) {}.keyboardShortcut(.defaultAction)
                } message: {
                    Text(D200Notice.removeMessage)
                }
            }
            SettingsNote("ColaDeck을 업데이트한 뒤 헬퍼가 맞지 않으면 D200 연결 해제 → 등록 해제 → 다시 등록 순서로 갱신하세요.")
        }
    }

    private var recovery: some View {
        Section("자동 복구") {
            Toggle("끊기면 같은 D200에 다시 연결", isOn: $controller.autoRecover)
                .accessibilityIdentifier("d200.recovery")
            SettingsNote("처음에는 꺼져 있습니다. 선택은 이 Mac에 저장되어 앱을 다시 열어도 유지되며, 백업에는 포함되지 않습니다.")
            SettingsNote("ColaDeck을 열 때의 자동 연결과 별개입니다. 사용하던 연결이 끊겼을 때만, 일련번호가 같다고 확인된 기기에 다시 연결합니다. 다시 연결하는 동안에도 기본 매크로가 입력될 수 있습니다.")
        }
    }
}

/// Both ways to connect, each behind its own warning.
private struct D200ModeButtons: View {
    let isPair: Bool
    let isEnabled: Bool
    let hint: String
    /// Has to check again, because the device may have changed while the question was open.
    let connect: @MainActor (D200LinkMode) -> Void
    @State private var asks = false
    @State private var chosen = D200LinkMode.normal

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(D200LinkMode.allCases, id: \.self) { mode in
                VStack(alignment: .leading, spacing: 4) {
                    Button(mode.command(pair: isPair)) {
                        chosen = mode
                        asks = true
                    }
                    .disabled(!isEnabled)
                    .accessibilityHint(hint)
                    .accessibilityIdentifier("d200.connect.\(isPair ? "pair." : "")\(mode)")
                    SettingsNote(mode.note)
                }
            }
        }
        .alert(D200Notice.connectTitle(chosen), isPresented: $asks) {
            Button(chosen.title) { connect(chosen) }
            Button("취소", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text(D200Notice.connectMessage(chosen))
        }
    }
}

/// Two D200 always share one mode.
private struct D200PairSection: View {
    @ObservedObject var together: D200Together
    /// The first one. Also tells about changes of the second one.
    @ObservedObject var controller: D200Controller
    @ObservedObject var workspace: EditorWorkspace

    var body: some View {
        let isAssigned = workspace.assignment(on: .d200) != nil
        Section("D200 두 대") {
            if let status = together.status { LabeledContent("두 번째 D200", value: status) }
            if together.isActive {
                Button("D200 두 대 연결 해제") {
                    if together.isActive { together.disconnect() }
                }
                .accessibilityIdentifier("d200.pair.disconnect")
            }
            D200ModeButtons(isPair: true, isEnabled: together.canConnect && isAssigned,
                            hint: together.isActive || controller.canDisconnect ? D200LinkMode.changeNote
                                : isAssigned ? "" : DeviceSettingsRow.unassignedNote(.d200)) { mode in
                guard together.canConnect, workspace.assignment(on: .d200) != nil else { return }
                switch mode {
                case .normal: together.connectNormally()
                case .diagnostic: together.connect()
                }
            }
            SettingsNote("두 대는 같은 프로필을 쓰며 같은 방식으로 함께 연결합니다. ColaDeck을 열 때나 끊겼을 때 자동으로 연결하지 않으니 직접 연결하세요.")
        }
    }
}
