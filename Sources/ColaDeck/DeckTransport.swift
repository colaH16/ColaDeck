import Foundation
import DeckHID
import DeckCore

enum USBError: Error, Equatable {
    case missing, multiple, occupied, connection, disconnected, output, close
    /// Only while reconnecting: the device has no usable serial, is a different one, or recovery was paused.
    case unidentified, replacement, interrupted

    var message: String {
        switch self {
        case .missing: "MK.2를 연결한 뒤 다시 시도하세요."
        case .multiple: "지원 기기가 여러 대입니다. 한 대만 연결하세요."
        case .occupied: "다른 앱의 점유 또는 접근 권한을 확인하세요."
        case .connection: "MK.2를 열 수 없습니다."
        case .disconnected: "기기 연결 또는 입력이 끊겼습니다."
        case .output: "키 표시 실패 · 기기 화면을 확인하세요."
        case .close: "USB 반납 확인 실패 · 기기 상태를 확인하세요."
        case .unidentified: "같은 기기인지 확인할 수 없습니다. 직접 연결하세요."
        case .replacement: "다른 MK.2가 연결되었습니다. 직접 연결하세요."
        case .interrupted: "자동 복구를 중단했습니다. 직접 연결하세요."
        }
    }
}

/// Tells whether a device that comes back is the one that was unplugged. Lives in memory only:
/// never print, log or store it. There is no fallback to the port or the model.
struct DeckIdentity: Equatable, Sendable {
    private let serial: String

    /// Nil for anything that cannot be a unique serial, such as a placeholder of equal characters.
    init?(_ serial: String) {
        let bytes = Array(serial.utf8)
        guard (4...64).contains(bytes.count), Set(bytes).count > 1,
              !["unknown", "none", "null", "default", "serialnumber", "1234", "12345678",
                "123456789", "0123456789", "1234567890"].contains(serial.lowercased()),
              bytes.allSatisfy({ byte in
                  switch byte {
                  case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                       UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "-"), UInt8(ascii: "_"): true
                  default: false
                  }
              }) else { return nil }
        self.serial = serial
    }

    /// The only check that lets a recovery go on.
    func verify(_ found: DeckIdentity?) throws {
        guard let found else { throw USBError.unidentified }
        guard found == self else { throw USBError.replacement }
    }
}

/// Without these, printing or dumping any value that contains an identity would reveal the serial.
extension DeckIdentity: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "DeckIdentity" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

struct HIDReport {
    let bytes: [UInt8]
    let time: TimeInterval

    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()

    static func seconds(_ ticks: UInt64) -> TimeInterval { Double(ticks) * secondsPerTick }
    static var now: TimeInterval { seconds(mach_absolute_time()) }
}

protocol DeckTransport: AnyObject {
    func open() throws
    func read() throws -> HIDReport?
    func write(_ bytes: [UInt8], feature: Bool) throws
    func close() -> Bool

    /// The device opened last. Nil if it has no usable serial; it then works, but cannot be recovered.
    var identity: DeckIdentity? { get }
    /// Whether the system has removed this device. Any other error leaves it false. Read it just before
    /// `close()`: after a failed read or write it can wait up to half a second for the confirmation.
    var removed: Bool { get }
    /// Opens the device only if it is the expected one. Otherwise nothing is opened or left behind.
    func open(matching expected: DeckIdentity) throws
}

/// A transport that cannot tell devices apart never recovers.
extension DeckTransport {
    var identity: DeckIdentity? { nil }
    var removed: Bool { false }
    func open(matching expected: DeckIdentity) throws { throw USBError.unidentified }
}

/// The C calls behind `USBTransport`. Tests replace all of them.
struct HIDCalls {
    var find: () -> (device: OpaquePointer?, status: Int32) = {
        var status: Int32 = 0
        let device: OpaquePointer? = cd_find(&status)
        return (device, status)
    }
    /// Finds only the device with this USB registry ID.
    var findSelected: (UInt64) -> (device: OpaquePointer?, status: Int32) = { id in
        var status: Int32 = 0
        let device: OpaquePointer? = cd_find_parent(id, &status)
        return (device, status)
    }
    /// USB registry IDs of all connected devices.
    var list: () -> (ids: [UInt64], status: Int32) = {
        var ids = [UInt64](repeating: 0, count: 32)
        var status: Int32 = 0
        let count = cd_parents(&ids, 32, &status)
        return (Array(ids.prefix(max(0, Int(count)))), status)
    }
    var serial: (OpaquePointer) -> String? = { device in
        var bytes = [UInt8](repeating: 0, count: 64)
        let length = cd_serial(device, &bytes, 64)
        return length > 0 ? String(decoding: bytes.prefix(Int(length)), as: UTF8.self) : nil
    }
    var start: (OpaquePointer) -> Int32 = { cd_start($0) }
    var read: (OpaquePointer, inout [UInt8], inout UInt64) -> Int32 = { device, buffer, ticks in
        let capacity = Int32(buffer.count)
        return cd_read(device, &buffer, capacity, &ticks)
    }
    var write: (OpaquePointer, [UInt8], Bool) -> Bool = { device, bytes, feature in
        cd_write(device, feature, bytes, Int32(bytes.count))
    }
    var removed: (OpaquePointer) -> Bool = { cd_removed($0) }
    var close: (OpaquePointer) -> Bool = { cd_close($0) }
}

