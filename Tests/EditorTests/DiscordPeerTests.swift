import Darwin
import Foundation
import Testing
@testable import ColaDeck

struct DiscordPeerTests {
    private let main = "com.hnc.DiscordPTB"
    private let renderer = "com.hnc.DiscordPTB.helper.Renderer"

    private func verifier(_ identity: String, owner: String = "com.hnc.DiscordPTB",
                          peerUID: uid_t = 501, parentUID: uid_t = 501,
                          parentPID: pid_t = 37) -> DiscordPeerVerifier {
        DiscordPeerVerifier(
            currentUID: { 501 },
            peer: { _ in DiscordSocketPeer(uid: peerUID, pid: 42, token: Data([9])) },
            process: { pid in
                if pid == 42 { return DiscordProcessInfo(uid: peerUID, ppid: parentPID) }
                if pid == 37 { return DiscordProcessInfo(uid: parentUID, ppid: 1) }
                return nil
            },
            isSigned: { code, id in
                switch code {
                case .audit(let data): data == Data([9]) && identity == id
                case .pid(let pid): pid == 37 && owner == id
                }
            }
        )
    }

    @Test func allowsDirectPTBAndItsRenderer() {
        #expect(verifier(main, parentPID: 1).verify(0))
        #expect(verifier(renderer).verify(0))
    }

    @Test func rejectsUnrelatedPeersEvenUnderPTB() {
        for identity in ["com.hnc.Discord", "com.hnc.DiscordPTB.helper", renderer + ".extra", ""] {
            #expect(!verifier(identity).verify(0))
        }
        #expect(!verifier(main, peerUID: 502).verify(0))
        #expect(!verifier(renderer, peerUID: 502).verify(0))
    }

    @Test func rendererRequiresLiveSameUserPTBParent() {
        #expect(!verifier(renderer, owner: "com.hnc.Discord").verify(0))
        #expect(!verifier(renderer, owner: renderer).verify(0))
        #expect(!verifier(renderer, parentUID: 502).verify(0))
        #expect(!verifier(renderer, parentPID: 1).verify(0))
        #expect(!verifier(renderer, parentPID: 39).verify(0))
    }

    @Test func liveVerifierRejectsNonDiscordSocket() throws {
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { for fd in fds { _ = Darwin.close(fd) } }
        #expect(!DiscordPeerVerifier.live.verify(fds[0]))
    }

    @Test @MainActor func portalIsFixedAndContainsNoUserData() {
        #expect(DiscordSettings.developerPortal.absoluteString == "https://discord.com/developers/applications")
    }
}
