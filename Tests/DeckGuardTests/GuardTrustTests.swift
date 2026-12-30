import DeckGuardShared
import Foundation
import Security
import Testing

struct GuardTrustTests {
    @Test func requirementIsStrictAndCompiles() throws {
        for id in [DeckGuard.appID, DeckGuard.helperID] {
            let text = try #require(PeerRequirement.text(identifier: id, team: "ABCDE12345"))
            #expect(text.contains("identifier \"\(id)\""))
            #expect(text.contains("certificate leaf[subject.OU] = \"ABCDE12345\""))
            var requirement: SecRequirement?
            #expect(SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess)
        }
    }

    @Test func refusesUnsafeTeamsAndIdentifiers() {
        for team in ["", "ABCDE1234", "ABCDE123456", "abcde12345", "ABCDE1234\"", "ABCDE1234É"] {
            #expect(PeerRequirement.text(identifier: DeckGuard.appID, team: team) == nil)
        }
        #expect(PeerRequirement.text(identifier: "com.example.other", team: "ABCDE12345") == nil)
    }

    @Test func testProcessIsNotTrusted() {
        #expect(throws: DeckGuardError.untrustedSignature) {
            try PeerRequirement.forPeer(DeckGuard.helperID, ownID: DeckGuard.appID)
        }
    }

    @Test func consoleNeedsOneCompleteActiveSession() {
        let user: [String: Any] = [
            "kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": true,
            "kCGSSessionUserIDKey": 501, "kCGSSessionAuditIDKey": 100_001, "kSCSecuritySessionID": 100_001
        ]
        var background = user
        background["kCGSSessionOnConsoleKey"] = false
        #expect(ConsoleIdentity.classify([background, user]) == ConsoleIdentity(uid: 501, auditSession: 100_001))
        #expect(ConsoleIdentity.classify([]) == nil)
        #expect(ConsoleIdentity.classify([background]) == nil)
        #expect(ConsoleIdentity.classify([user, user]) == nil)

        for key in ["kCGSessionLoginDoneKey", "kCGSSessionUserIDKey"] {
            var incomplete = user
            incomplete[key] = nil
            #expect(ConsoleIdentity.classify([incomplete]) == nil)
        }
        var conflicting = user
        conflicting["kSCSecuritySessionID"] = 100_002
        #expect(ConsoleIdentity.classify([conflicting]) == nil)
        var sessionless = user
        sessionless["kCGSSessionAuditIDKey"] = nil
        sessionless["kSCSecuritySessionID"] = nil
        #expect(ConsoleIdentity.classify([sessionless]) == nil)
    }

    private func resource(_ name: String) throws -> [String: Any] {
        let root = URL(filePath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "Resources/\(name)"))
        let object = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(object as? [String: Any])
    }

    @Test func helperAppIsBackgroundOnlyAndMatchesTheMainApp() throws {
        let main = try resource("Info.plist"), helper = try resource("Guard-Info.plist")
        #expect(helper["CFBundleIdentifier"] as? String == DeckGuard.helperID)
        #expect(helper["CFBundleExecutable"] as? String == DeckGuard.helperExecutable)
        #expect(helper["CFBundlePackageType"] as? String == "APPL")
        #expect(helper["LSBackgroundOnly"] as? Bool == true)
        #expect(main["CFBundleIdentifier"] as? String == DeckGuard.appID)
        for key in ["CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion"] {
            let version = try #require(main[key] as? String)
            #expect(helper[key] as? String == version)
        }
    }

    @Test func launchdPlistIsOnDemandOnly() throws {
        let plist = try resource("\(DeckGuard.helperID).plist")
        #expect(Set(plist.keys) == ["Label", "BundleProgram", "AssociatedBundleIdentifiers", "MachServices"])
        #expect(plist["Label"] as? String == DeckGuard.helperID)
        let program = "Contents/Library/LaunchServices/ColaDeck Guard.app/Contents/MacOS/ColaDeck Guard"
        #expect(plist["BundleProgram"] as? String == program)
        #expect(program == "\(DeckGuard.helperBundle)/Contents/MacOS/\(DeckGuard.helperExecutable)")
        #expect(plist["MachServices"] as? [String: Bool] == [DeckGuard.helperID: true])
    }
}
