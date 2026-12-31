import Foundation

public enum DeckGuard {
    public static let appID = "com.github.colaH16.ColaDeck"
    /// Signing identifier, launchd label and Mach service name of the daemon.
    public static let helperID = "com.github.colaH16.ColaDeck.Guard"
    /// The background-only app that contains the daemon, relative to the main app.
    package static let helperBundle = "Contents/Library/LaunchServices/ColaDeck Guard.app"
    package static let helperExecutable = "ColaDeck Guard"
    /// 3: the daemon moved into its own app. Older apps and helpers must not be mixed with it.
    public static let protocolVersion = 3
    public static let leaseNanoseconds: UInt64 = 5_000_000_000
    /// Each for a different device and on its own connection.
    public static let maximumLeases = 2
    package static let success = 0
}

/// One connection carries at most one lease, and one device has at most one. Lease replies are 0 or a Guard error.
/// Acquire can also return a tagged D200OpenFailure. The read-only query uses D200Access.reply.
@objc(ColaDeckGuardXPC)
public protocol DeckGuardXPC {
    func monitoringAccess(version: Int, reply: @escaping @Sendable (Int) -> Void)
    func acquire(version: Int, parentID: UInt64, reply: @escaping @Sendable (Int) -> Void)
    func renew(version: Int, reply: @escaping @Sendable (Int) -> Void)
    func endLease(version: Int, reply: @escaping @Sendable (Int) -> Void)
}

public enum DeckGuardError: Int, Error, Sendable {
    // Raw values cross the process boundary. Do not renumber.
    case versionMismatch = 1
    case wrongSession = 2
    case busy = 3
    case notOwner = 4
    case deviceNotFound = 5
    case deviceAmbiguous = 6
    case deviceMismatch = 7
    case deviceChanged = 8
    case registryFailed = 9
    case notPermitted = 10
    case exclusiveAccess = 11
    case openFailed = 12
    /// The device disappeared, so nothing is seized, but it was not closed normally.
    case deviceGone = 13
    /// The keyboard may still be seized. The daemon exits right after this reply.
    case closeFailed = 14
    case notPrivileged = 15
    case monitoringRequired = 16

    // Only raised inside the app.
    case untrustedSignature = 100
    case untrustedPeer = 101
    case notEnabled = 102
    case connectionLost = 103
    case timedOut = 104
    case badReply = 105
}
