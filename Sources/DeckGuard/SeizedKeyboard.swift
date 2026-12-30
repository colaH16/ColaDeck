import DeckGuardShared
import Foundation
import IOKit
import IOKit.hid

/// Holds the D200 keyboard exclusively. It never reads, writes or registers for reports.
@MainActor
final class SeizedKeyboard: GuardedKeyboard {
    private let device: IOHIDDevice
    private let entryID: UInt64

    private init(device: IOHIDDevice, entryID: UInt64) {
        self.device = device
        self.entryID = entryID
    }

    static func open(parentID: UInt64) throws -> SeizedKeyboard {
        let pair = try D200Pair.discover()
        guard pair.parentID == parentID,
              let service = try Registry.service(id: pair.keyboardID) else { throw DeckGuardError.deviceChanged }
        defer { IOObjectRelease(service) }
        guard let device = IOHIDDeviceCreate(nil, service) else { throw DeckGuardError.openFailed }

        let status = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        switch status {
        case kIOReturnSuccess: break
        case kIOReturnNotPermitted, kIOReturnNotPrivileged: throw DeckGuardError.notPermitted
        case kIOReturnExclusiveAccess: throw DeckGuardError.exclusiveAccess
        case kIOReturnNoDevice, kIOReturnNotAttached: throw DeckGuardError.deviceChanged
        default: throw DeckGuardError.openFailed
        }

        let keyboard = SeizedKeyboard(device: device, entryID: pair.keyboardID)
        let problem: DeckGuardError
        do {
            if try D200Pair.discover() == pair { return keyboard }
            problem = .deviceChanged
        } catch DeckGuardError.registryFailed {
            problem = .registryFailed
        } catch {
            problem = .deviceChanged
        }
        switch keyboard.close() {
        case .closed: throw problem
        case .deviceGone: throw DeckGuardError.deviceGone
        case .failed: throw DeckGuardError.closeFailed // GuardCore ends the process
        }
    }

    var presence: DevicePresence {
        do {
            guard let service = try Registry.service(id: entryID) else { return .gone }
            IOObjectRelease(service)
            return .present
        } catch {
            return .error
        }
    }

    func close() -> CloseOutcome {
        if IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess { return .closed }
        // Only a device known to be gone is certainly not seized any more.
        return presence == .gone ? .deviceGone : .failed
    }
}
