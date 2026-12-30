import DeckGuardShared
import IOKit.hidsystem

extension D200Access {
    var label: String {
        switch self {
        case .unknown: "미결정"
        case .denied: "거절됨"
        case .granted: "허용됨"
        case .unavailable: "확인 불가"
        }
    }
}

/// A diagnostic connection has no access to an active lease's client.
@MainActor
struct D200Monitoring {
    var appStatus: @MainActor () -> D200Access
    var guardStatus: @MainActor () async -> D200Access
    var request: @MainActor () -> Void

    static func live() -> Self {
        Self(appStatus: { D200Access.current() },
             guardStatus: { await D200GuardClient().monitoringAccess() },
             request: {
                 guard D200Access.current() == .unknown else { return }
                 _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
             })
    }
}
