import Foundation
import IOKit

enum ConsoleSession: Sendable {
    case unlocked, locked, unknown

    static func current() -> Self {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return .unknown }
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(
            root, "IOConsoleUsers" as CFString, nil, 0
        )?.takeRetainedValue() as? [[String: Any]] else { return .unknown }
        return classify(users, uid: getuid())
    }

    static func classify(_ users: [[String: Any]], uid: uid_t) -> Self {
        let active = users.filter { $0["kCGSSessionOnConsoleKey"] as? Bool == true }
        guard active.count == 1, let user = active.first,
              (user["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value == uid,
              user["kCGSessionLoginDoneKey"] as? Bool == true else { return .unknown }
        // A logged-in, unlocked console normally omits this key.
        guard let flag = user["CGSSessionScreenIsLocked"] else { return .unlocked }
        guard let locked = flag as? Bool else { return .unknown }
        return locked ? .locked : .unlocked
    }
}

/// Hardware reports carry a complete key snapshot, not individual edges.
struct KeyGate {
    private(set) var held = Set<Int>()
    private var suppressed = Set<Int>()

    mutating func transition() {
        suppressed.formUnion(held)
    }

    mutating func accept(_ state: Set<Int>, visible: Set<Int>) -> Set<Int> {
        suppressed.formIntersection(state)
        let down = state.subtracting(held).subtracting(suppressed).intersection(visible)
        held = state
        return down
    }

    var highlighted: Set<Int> { held.subtracting(suppressed) }
}
