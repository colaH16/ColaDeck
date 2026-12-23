import AppKit
import ServiceManagement
import SwiftUI

@MainActor
struct StartupSettings: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(StartupPolicy.haKey) private var connectHA = false
    @AppStorage(StartupPolicy.usbKey) private var connectUSB = false
    @State private var status: SMAppService.Status = SMAppService.mainApp.status
    @State private var isBusy = false
    @State private var errorMessage: String?

    // 승인 대기도 '등록됨'으로 표시해 사용자가 바로 해제할 수 있게 합니다.
    private var isRegistered: Bool { status == .enabled || status == .requiresApproval }

    private var statusText: String {
        switch status {
        case .enabled: "로그인 시 자동으로 실행됩니다."
        case .requiresApproval: "등록되었지만 시스템 설정의 승인이 필요합니다. 승인 전에는 자동 실행되지 않습니다."
        case .notRegistered: "로그인 항목에 등록되어 있지 않습니다."
        case .notFound: "로그인 항목을 찾을 수 없습니다. 켜지지 않으면 앱을 응용 프로그램 폴더로 옮긴 뒤 다시 시도하세요."
        @unknown default: "로그인 항목 상태를 확인할 수 없습니다."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("로그인") {
                    Toggle("로그인 시 ColaDeck 실행", isOn: Binding(
                        get: { isRegistered },
                        set: { setLoginItem($0) }
                    ))
                    .disabled(isBusy)
                    HStack {
                        note(statusText)
                        if isBusy { ProgressView().controlSize(.small) }
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                    if status == .requiresApproval || errorMessage != nil {
                        Button("시스템 설정에서 로그인 항목 열기") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
                Section("Home Assistant") {
                    Toggle("앱 시작 시 저장된 HA 연결 사용", isOn: $connectHA)
                    note("시작할 때 키체인에 저장된 토큰을 읽으므로 macOS가 접근 허용을 요청할 수 있습니다.")
                    Label("저장된 주소가 HTTP이면 토큰이 암호화되지 않은 채 전송되어 같은 네트워크에서 노출될 수 있습니다. 가능하면 HTTPS를 사용하세요.",
                          systemImage: "lock.open.trianglebadge.exclamationmark")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                Section("Stream Deck MK.2") {
                    Toggle("앱 시작 시 MK.2 연결", isOn: $connectUSB)
                    note("Elgato가 실행 중이면 USB 연결을 건너뜁니다. Elgato 앱을 종료한 후 ‘MK.2 연결’을 다시 누르세요.")
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
        }
        .frame(width: 480, height: 540)
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func refresh() {
        guard !isBusy else { return }
        let latest = SMAppService.mainApp.status
        if latest != status { errorMessage = nil }
        status = latest
    }

    private func setLoginItem(_ enable: Bool) {
        guard !isBusy, enable != isRegistered else { return }
        isBusy = true
        errorMessage = nil
        Task {
            var failure: String?
            do {
                try await Self.updateLoginItem(enable)
            } catch {
                failure = error.localizedDescription
            }
            status = SMAppService.mainApp.status
            // 등록 직후의 승인 대기는 오류가 아니라 상태 안내로 표시합니다.
            if let failure, !(enable && isRegistered) {
                errorMessage = "로그인 항목을 \(enable ? "등록" : "해제")하지 못했습니다. \(failure)"
            }
            isBusy = false
        }
    }

    // SMAppService 인스턴스가 액터 경계를 넘지 않도록 내부에서 가져옵니다.
    private nonisolated static func updateLoginItem(_ enable: Bool) async throws {
        if enable {
            try SMAppService.mainApp.register()
        } else {
            try await SMAppService.mainApp.unregister()
        }
    }
}
