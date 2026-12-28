import Foundation
import IOKit

@MainActor
final class BatteryEvents {
    private var session: Session?

    init() {}

    /// Reports later arrivals and removals, not services already present.
    /// Replaces any active session. If setup fails, remains stopped.
    func start(_ changed: @escaping @MainActor @Sendable () -> Void) {
        stop()
        session = Session(changed)
    }

    /// Required when demand ends: the active session retains itself for C callbacks.
    func stop() {
        session?.invalidate()
        session = nil
    }

    @MainActor
    private final class Session {
        private var port: IONotificationPortRef?
        private var iterators: [io_iterator_t] = []
        private var changed: (@MainActor @Sendable () -> Void)?

        init?(_ changed: @escaping @MainActor @Sendable () -> Void) {
            guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
            self.port = port
            self.changed = changed
            // Balanced exactly once by invalidate(), including on partial failure.
            let context = Unmanaged.passRetained(self).toOpaque()

            CFRunLoopAddSource(
                CFRunLoopGetMain(),
                IONotificationPortGetRunLoopSource(port).takeUnretainedValue(),
                .commonModes
            )

            let callback: IOServiceMatchingCallback = { context, iterator in
                let address = UInt(bitPattern: context)
                // The notification source is scheduled only on the main run loop.
                MainActor.assumeIsolated {
                    guard let pointer = UnsafeMutableRawPointer(bitPattern: address) else { return }
                    let session = Unmanaged<Session>.fromOpaque(pointer).takeUnretainedValue()
                    withExtendedLifetime(session) {
                        // Draining releases every service and rearms the notification.
                        if session.drain(iterator) { session.changed?() }
                    }
                }
            }

            for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
                var iterator: io_iterator_t = 0
                let result = IOServiceAddMatchingNotification(
                    port,
                    type,
                    IOServiceMatching(BatteryRegistry.serviceClass),
                    callback,
                    context,
                    &iterator
                )
                if iterator != 0 { iterators.append(iterator) }
                guard result == KERN_SUCCESS, iterator != 0 else {
                    invalidate()
                    return nil
                }
                _ = drain(iterator) // Arm without reporting existing services.
            }
        }

        func invalidate() {
            guard let port else { return }
            self.port = nil
            changed = nil
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                IONotificationPortGetRunLoopSource(port).takeUnretainedValue(),
                .commonModes
            )
            for iterator in iterators { IOObjectRelease(iterator) }
            iterators.removeAll()
            IONotificationPortDestroy(port)
            Unmanaged.passUnretained(self).release()
        }

        private func drain(_ iterator: io_iterator_t) -> Bool {
            var found = false
            while case let service = IOIteratorNext(iterator), service != 0 {
                found = true
                IOObjectRelease(service)
            }
            return found
        }
    }
}
