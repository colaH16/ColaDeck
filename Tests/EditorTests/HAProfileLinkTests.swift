import Foundation
import Testing
@testable import ColaDeck

/// Only injected sessions and openers, never the real console state or a browser.
@MainActor
struct HAProfileLinkTests {
    private func link(_ address: String, http: Bool = false) -> String? {
        HACredentials.profileSecurityURL(address: address, allowLocalHTTP: http)?.absoluteString
    }

    @Test(arguments: [
        ("https://home.invalid", "https://home.invalid/profile/security"),
        ("https://home.invalid/", "https://home.invalid/profile/security"),
        ("https://home.invalid:8123", "https://home.invalid:8123/profile/security"),
        ("https://home.invalid:8123/", "https://home.invalid:8123/profile/security"),
        ("https://home.invalid:443", "https://home.invalid:443/profile/security"),
        ("HTTPS://Home.Invalid", "https://home.invalid/profile/security"),
        ("https://192.168.1.20:8123", "https://192.168.1.20:8123/profile/security"),
        ("https://[fd00::1]", "https://[fd00::1]/profile/security"),
        ("https://[fd00::1]:8123/", "https://[fd00::1]:8123/profile/security")
    ])
    func secureAddressKeepsSchemeHostAndPort(_ address: String, _ expected: String) {
        #expect(link(address) == expected)
        // The HTTP opt-in must not change an https address.
        #expect(link(address, http: true) == expected)
    }

    @Test(arguments: [
        "", "home.invalid", "https://", "ftp://home.invalid", "javascript:alert(1)", "file:///etc/hosts",
        "wss://home.invalid", " https://home.invalid", "https://user@home.invalid",
        "https://user:pass@home.invalid", "https://home.invalid/sub", "https://home.invalid//",
        "https://home.invalid/profile/security", "https://home.invalid?a=b", "https://home.invalid/?a=b",
        "https://home.invalid#x", "https://home.invalid/#x", "https://home.invalid\\@other.invalid",
        "https://home.invalid/%2e", "https://home.invalid:0", "https://home.invalid:65536",
        "https://home.invalid:", "https://[fd00::1", "https://[nope]"
    ])
    func anythingBeyondHostAndPortIsRejected(_ address: String) {
        #expect(link(address) == nil)
        #expect(link(address, http: true) == nil)
    }

    @Test(arguments: ["10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.20"])
    func privateHTTPNeedsPermission(_ host: String) {
        let address = "http://\(host):8123/"
        #expect(link(address) == nil)
        #expect(link(address, http: true) == "http://\(host):8123/profile/security")
    }

    @Test(arguments: ["8.8.8.8", "127.0.0.1", "172.32.0.1", "home.local", "[fd00::1]", "10.0.0.01",
                      "user@10.0.0.1", "10.0.0.1/x", "10.0.0.1?a", "10.0.0.1#x"])
    func otherHTTPIsRejectedEvenWithPermission(_ host: String) {
        #expect(link("http://" + host, http: true) == nil)
    }

    @Test func clickOpensTheShownPageOnce() throws {
        let shown = try #require(URL(string: "https://home.invalid:8123/profile/security"))
        var urls = [URL]()
        let result = HAProfileLink.open(
            shown: shown, address: "https://home.invalid:8123/", allowLocalHTTP: false,
            session: { .unlocked }, using: { urls.append($0); return true })
        #expect(result == .opened)
        #expect(result.message.isEmpty)
        #expect(urls == [shown])
    }

    @Test(arguments: ["https://other.invalid", "https://home.invalid:8123", "http://home.invalid",
                      "https://home.invalid/sub", ""])
    func changedAddressNeverOpensTheOldPage(_ address: String) throws {
        let shown = try #require(HACredentials.profileSecurityURL(
            address: "https://home.invalid", allowLocalHTTP: false))
        var opened = 0
        let result = HAProfileLink.open(
            shown: shown, address: address, allowLocalHTTP: false,
            session: { .unlocked }, using: { _ in opened += 1; return true })
        #expect(result == .stale)
        #expect(!result.message.isEmpty)
        #expect(opened == 0)
    }

    @Test(arguments: [true, false])
    func permissionIsCheckedAgainOnClick(_ allowed: Bool) throws {
        let address = "http://192.168.1.20:8123"
        let shown = try #require(HACredentials.profileSecurityURL(address: address, allowLocalHTTP: true))
        var urls = [URL]()
        let result = HAProfileLink.open(
            shown: shown, address: address, allowLocalHTTP: allowed,
            session: { .unlocked }, using: { urls.append($0); return true })
        #expect(result == (allowed ? .opened : .stale))
        #expect(urls == (allowed ? [shown] : []))
    }

    @Test(arguments: [ConsoleSession.locked, .unknown])
    func onlyAnUnlockedSessionOpens(_ session: ConsoleSession) throws {
        let address = "https://home.invalid"
        let shown = try #require(HACredentials.profileSecurityURL(address: address, allowLocalHTTP: false))
        var opened = 0
        let result = HAProfileLink.open(
            shown: shown, address: address, allowLocalHTTP: false,
            session: { session }, using: { _ in opened += 1; return true })
        #expect(result == .locked)
        #expect(!result.message.isEmpty)
        #expect(opened == 0)
    }

    @Test func browserFailureIsReportedWithoutRetry() throws {
        let address = "https://home.invalid"
        let shown = try #require(HACredentials.profileSecurityURL(address: address, allowLocalHTTP: false))
        var attempts = 0
        let result = HAProfileLink.open(
            shown: shown, address: address, allowLocalHTTP: false,
            session: { .unlocked }, using: { _ in attempts += 1; return false })
        #expect(result == .failed)
        #expect(result.message.contains("열지 못했습니다"))
        #expect(attempts == 1)
    }

    @Test func writtenPathAndHTTPWarningAreComplete() {
        #expect(HAProfileLink.steps
            == "Home Assistant 왼쪽 아래 내 프로필 → 보안 → 맨 아래 ‘장기 액세스 토큰’ → ‘토큰 만들기’")
        #expect(HAProfileLink.httpWarning.contains("로그인"))
        #expect(HAProfileLink.httpWarning.contains("암호화되지 않습니다"))
    }
}
