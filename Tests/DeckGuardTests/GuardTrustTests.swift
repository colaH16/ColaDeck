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

    @Test func launchdPlistIsOnDemandOnly() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "Resources/\(DeckGuard.helperID).plist"))
        let object = try PropertyListSerialization.propertyList(from: data, format: nil)
        let plist = try #require(object as? [String: Any])
        #expect(Set(plist.keys) == ["Label", "BundleProgram", "AssociatedBundleIdentifiers", "MachServices"])
        #expect(plist["Label"] as? String == DeckGuard.helperID)
        #expect(plist["BundleProgram"] as? String == "Contents/Library/LaunchServices/\(DeckGuard.helperID)")
        #expect(plist["MachServices"] as? [String: Bool] == [DeckGuard.helperID: true])
    }
}
