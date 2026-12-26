import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Only an injected opener, never System Settings.
@MainActor
struct AccessibilitySettingsTests {
    @Test(arguments: [true, false])
    func opensOnlyTheAccessibilityScreenOnce(_ opened: Bool) {
        var urls = [URL]()
        let result = AccessibilitySettings.open(using: { url in
            urls.append(url)
            return opened
        })
        #expect(result == opened)
        #expect(urls.map(\.absoluteString)
            == ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"])
    }

    @Test func fallbackNamesTheWholePath() {
        #expect(AccessibilitySettings.title == "손쉬운 사용 설정 열기")
        #expect(AccessibilitySettings.manualSteps.contains("시스템 설정"))
        #expect(AccessibilitySettings.manualSteps.contains("개인정보 보호 및 보안 > 손쉬운 사용"))
    }

    @Test(arguments: ShortcutFailure.allCases)
    func onlyThePermissionFailureOffersTheSettings(_ failure: ShortcutFailure) {
        #expect(AccessibilitySettings.isNeeded(for: failure.rawValue) == (failure == .permission))
        let list = "다중 동작 2/3 중단 · \(failure.rawValue) · 완료 1"
        #expect(AccessibilitySettings.isNeeded(for: list) == (failure == .permission))
    }

    @Test(arguments: MediaAction.allCases)
    func onlyTransportKeysOfferTheSettings(_ media: MediaAction) {
        let isTransport = [.playPause, .previous, .next].contains(media)
        #expect(AccessibilitySettings.isNeeded(for: LocalAction.media(media).failureNotice) == isTransport)
    }

    @Test(arguments: ["", "USB 연결 안 됨", "단축키 요청함", "다중 동작 완료", "손쉬운 사용", StartupPolicy.elgatoNotice])
    func otherStatusesStayInTheHeader(_ status: String) {
        #expect(!AccessibilitySettings.isNeeded(for: status))
    }
}
