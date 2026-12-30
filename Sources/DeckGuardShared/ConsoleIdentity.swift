import Foundation
import IOKit

/// A login session: user and audit session.
package struct ConsoleIdentity: Equatable, Sendable {
    package let uid: UInt32
    package let auditSession: Int32

    package init(uid: UInt32, auditSession: Int32) {
        self.uid = uid
        self.auditSession = auditSession
    }

    /// The session on the console, or nil at the login window or if anything is unclear.
    package static func active() -> ConsoleIdentity? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(
            root, "IOConsoleUsers" as CFString, nil, 0
        )?.takeRetainedValue() as? [[String: Any]] else { return nil }
        return classify(users)
    }

    package static func classify(_ users: [[String: Any]]) -> ConsoleIdentity? {
        let active = users.filter { $0["kCGSSessionOnConsoleKey"] as? Bool == true }
        guard active.count == 1, let user = active.first,
              user["kCGSessionLoginDoneKey"] as? Bool == true,
              let uid = user["kCGSSessionUserIDKey"] as? NSNumber else { return nil }
        // Both keys name the same audit session. Refuse if neither exists or they disagree.
        let sessions = Set(["kCGSSessionAuditIDKey", "kSCSecuritySessionID"].compactMap {
            (user[$0] as? NSNumber)?.int32Value
        })
        guard sessions.count == 1, let session = sessions.first, session > 0 else { return nil }
        return ConsoleIdentity(uid: uid.uint32Value, auditSession: session)
    }
}
