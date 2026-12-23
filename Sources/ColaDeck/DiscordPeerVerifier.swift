import Darwin
import Foundation
import Security

struct DiscordSocketPeer: Sendable { let uid: uid_t; let pid: pid_t; let token: Data }
struct DiscordProcessInfo: Sendable { let uid: uid_t; let ppid: pid_t }
enum DiscordPeerCode: Sendable { case audit(Data), pid(pid_t) }

struct DiscordPeerVerifier: Sendable {
    var currentUID: @Sendable () -> uid_t
    var peer: @Sendable (Int32) -> DiscordSocketPeer?
    var process: @Sendable (pid_t) -> DiscordProcessInfo?
    var isSigned: @Sendable (DiscordPeerCode, String) -> Bool

    private static let mainID = "com.hnc.DiscordPTB"
    private static let rendererID = "com.hnc.DiscordPTB.helper.Renderer"

    func verify(_ fd: Int32) -> Bool {
        let me = currentUID()
        guard let peer = peer(fd), peer.uid == me, peer.pid > 1 else { return false }
        let code = DiscordPeerCode.audit(peer.token)
        if isSigned(code, Self.mainID) { return true }

        // Only the official PTB renderer directly owned by PTB may act on its behalf.
        guard isSigned(code, Self.rendererID),
              let before = process(peer.pid), before.uid == me, before.ppid > 1,
              let parent = process(before.ppid), parent.uid == me,
              isSigned(.pid(before.ppid), Self.mainID),
              let after = process(peer.pid), after.uid == me, after.ppid == before.ppid
        else { return false }
        // Bind the parent lookup to the same living socket peer, even across PID reuse.
        return isSigned(code, Self.rendererID)
    }
}

extension DiscordPeerVerifier {
    static let live = DiscordPeerVerifier(
        currentUID: { geteuid() },
        peer: { livePeer($0) },
        process: { liveProcess($0) },
        isSigned: { liveIsSigned($0, $1) }
    )

    private static func livePeer(_ fd: Int32) -> DiscordSocketPeer? {
        var uid = uid_t.max, gid = gid_t.max
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }

        var pid: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLen) == 0,
              pidLen == socklen_t(MemoryLayout<pid_t>.size) else { return nil }

        var token = audit_token_t()
        var tokenLen = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenLen) == 0,
              tokenLen == socklen_t(MemoryLayout<audit_token_t>.size),
              token.val.1 == uid, // effective UID
              pid_t(bitPattern: token.val.5) == pid // PID
        else { return nil }
        return DiscordSocketPeer(uid: uid, pid: pid, token: withUnsafeBytes(of: token) { Data($0) })
    }

    private static func liveProcess(_ pid: pid_t) -> DiscordProcessInfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              let ppid = pid_t(exactly: info.pbi_ppid) else { return nil }
        return DiscordProcessInfo(uid: info.pbi_uid, ppid: ppid)
    }

    private static func liveIsSigned(_ peer: DiscordPeerCode, _ id: String) -> Bool {
        let attributes: CFDictionary
        switch peer {
        case .audit(let token): attributes = [kSecGuestAttributeAudit as String: token] as CFDictionary
        case .pid(let pid): attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        }
        let text = "anchor apple generic and identifier \"\(id)\""
            + " and certificate leaf[subject.OU] = \"53Q6R32WPB\""
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
