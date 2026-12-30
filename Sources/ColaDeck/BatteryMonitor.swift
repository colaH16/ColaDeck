import AppKit
import Combine
import CryptoKit
import DeckCore
import IOKit

struct BatteryDevice: Equatable, Sendable {
    let target: BatteryTarget
    let name: String
    let percent: Int?
}

/// Only reads existing registry properties. No HID opens, input callbacks or Bluetooth discovery.
enum BatteryRegistry {
    static let serviceClass = "IOHIDEventService"

    private static func property(_ key: String, on service: io_service_t) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, nil, 0)?.takeRetainedValue()
    }

    static func read() -> [BatteryDevice] {
        let platform = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard platform != 0 else { return [] }
        defer { IOObjectRelease(platform) }
        guard let host = property("IOPlatformUUID", on: platform) as? String, UUID(uuidString: host) != nil,
              let matching = IOServiceMatching(serviceClass) else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        // Raw identifiers only live in this local snapshot.
        var services: [[String: Any]] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var properties: [String: Any] = [:]
            for key in keys { properties[key] = property(key, on: service) }
            services.append(properties)
        }
        return IOIteratorIsValid(iterator) != 0 ? devices(host: host, services: services) : []
    }

    private static let keys = [
        "BatteryPercent", "Built-In", "HasBattery", "Accessory Category", "PrimaryUsagePage", "PrimaryUsage",
        "DeviceUsagePairs", "VendorID", "ProductID", "DeviceAddress", "SerialNumber", "Product"
    ]

    static func devices(host: String, services: [[String: Any]]) -> [BatteryDevice] {
        var found = services.compactMap { service in device(host: host) { service[$0] } }
        // Direct results win over anything inferred from a sibling service.
        let direct = Set(found.map(\.target.id))
        for service in services where hasKeyboardSibling(service, in: services) {
            if let device = device(host: host, fallback: .keyboard, get: { service[$0] }),
               !direct.contains(device.target.id) {
                found.append(device)
            }
        }
        return unique(found)
    }

    /// Some keyboards report their battery on a vendor-defined service, separate from the keys.
    /// Any ambiguity about the physical device rejects the match.
    private static func hasKeyboardSibling(_ battery: [String: Any], in services: [[String: Any]]) -> Bool {
        guard battery["BatteryPercent"] != nil, battery["Accessory Category"] == nil,
              let page = number(battery["PrimaryUsagePage"]), (0xFF00...0xFFFF).contains(page),
              let vendor = number(battery["VendorID"]), vendor > 0,
              let product = number(battery["ProductID"]), product > 0,
              let serial = self.serial(battery["SerialNumber"]) else { return false }
        let model = services.filter {
            number($0["VendorID"]) == vendor && number($0["ProductID"]) == product
        }
        // Either the battery or a sibling may carry the only address linking a third service.
        let matching = model.filter { self.serial($0["SerialNumber"]) == serial }
        let known = Set(matching.compactMap { self.address($0["DeviceAddress"]) })
        guard known.count <= 1 else { return false }
        let group = model.filter {
            self.serial($0["SerialNumber"]) == serial
                || self.address($0["DeviceAddress"]).map(known.contains) == true
        }
        let addresses = group.compactMap { $0["DeviceAddress"] }.map { self.address($0) }
        let keyboards = group.filter { number($0["PrimaryUsagePage"]) == 1 && number($0["PrimaryUsage"]) == 6 }
        return group.filter { $0["BatteryPercent"] != nil }.count == 1
            && keyboards.count == 1 && self.serial(keyboards[0]["SerialNumber"]) == serial
            && group.compactMap { self.serial($0["SerialNumber"]) }.allSatisfy { $0 == serial }
            && !addresses.contains(nil) && Set(addresses).count <= 1
            && group.allSatisfy(allowsKeyboard)
    }

    private static func allowsKeyboard(_ service: [String: Any]) -> Bool {
        guard service["Built-In"] as? Bool != true,
              !isPointer(number(service["PrimaryUsagePage"]), number(service["PrimaryUsage"])) else { return false }
        if let category = service["Accessory Category"], (category as? String)?.lowercased() != "keyboard" {
            return false
        }
        guard let raw = service["DeviceUsagePairs"] else { return true }
        guard let pairs = raw as? [[String: Any]] else { return false }
        return pairs.allSatisfy {
            guard let page = number($0["DeviceUsagePage"]), let usage = number($0["DeviceUsage"]) else { return false }
            return !isPointer(page, usage)
        }
    }

    private static func isPointer(_ page: Int?, _ usage: Int?) -> Bool {
        switch (page, usage) {
        case (1, 1), (1, 2), (13, 5): true
        default: false
        }
    }

    /// Booleans also bridge to NSNumber, but are never valid numbers here.
    private static func number(_ value: Any?) -> Int? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: value.doubleValue)
    }

    private static func address(_ value: Any?) -> String? {
        guard let address = (value as? String)?.lowercased().filter({ $0 != ":" && $0 != "-" }),
              address.utf8.count == 12, address.allSatisfy(\.isHexDigit),
              address != "000000000000", address != "ffffffffffff" else { return nil }
        return address
    }

    private static func serial(_ value: Any?) -> String? {
        guard let serial = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              (6...128).contains(serial.utf8.count), Set(serial).count > 1,
              !["unknown", "default", "123456", "12345678", "123456789", "1234567890"].contains(serial.lowercased())
        else { return nil }
        return serial
    }

    // Never resolve duplicate identities by the enumeration order.
    static func unique(_ devices: [BatteryDevice]) -> [BatteryDevice] {
        Dictionary(grouping: devices, by: \.target).values.compactMap {
            $0.count == 1 ? $0.first : nil
        }.sorted { ($0.name, $0.target.id) < ($1.name, $1.target.id) }
    }

    /// `fallback` is only used when the service itself doesn't tell its kind.
    static func device(host: String, fallback: BatteryTarget.Kind? = nil, get: (String) -> Any?) -> BatteryDevice? {
        guard let level = get("BatteryPercent") as? NSNumber,
              CFGetTypeID(level) != CFBooleanGetTypeID(),
              let percent = Int(exactly: level.doubleValue), BatteryLevel(percent) != nil,
              get("Built-In") as? Bool != true, get("HasBattery") as? Bool != false else { return nil }
        let kind: BatteryTarget.Kind
        switch (get("Accessory Category") as? String)?.lowercased() {
        case "keyboard": kind = .keyboard
        case "mouse": kind = .mouse
        case "trackpad": kind = .trackpad
        case nil:
            switch (get("PrimaryUsagePage") as? Int, get("PrimaryUsage") as? Int) {
            case (1, 6): kind = .keyboard
            case (1, 2): kind = .mouse
            case (13, 5): kind = .trackpad
            default:
                guard let fallback else { return nil }
                kind = fallback
            }
        default: return nil
        }
        guard let vendor = get("VendorID") as? Int, let product = get("ProductID") as? Int,
              vendor > 0, product > 0, !host.isEmpty else { return nil }
        // Require a specific hardware identity. Names, model numbers and USB ports aren't identities.
        let identity: String
        if let raw = get("DeviceAddress") as? String {
            guard let address = self.address(raw) else { return nil }
            identity = "address:" + address
        } else if let serial = self.serial(get("SerialNumber")) {
            identity = "serial:" + serial
        } else { return nil }
        let key = "ColaDeck/battery/v1/\(host)/\(vendor)/\(product)/\(identity)"
        let id = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let name = (get("Product") as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return BatteryDevice(target: BatteryTarget(kind: kind, id: id),
                             name: name.isEmpty ? kind.title : String(name.prefix(80)), percent: percent)
    }
}

