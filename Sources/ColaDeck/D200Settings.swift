import Accessibility
import AppKit
import ServiceManagement
import SwiftUI

// MARK: - State

enum D200Command: Equatable {
    case connect, disconnect

    /// Connecting always asks first, hence the ellipsis.
    var title: String {
        switch self {
        case .connect: "D200 연결…"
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

    var command: D200Command { isConnected ? .disconnect : .connect }
    /// Disconnecting stays possible while busy, so a stuck connection never holds the device.
    var canPerform: Bool { isConnected || (!isBusy && isHelperReady) }

    /// Names the device where the status of the MK.2 is shown as well.
    var menuTitle: String {
        if status.isEmpty { return "D200" }
        return status.hasPrefix("D200") ? status : "D200 · \(status)"
    }
}

extension D200Link {
    @MainActor
    init(_ controller: D200Controller) {
        self.init(status: controller.status, isConnected: controller.canDisconnect, isBusy: controller.busy,
                  isHelperReady: controller.serviceStatus == .enabled)
    }
}

// MARK: - Confirmations

enum D200Notice {
    static let connectTitle = "D200을 진단용으로 연결할까요?"
    static let connectMessage = """
        D200에 내장된 기본 키보드 매크로가 보호를 시작하기 전이나 끝난 뒤, 또는 보호에 실패했을 때 \
        실행 중인 다른 앱에 입력될 수 있습니다. 중요한 작업을 저장하고 다른 앱의 입력란을 닫은 뒤 연결하세요. \
        연결 중에는 D200의 키를 누르지 마세요.

        키 입력이 다른 앱과 완전히 격리된다고 보장할 수 없습니다. 지금은 진단만 하며, \
        배치에 저장한 동작은 실행하지 않습니다. Mac을 잠가도 D200 화면이 가려지지 않을 수 있습니다.
        """

    static let registerTitle = "D200 도우미를 등록할까요?"
    static let registerMessage = """
        D200 연결에 필요한 백그라운드 항목을 macOS에 등록합니다. \
        등록한 뒤 시스템 설정의 로그인 항목에서 ColaDeck을 직접 허용해야 할 수 있습니다. \
        등록만으로는 D200에 연결하지 않습니다.
        """

    static let removeTitle = "D200 도우미 등록을 해제할까요?"
    static let removeMessage = "다시 등록할 때까지 D200에 연결할 수 없습니다. D200 배치와 MK.2 연결은 그대로입니다."

    /// For the menu bar, which has no window to attach a sheet to.
    @MainActor
    static func confirmConnection() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = connectTitle
        alert.informativeText = connectMessage
        // Return must not connect: it could come from a macro of the D200 itself.
        alert.addButton(withTitle: "연결").keyEquivalent = ""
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
        case .enabled: "등록하고 승인했습니다. D200은 ‘D200 연결’을 누를 때만 연결합니다."
        case .requiresApproval: "시스템 설정의 로그인 항목에서 ColaDeck을 허용한 뒤 돌아오면 상태를 다시 확인합니다."
        case .notRegistered: "D200에 연결하려면 먼저 도우미를 등록하세요. 자동으로 등록하지 않습니다."
        case .notFound: "아직 등록하지 않았거나 앱에서 도우미를 찾지 못했습니다. 등록되지 않으면 ColaDeck을 응용 프로그램 폴더로 옮긴 뒤 다시 시도하세요."
        @unknown default: "시스템 설정의 로그인 항목에서 상태를 확인하세요."
        }
    }
}

// MARK: - Editor header

/// Observes the D200 apart from the header. Shows its status and never connects or registers anything.
struct D200HeaderStatus: View {
    @ObservedObject var controller: D200Controller
    let onOpenSettings: () -> Void

