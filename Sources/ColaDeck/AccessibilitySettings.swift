import AppKit
import DeckCore
import SwiftUI

/// The system screen where the user allows key events. Nothing here reads or changes the permission.
enum AccessibilitySettings {
    static let title = "손쉬운 사용 설정 열기"
    static let link = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    static let help = "시스템 설정의 손쉬운 사용 화면을 엽니다. 권한은 직접 켜야 하며, 실패한 동작을 다시 실행하지 않습니다."
    static let failureTitle = "손쉬운 사용 설정을 열지 못했습니다"
    static let manualSteps =
        "시스템 설정을 직접 열고 개인정보 보호 및 보안 > 손쉬운 사용에서 ColaDeck을 켜세요. 목록에 없으면 + 버튼으로 추가하세요."

    /// Everything a key press can report when macOS may have refused its key events.
    private static let permissionNotices = [
        ShortcutFailure.permission.rawValue, LocalAction.media(.playPause).failureNotice
    ]

    /// Whether this status is about the permission. A list puts the reason between its own counts.
    static func isNeeded(for status: String) -> Bool {
        permissionNotices.contains { status.contains($0) }
    }

    /// Asks macOS once. False means the user has to go there by hand.
    @MainActor
    static func open(using opener: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        guard let url = URL(string: link) else { return false }
        return opener(url)
    }
}

/// Opens the system screen only when clicked, and explains the way there if that fails.
struct AccessibilitySettingsButton: View {
    @State private var failed = false

    var body: some View {
        Button(AccessibilitySettings.title) { failed = !AccessibilitySettings.open() }
            .help(AccessibilitySettings.help)
            .accessibilitySettingsFallback(isPresented: $failed)
    }
}

extension View {
    /// For a menu item, which is gone before it could show the alert itself.
    func accessibilitySettingsFallback(isPresented: Binding<Bool>) -> some View {
        alert(AccessibilitySettings.failureTitle, isPresented: isPresented) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(AccessibilitySettings.manualSteps)
        }
    }
}
