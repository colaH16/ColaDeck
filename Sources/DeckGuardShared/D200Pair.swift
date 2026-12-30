import Foundation
import IOKit

/// The two HID interfaces of the only attached D200, found without opening anything.
public struct D200Pair: Equatable, Sendable {
    /// Registry ID of the USB device. A replugged device gets a new one.
    public let parentID: UInt64
    public let consumerID: UInt64
    package let keyboardID: UInt64
    public let serial: String?

    public static func discover() throws -> D200Pair {
        try validate(parents: Registry.usbParents(), devices: Registry.hidDevices())
    }
}

package struct USBParentRecord: Sendable {
    package var id: UInt64
    package var location: UInt32?

    package init(id: UInt64, location: UInt32?) {
        self.id = id
        self.location = location
    }
}

package struct HIDRecord: Sendable {
    package var id: UInt64
    package var parentID: UInt64?
    package var location: UInt32?
    package var vendor: Int?
    package var product: Int?
    package var transport: String?
    package var interface: Int?
    package var usagePage: Int?
    package var usage: Int?
    package var maxInput: Int?
    package var maxOutput: Int?
    package var serial: String?

    package init(id: UInt64, parentID: UInt64?, location: UInt32?, vendor: Int?, product: Int?,
                 transport: String?, interface: Int?, usagePage: Int?, usage: Int?,
                 maxInput: Int?, maxOutput: Int?, serial: String?) {
        self.id = id
        self.parentID = parentID
        self.location = location
        self.vendor = vendor
        self.product = product
        self.transport = transport
        self.interface = interface
        self.usagePage = usagePage
        self.usage = usage
        self.maxInput = maxInput
        self.maxOutput = maxOutput
        self.serial = serial
    }

    fileprivate func matches(interface: Int, page: Int, usage: Int, input: Int, output: Int) -> Bool {
        self.interface == interface && usagePage == page && self.usage == usage
            && maxInput == input && maxOutput == output
    }
}

extension D200Pair {
    package static let vendor = 0x2207
    package static let product = 0x0019

    /// `parents` and `devices` hold everything with the D200 vendor and product ID.
    package static func validate(parents: [USBParentRecord], devices: [HIDRecord]) throws -> D200Pair {
        guard let parent = parents.first else { throw DeckGuardError.deviceNotFound }
        guard parents.count == 1, devices.count <= 2 else { throw DeckGuardError.deviceAmbiguous }
        guard devices.count == 2 else { throw DeckGuardError.deviceNotFound }
        guard let location = parent.location, devices.allSatisfy({
            $0.parentID == parent.id && $0.location == location
                && $0.vendor == vendor && $0.product == product && $0.transport == "USB"
        }) else { throw DeckGuardError.deviceMismatch }

        let consumers = devices.filter { $0.matches(interface: 0, page: 12, usage: 1, input: 1024, output: 1024) }
        let keyboards = devices.filter { $0.matches(interface: 2, page: 1, usage: 6, input: 8, output: 1) }
        guard consumers.count == 1, keyboards.count == 1 else { throw DeckGuardError.deviceMismatch }
        let serial = consumers[0].serial.flatMap { $0.isEmpty ? nil : $0 }
        return D200Pair(parentID: parent.id, consumerID: consumers[0].id,
                        keyboardID: keyboards[0].id, serial: serial)
    }
}

package enum Registry {
    /// The caller releases the service. Nil if it is gone.
    package static func service(id: UInt64) throws -> io_service_t? {
        guard let matching = IORegistryEntryIDMatching(id) else { throw DeckGuardError.registryFailed }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { throw DeckGuardError.registryFailed }
        guard iterator != 0 else { return nil }
        defer { IOObjectRelease(iterator) }
        let service = IOIteratorNext(iterator)
        if service != 0 { return service }
        guard IOIteratorIsValid(iterator) != 0 else { throw DeckGuardError.registryFailed }
        return nil
    }

    fileprivate static func usbParents() throws -> [USBParentRecord] {
        try collect("IOUSBHostDevice") { entry in
            guard isD200(entry) else { return nil }
            return USBParentRecord(id: try entryID(entry), location: location(entry, "locationID"))
        }
    }

    fileprivate static func hidDevices() throws -> [HIDRecord] {
        try collect("IOHIDDevice") { entry in
            let parent = ancestor(of: entry, class: "IOUSBHostDevice")
            defer { if let parent { IOObjectRelease(parent) } }
            let vendor = number(entry, "VendorID"), product = number(entry, "ProductID")
            // Also keeps devices that only claim the IDs, so that validation refuses them.
            guard (vendor == D200Pair.vendor && product == D200Pair.product)
                    || parent.map(isD200) == true else { return nil }
            let interface = ancestor(of: entry, class: "IOUSBHostInterface")
            defer { if let interface { IOObjectRelease(interface) } }
            return HIDRecord(
                id: try entryID(entry),
                parentID: try parent.map(entryID),
                location: location(entry, "LocationID"),
                vendor: vendor, product: product,
                transport: property(entry, "Transport") as? String,
                interface: interface.flatMap { number($0, "bInterfaceNumber") },
                usagePage: number(entry, "PrimaryUsagePage"),
                usage: number(entry, "PrimaryUsage"),
                maxInput: number(entry, "MaxInputReportSize"),
                maxOutput: number(entry, "MaxOutputReportSize"),
                serial: property(entry, "SerialNumber") as? String)
        }
    }

    private static func collect<T>(_ name: String, _ read: (io_registry_entry_t) throws -> T?) throws -> [T] {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching(name),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { throw DeckGuardError.registryFailed }
        guard iterator != 0 else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [T] = []
        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != 0 else { break }
            defer { IOObjectRelease(entry) }
            if let value = try read(entry) { result.append(value) }
        }
        // An invalid iterator means the registry changed, so the list may be incomplete.
        guard IOIteratorIsValid(iterator) != 0 else { throw DeckGuardError.registryFailed }
        return result
    }

    /// Nearest ancestor of the class. The caller releases it.
    private static func ancestor(of entry: io_registry_entry_t, class name: String) -> io_registry_entry_t? {
        var current = entry
        while true {
            var parent: io_registry_entry_t = 0
            let status = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            if current != entry { IOObjectRelease(current) }
            guard status == KERN_SUCCESS, parent != 0 else { return nil }
            if IOObjectConformsTo(parent, name) != 0 { return parent }
            current = parent
        }
    }

    private static func isD200(_ usb: io_registry_entry_t) -> Bool {
        number(usb, "idVendor") == D200Pair.vendor && number(usb, "idProduct") == D200Pair.product
    }

    private static func entryID(_ entry: io_registry_entry_t) throws -> UInt64 {
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS, id != 0
        else { throw DeckGuardError.registryFailed }
        return id
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, nil, 0)?.takeRetainedValue()
    }

    private static func number(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        (property(entry, key) as? NSNumber)?.intValue
    }

    private static func location(_ entry: io_registry_entry_t, _ key: String) -> UInt32? {
        number(entry, key).map { UInt32(truncatingIfNeeded: $0) }
    }
}