    var body: some View {
        Label(controller.status, systemImage: controller.connected ? "stethoscope" : "cable.connector.slash")
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .layoutPriority(1)
            .help("\(controller.status)\n진단 전용 연결입니다. 배치에 저장한 동작은 D200에서 실행하지 않습니다.")
            .accessibilityLabel("D200 연결 상태")
            .accessibilityValue(controller.status)
            .accessibilityIdentifier("d200.status")
        Button("D200 설정…", action: onOpenSettings)
            .fixedSize()
            .help("D200 도우미, 연결과 진단을 엽니다. 창을 열어도 연결하지 않습니다.")
            .accessibilityIdentifier("d200.settings")
    }
}

// MARK: - Settings

/// The device section of the settings hub while the D200 is being edited. Opening it only reads the helper status.
@MainActor
struct D200Settings<Facts: View>: View {
    @ObservedObject private var controller: D200Controller
    private let facts: Facts
    @State private var confirmsConnection = false
    @State private var confirmsRegistration = false
    @State private var confirmsRemoval = false

    init(controller: D200Controller, facts: Facts) {
        _controller = ObservedObject(wrappedValue: controller)
        self.facts = facts
    }

    var body: some View {
        Form {
            connection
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
        return Section("지금 연결 · 진단 전용") {
            LabeledContent("D200") {
                HStack(spacing: 8) {
                    if link.isBusy { ProgressView().controlSize(.small).accessibilityHidden(true) }
                    Text(link.status)
                }
            }
            .accessibilityElement(children: .combine)
            Button(link.command.title) {
                let current = D200Link(controller)
                guard current.command == link.command, current.canPerform else { return }
                switch link.command {
                case .connect: confirmsConnection = true
                case .disconnect: controller.disconnect()
                }
            }
            .disabled(!link.canPerform)
            .accessibilityHint(link.isConnected || link.isHelperReady ? "" : "먼저 도우미를 등록하고 승인하세요.")
            .accessibilityIdentifier("d200.command")
            .alert(D200Notice.connectTitle, isPresented: $confirmsConnection) {
                Button("연결") {
                    let current = D200Link(controller)
                    if current.command == .connect, current.canPerform { controller.connect() }
                }
                Button("취소", role: .cancel) {}.keyboardShortcut(.defaultAction)
            } message: {
                Text(D200Notice.connectMessage)
            }
            Label("기본 키보드 매크로가 다른 앱에 입력될 수 있으며, 완전한 격리는 보장하지 않습니다.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            SettingsNote("저장한 동작은 실행하지 않습니다. Mac을 잠가도 D200 화면이 가려지지 않을 수 있습니다. MK.2와 따로 연결하고 해제합니다.")
        }
    }

    private var helper: some View {
        let status = controller.serviceStatus
        let isRegistered = D200Helper.isRegistered(status)
        return Section("D200 도우미") {
            LabeledContent("상태", value: D200Helper.title(status))
            SettingsNote(D200Helper.note(status))
            HStack(spacing: 10) {
                if isRegistered {
                    Button("등록 해제…", role: .destructive) { confirmsRemoval = true }
                        .disabled(controller.busy || controller.connected)
                        .accessibilityLabel("D200 도우미 등록 해제")
                        .accessibilityHint(controller.connected ? "먼저 D200 연결을 해제하세요." : "")
                        .accessibilityIdentifier("d200.helper.remove")
                } else {
                    Button("도우미 등록…") { confirmsRegistration = true }
                        .disabled(controller.busy)
                        .accessibilityIdentifier("d200.helper.register")
                }
                Button("로그인 항목 열기") { SMAppService.openSystemSettingsLoginItems() }
                    .help("시스템 설정에서 도우미를 허용하거나 끕니다.")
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
            SettingsNote("ColaDeck을 업데이트한 뒤 도우미가 맞지 않으면 D200 연결 해제 → 등록 해제 → 다시 등록 순서로 갱신하세요.")
        }
    }

    private var recovery: some View {
        Section("자동 복구") {
            Toggle("끊기면 같은 D200에 다시 연결", isOn: $controller.autoRecover)
                .accessibilityIdentifier("d200.recovery")
            SettingsNote("직접 켰을 때만 쓰며, 일련번호가 같다고 확인된 기기에만 다시 연결합니다. 다시 연결하는 동안에도 기본 매크로가 입력될 수 있습니다.")
        }
    }
}
