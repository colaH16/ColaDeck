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
        var devices: [BatteryDevice] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let device = device(host: host, get: { property($0, on: service) }) {
                devices.append(device)
            }
        }
        return IOIteratorIsValid(iterator) != 0 ? unique(devices) : []
    }

    // Never resolve duplicate identities by the enumeration order.
    static func unique(_ devices: [BatteryDevice]) -> [BatteryDevice] {
        Dictionary(grouping: devices, by: \.target).values.compactMap {
            $0.count == 1 ? $0.first : nil
        }.sorted { ($0.name, $0.target.id) < ($1.name, $1.target.id) }
    }

    static func device(host: String, get: (String) -> Any?) -> BatteryDevice? {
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
            default: return nil
            }
        default: return nil
        }
        guard let vendor = get("VendorID") as? Int, let product = get("ProductID") as? Int,
              vendor > 0, product > 0, !host.isEmpty else { return nil }
        // Require a specific hardware identity. Names, model numbers and USB ports aren't identities.
        let identity: String
        if let raw = get("DeviceAddress") as? String {
            let address = raw.lowercased().filter { $0 != ":" && $0 != "-" }
            guard address.utf8.count == 12, address.allSatisfy(\.isHexDigit),
                  address != "000000000000", address != "ffffffffffff" else { return nil }
            identity = "address:" + address
        } else if let serial = (get("SerialNumber") as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  (6...128).contains(serial.utf8.count), Set(serial).count > 1,
                  !["unknown", "default", "123456", "12345678", "123456789", "1234567890"].contains(serial.lowercased()) {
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
