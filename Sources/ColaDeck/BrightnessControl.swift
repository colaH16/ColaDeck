/// The newest backlight request. Counters make a repeated commit or a quick sleep and wake visible.
struct BrightnessRequest: Equatable, Sendable {
    private(set) var settings = BrightnessSettings()
    private(set) var wakes: UInt64 = 0
    private var commits: UInt64 = 0

    mutating func commit(_ new: BrightnessSettings) {
        // Invalid levels are never used. They turn the feature off and leave the last valid levels.
        if new.isValid { settings = new } else { settings.enabled = false }
        commits &+= 1
    }
    mutating func wake() { wakes &+= 1 }
}

/// Decides which backlight level to write, at most once per trigger. Does no I/O.
struct BrightnessControl {
    private var seen = BrightnessRequest()
    /// The last level written successfully, unless the device may have lost it since.
    private var applied: Int?
    /// This connection has changed the backlight and may still restore it.
    private var managing = false
    private var due = false
    private var failed = false

    func needsCheck(_ request: BrightnessRequest) -> Bool { due || request != seen }

    mutating func sessionChanged(to session: ConsoleSession) {
        due = true
        if session == .unknown { applied = nil }
    }

    /// Consumes the trigger. `session` must have just been verified.
    mutating func level(for request: BrightnessRequest, session: ConsoleSession) -> Int? {
        guard needsCheck(request) else { return nil }
        observe(request)
        due = false
        let settings = request.settings
        let target: Int
        switch session {
        case .unlocked where settings.enabled || managing: target = settings.normal
        case .locked where settings.enabled: target = settings.locked
        default:
            // Turned off without a verified unlocked console: give up the restore, never queue it.
            if !settings.enabled { managing = false }
            return nil
        }
        guard target != applied else {
            managing = settings.enabled
            return nil
        }
        managing = true
        return target
    }

    /// The level to leave behind when USB is returned.
    mutating func releaseLevel(for request: BrightnessRequest, session: ConsoleSession) -> Int? {
        observe(request)
        guard managing, session == .unlocked, request.settings.normal != applied else { return nil }
        return request.settings.normal
    }

    /// Returns the new failure state, or nil if it did not change.
    mutating func wrote(_ level: Int, success: Bool) -> Bool? {
        applied = success ? level : nil
        // Turning off allows a single restore. A failed one is reported but never retried.
        managing = seen.settings.enabled
        guard failed == success else { return nil }
        failed = !success
        return failed
    }

    private mutating func observe(_ request: BrightnessRequest) {
        if request.wakes != seen.wakes { applied = nil }
        seen = request
    }
}
