import IOKit
import IOKit.hidsystem

/// Only the current process can answer for itself. A query never requests access.
public enum D200Access: Int, Sendable {
    case unknown = 0, denied = 1, granted = 2, unavailable = 3

    package static func current() -> Self {
        classify(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent))
    }

    package static func classify(_ status: IOHIDAccessType) -> Self {
        switch status {
        case kIOHIDAccessTypeGranted: .granted
        case kIOHIDAccessTypeDenied: .denied
        case kIOHIDAccessTypeUnknown: .unknown
        default: .unavailable
        }
    }

    // Separate range from both a successful lease (0) and Guard/transport errors.
    package var reply: Int { 200 + rawValue }

    package static func decode(_ reply: Int) -> Self {
        guard (200...203).contains(reply) else { return .unavailable }
        return Self(rawValue: reply - 200) ?? .unavailable
    }
}

/// An acquisition failure after the device open call. Tag 1 stores the actual
/// nonzero IOReturn. Tag 2 means open succeeded but a later safety check failed.
package struct D200OpenFailure: Error, Equatable {
    package let status: Int32
    private let laterError: DeckGuardError?
    private static let marker = 1 << 32

    package init?(status: Int32) {
        guard status != kIOReturnSuccess else { return nil }
        self.status = status
        laterError = nil
    }

    package init(afterOpen error: DeckGuardError) {
        status = kIOReturnSuccess
        laterError = error
    }

    package var reply: Int {
        if let laterError { return (2 * Self.marker) | laterError.rawValue }
        return Self.marker | Int(UInt32(bitPattern: status))
    }

    package init?(reply: Int) {
        switch reply >> 32 {
        case 1: self.init(status: Int32(truncatingIfNeeded: reply))
        case 2:
            guard let error = DeckGuardError(rawValue: reply - 2 * Self.marker),
                  [.deviceChanged, .registryFailed, .deviceGone, .closeFailed, .wrongSession].contains(error)
            else { return nil }
            self.init(afterOpen: error)
        default: return nil
        }
    }

    package var reason: DeckGuardError {
        if let laterError { return laterError }
        return switch status {
        case kIOReturnNotPermitted: .notPermitted
        case kIOReturnNotPrivileged: .notPrivileged
        case kIOReturnExclusiveAccess: .exclusiveAccess
        case kIOReturnNoDevice, kIOReturnNotAttached: .deviceChanged
        default: .openFailed
        }
    }
}
