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

        // Opening a keyboard can itself cause a privacy request. Never prompt from the daemon.
        guard D200Access.current() == .granted else { throw DeckGuardError.monitoringRequired }
        let status = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if let failure = D200OpenFailure(status: status) { throw failure }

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
        case .closed: throw D200OpenFailure(afterOpen: problem)
        case .deviceGone: throw D200OpenFailure(afterOpen: .deviceGone)
        case .failed: throw D200OpenFailure(afterOpen: .closeFailed) // GuardCore ends the process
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