@MainActor
final class BatteryMonitor: ObservableObject {
    static let shared = BatteryMonitor()
    @Published private(set) var devices: [BatteryDevice] = []
    private let events = BatteryEvents()
    private var wake: AnyCancellable?
    private var timer: AnyCancellable?
    private var views = 0
    private var panel = false
    private var d200Panel = false
    private var revision = 0
    private var pending = false
    private let read: @Sendable () -> [BatteryDevice]
    private let observe: Bool

    init(observe: Bool = true, read: @escaping @Sendable () -> [BatteryDevice] = BatteryRegistry.read) {
        self.observe = observe
        self.read = read
    }

    func percent(_ rule: BatteryRule) -> Int? {
        devices.first { $0.target == rule.target }?.percent
    }

    func beginPicking() {
        views += 1
        updateDemand()
        if views == 1 { refresh() }
    }
    func endPicking() { views = max(0, views - 1); updateDemand() }
    func setPanel(_ active: Bool) {
        guard panel != active else { return }
        panel = active
        updateDemand()
    }

    func setD200Panel(_ active: Bool) {
        guard d200Panel != active else { return }
        d200Panel = active
        updateDemand()
    }

    private var active: Bool { views > 0 || panel || d200Panel }

    private func updateDemand() {
        guard active else {
            revision &+= 1
            events.stop()
            wake = nil
            timer = nil
            if !devices.isEmpty { devices = [] }
            return
        }
        guard timer == nil else { return }
        timer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.refresh() }
        if observe {
            // A single unrelated HID connection can add several services. Swap snapshots
            // atomically to avoid flashing every key through the unknown state.
            events.start { [weak self] in self?.topologyChanged() }
            wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
                .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.invalidate() }
        }
        refresh()
    }

    private func topologyChanged() {
        revision &+= 1
        refresh()
    }

    func invalidate() {
        revision &+= 1
        if !devices.isEmpty { devices = [] }
        refresh()
    }

    private func refresh() {
        guard active, !pending else { return }
        pending = true
        let token = revision
        Task { [weak self, read] in
            let snapshot = await Task.detached(priority: .utility, operation: read).value
            guard let self else { return }
            pending = false
            guard active else { return }
            guard revision == token else { refresh(); return }
            if devices != snapshot { devices = snapshot }
        }
    }
}