/// Created and used exclusively inside a single worker thread.
final class USBTransport: DeckTransport {
    private let calls: HIDCalls
    /// Nil opens only a device that is the only one.
    private let deviceID: UInt64?
    private var handle: OpaquePointer?
    private var buffer = [UInt8](repeating: 0, count: 1024)
    private var wasRemoved = false
    /// Both this and `removed` stay available after `close()`, until the next open.
    private(set) var identity: DeckIdentity?

    init(calls: HIDCalls) {
        self.calls = calls
        deviceID = nil
    }

    convenience init() { self.init(calls: HIDCalls()) }

    /// Opens only the device with this ID from `deviceIDs()`, never another one in its place.
    init(deviceID: UInt64, calls: HIDCalls = HIDCalls()) {
        self.calls = calls
        self.deviceID = deviceID
    }

    /// USB registry IDs of all connected devices, without opening any. Safe on any thread.
    /// An ID is valid until the device is unplugged and says nothing about its identity.
    static func deviceIDs(calls: HIDCalls = HIDCalls()) throws -> [UInt64] {
        let found = calls.list()
        guard found.status == 0 else { throw failure(found.status) }
        return found.ids.sorted()
    }

    /// Checks whether the expected device is back, without opening it. Safe on any thread, and
    /// independent of any open transport. `open(matching:)` checks again.
    static func probe(matching expected: DeckIdentity) throws {
        try probe(matching: expected, calls: HIDCalls())
    }

    static func probe(matching expected: DeckIdentity, calls: HIDCalls) throws {
        try probe(matching: expected, selected: nil, calls)
    }

    /// The same check for one of several connected devices.
    static func probe(matching expected: DeckIdentity, deviceID: UInt64, calls: HIDCalls = HIDCalls()) throws {
        try probe(matching: expected, selected: deviceID, calls)
    }

    private static func probe(matching expected: DeckIdentity, selected: UInt64?, _ calls: HIDCalls) throws {
        let device = try find(selected, calls)
        defer { _ = calls.close(device) }
        try expected.verify(identify(device, calls))
    }

    private static func find(_ deviceID: UInt64?, _ calls: HIDCalls) throws -> OpaquePointer {
        let found = deviceID.map { calls.findSelected($0) } ?? calls.find()
        guard let device = found.device else { throw failure(found.status) }
        return device
    }

    private static func identify(_ device: OpaquePointer, _ calls: HIDCalls) -> DeckIdentity? {
        calls.serial(device).flatMap { DeckIdentity($0) }
    }

    private static func failure(_ status: Int32) -> USBError {
        switch status {
        case 1: .missing
        case 2: .multiple
        case 3: .occupied
        default: .connection
        }
    }

    func open() throws { try open { _ in } }
    func open(matching expected: DeckIdentity) throws { try open { try expected.verify($0) } }

    /// `check` sees the very device that is opened next.
    private func open(_ check: (DeckIdentity?) throws -> Void) throws {
        guard handle == nil else { throw USBError.connection }
        identity = nil
        wasRemoved = false
        let device = try Self.find(deviceID, calls)
        let found = Self.identify(device, calls)
        do {
            try check(found)
            let status = calls.start(device)
            guard status == 0 else { throw Self.failure(status) }
        } catch {
            _ = calls.close(device) // Never used, so there is nothing to report.
            throw error
        }
        handle = device
        identity = found
    }

    var removed: Bool {
        if !wasRemoved, let handle { wasRemoved = calls.removed(handle) }
        return wasRemoved
    }

    func read() throws -> HIDReport? {
        guard let handle else { throw USBError.disconnected }
        var ticks: UInt64 = 0
        let n = calls.read(handle, &buffer, &ticks)
        guard n >= 0 else { throw USBError.disconnected }
        return n == 0 ? nil : HIDReport(bytes: Array(buffer.prefix(Int(n))), time: HIDReport.seconds(ticks))
    }

    func write(_ bytes: [UInt8], feature: Bool) throws {
        guard let handle, calls.write(handle, bytes, feature) else {
            throw USBError.output
        }
    }

    func close() -> Bool {
        guard let handle else { return true }
        self.handle = nil
        return calls.close(handle)
    }
}
