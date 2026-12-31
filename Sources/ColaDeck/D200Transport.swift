import Foundation
import IOKit
import IOKit.hid

/// The consumer USB interface of one D200. Never opens the keyboard interface, retries, or runs actions.
///
/// Events arrive on the I/O thread, in order. `closed` is always the last one and is sent exactly once
/// after `start()`, also when opening fails.
final class D200Transport: @unchecked Sendable {
    enum Event: Sendable {
        case open
        /// The first info response was accepted.
        case info
        /// Reports sent, and reports in total, of the current ZIP.
        case progress(Int, Int)
        /// The device answered again after a ZIP. Sent after every ZIP.
        case ready
        /// A press is valid only between `ready` and the next ZIP. A release
        /// during transfer only clears the state of a previously held key.
        /// The time is the system uptime when the HID callback ran, before any queue.
        case key(Int, Bool, at: TimeInterval = ProcessInfo.processInfo.systemUptime)
        /// Answers `confirm`. Follows every key report that arrived before it. False if there may be more, or
        /// unless exactly one key is down. That includes keys pressed during a transfer, which are not reported.
        case holding(Int, Bool)
        case keepalive(Int)
        /// See `D200Fault.code`.
        case failed(Int)
        /// A successful close is zero. A vanished device is reported separately.
        case closed(Int)
    }

    private struct State {
        var started = false
        var stopped = false
        var deadline: TimeInterval = 0
        /// The controller compares the rendered frames. Every accepted ZIP needs its own reply.
        var pending: Data?
        var hold: Int?
    }

    private let consumerID: UInt64
    private let event: @Sendable (Event) -> Void
    private let lock = NSLock()
    private var state = State()

    init(consumerID: UInt64, event: @escaping @Sendable (D200Transport.Event) -> Void) {
        self.consumerID = consumerID
        self.event = event
    }

    /// Works once. The thread keeps the transport alive until the handle is closed.
    func start() {
        let first = lock.withLock {
            defer { state.started = true }
            return !state.started
        }
        guard first else { return }
        let thread = Thread { [self] in
            D200Session(transport: self, consumerID: consumerID, event: event).run()
        }
        thread.name = "ColaDeck.D200Transport"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Replaces a ZIP that is still waiting. Allowed at any time.
    func submit(_ zip: Data) {
        lock.withLock { state.pending = zip }
    }

    /// At a session boundary discard queued content before the I/O thread claims the transfer.
    func discardPending() -> Bool {
        lock.withLock {
            defer { state.pending = nil }
            return state.pending != nil
        }
    }

    /// Asks the I/O thread to deliver all waiting reports and then send `holding` with this ID.
    /// Sends nothing to the device. A newer question replaces one that is still waiting.
    func confirm(_ id: Int) { lock.withLock { state.hold = id } }

    /// Each question is taken once.
    func takeHold() -> Int? {
        lock.withLock {
            defer { state.hold = nil }
            return state.hold
        }
    }

    /// The I/O thread rechecks the stop flag before each report.
    func stop() { lock.withLock { state.stopped = true } }

    /// Allows writes until this system uptime, at most four seconds ahead. A past time revokes.
    func authorize(until: TimeInterval) {
        let deadline = D200Wire.lease(until: until, now: ProcessInfo.processInfo.systemUptime)
        lock.withLock { state.deadline = deadline }
    }

    // MARK: For the session

    fileprivate var stopped: Bool { lock.withLock { state.stopped } }
    fileprivate var hasWork: Bool { lock.withLock { state.pending != nil || state.hold != nil } }
    fileprivate var authorized: Bool {
        lock.withLock { !state.stopped && ProcessInfo.processInfo.systemUptime < state.deadline }
    }

    fileprivate func take() -> Data? {
        lock.withLock {
            guard let zip = state.pending else { return nil }
            state.pending = nil
            return zip
        }
    }
}

enum D200Fault: Error, Equatable {
    case stopped, missing, mismatch, create, removed, unauthorized
    case infoTimeout, infoInvalid, firmware, model, deviceError, unexpectedInfo
    case malformed, zip
    case command(UInt8, UInt8)
    case system(IOReturn)

    /// Diagnostic only. System errors keep their IOReturn bits; unknown commands are 0x1CCDD.
    var code: Int {
        switch self {
        case .stopped: 0
        case .missing: 1
        case .mismatch: 2
        case .create: 3
        case .removed: 4
        case .unauthorized: 5
        case .infoTimeout: 6
        case .infoInvalid: 7
        case .firmware: 8
        case .model: 9
        case .deviceError: 10
        case .unexpectedInfo: 11
        case .malformed: 12
        case .zip: 13
        case .command(let group, let command): 0x10000 | Int(group) << 8 | Int(command)
        case .system(let result): Int(UInt32(bitPattern: result))
        }
    }
}

/// Framing and parsing without any I/O.
enum D200Wire {
    static let reportSize = 1024
    static let headerSize = 8
    static let payloadSize = reportSize - headerSize
    static let magic: UInt8 = 0x7c
    static let maximumLease: TimeInterval = 4

    enum Packet: Equatable {
        case heartbeat
        /// Says nothing about whether a ZIP was accepted.
        case notice
        case key(Int, Bool)
        /// Without trailing NULs, not validated yet.
        case info([UInt8])
    }

    static let infoRequest = report(0, 3, length: 0, payload: [])
    static let background: [UInt8] = {
        let payload = Array("2|||||24H|".utf8)
        return report(0, 6, length: UInt32(payload.count), payload: payload)
    }()

    /// `length` is the declared total, which exceeds `payload` for the first report of a ZIP.
    private static func report(_ group: UInt8, _ command: UInt8, length: UInt32, payload: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = [magic, magic, group, command]
        for shift in [UInt32(0), 8, 16, 24] { bytes.append(UInt8(truncatingIfNeeded: length >> shift)) }
        return padded(bytes + payload)
    }

    private static func padded(_ bytes: [UInt8]) -> [UInt8] {
        precondition(bytes.count <= reportSize)
        return bytes + [UInt8](repeating: 0, count: reportSize - bytes.count)
    }

    /// The number of reports. Throws if the device could mistake a continuation for something else.
    static func reportCount(zip: Data) throws -> Int {
        guard !zip.isEmpty, zip.count < D200Page.archiveLimit else { throw D200Fault.zip }
        for offset in stride(from: payloadSize, to: zip.count, by: reportSize) {
            let byte = zip[zip.startIndex + offset]
            guard byte != 0, byte != magic else { throw D200Fault.zip }
        }
        return 1 + (max(0, zip.count - payloadSize) + reportSize - 1) / reportSize
    }

    /// Only for a ZIP and an index that `reportCount` accepted.
    static func report(zip: Data, index: Int) -> [UInt8] {
        let start = index == 0 ? 0 : payloadSize + (index - 1) * reportSize
        let end = min(zip.count, start + (index == 0 ? payloadSize : reportSize))
        let part = Array(zip[(zip.startIndex + start)..<(zip.startIndex + end)])
        return index == 0 ? report(0, 1, length: UInt32(zip.count), payload: part) : padded(part)
    }

    static func parse(_ bytes: [UInt8]) throws -> Packet {
        guard bytes.count == reportSize, bytes[0] == magic, bytes[1] == magic else { throw D200Fault.malformed }
        let length = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[4 + $1]) << UInt32(8 * $1) }
        switch (bytes[2], bytes[3]) {
        case (1, 3):
            guard length <= payloadSize else { throw D200Fault.malformed }
            return .heartbeat
        case (1, 11):
            guard length == 1014 else { throw D200Fault.malformed }
            return .notice
        case (1, 1):
            let index = Int(bytes[9])
            guard length == 4 || length == 1014, index <= 13,
                  bytes[8] == 1 || (index == 13 && bytes[8] == 0),
                  bytes[10] == 1, bytes[11] <= 1 else { throw D200Fault.malformed }
            return .key(index, bytes[11] == 1)
        case (3, 3):
            guard (1...UInt32(payloadSize)).contains(length) else { throw D200Fault.malformed }
            var payload = Array(bytes[headerSize..<(headerSize + Int(length))])
            while payload.last == 0 { payload.removeLast() }
            return .info(payload)
        default:
            throw D200Fault.command(bytes[2], bytes[3])
        }
    }

    static func validate(info: [UInt8]) throws {
        let data = Data(info)
        guard String(data: data, encoding: .utf8) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw D200Fault.infoInvalid }
        guard let version = object["Dversion"] as? String,
              ["2.0.3", "v2.0.3"].contains(version.lowercased()) else { throw D200Fault.firmware }
        if let value = object["DeviceType"] {
            guard let type = value as? String, type.isEmpty || type == "D200" else { throw D200Fault.model }
        }
        if let value = object["error"], value as? String != "0" {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue == 0 else { throw D200Fault.deviceError }
        }
    }

    static func lease(until: TimeInterval, now: TimeInterval) -> TimeInterval {
        until.isFinite ? min(until, now + maximumLease) : 0
    }

    /// `get` reads a registry or device property.
    static func isConsumer(get: (String) -> Any?) -> Bool {
        func number(_ key: String) -> Int? { (get(key) as? NSNumber)?.intValue }
        guard get(kIOHIDTransportKey) as? String == "USB",
              number(kIOHIDVendorIDKey) == 0x2207, number(kIOHIDProductIDKey) == 0x19,
              number(kIOHIDPrimaryUsagePageKey) == 12, number(kIOHIDPrimaryUsageKey) == 1,
              number(kIOHIDMaxInputReportSizeKey) == reportSize,
              number(kIOHIDMaxOutputReportSizeKey) == reportSize else { return false }
        // A keyboard collection on the same interface would expose typing.
        let pairs = get(kIOHIDDeviceUsagePairsKey) as? [[String: Any]] ?? []
        return !pairs.contains {
            ($0[kIOHIDDeviceUsagePageKey] as? NSNumber)?.intValue == 1 &&
                [6, 7].contains(($0[kIOHIDDeviceUsageKey] as? NSNumber)?.intValue ?? 0)
        }
    }
}

/// Created, used and closed on one thread. HID callbacks only run inside `turn`, on that same thread.
private final class D200Session {
    private let transport: D200Transport
    private let consumerID: UInt64
    private let event: @Sendable (D200Transport.Event) -> Void
    private let buffer: UnsafeMutablePointer<UInt8>

    private var device: IOHIDDevice?
    private var opened = false
    /// A retained reference to self while callbacks are registered.
    private var context: Unmanaged<D200Session>?

    private var fault: D200Fault?
    private var removed = false
    private var live = false
    private var zipStarted = false
    private var awaitingInfo = false
    private var response: [UInt8]?
    /// One identical repetition of the last response is ignored until the next ZIP.
    private var duplicate: [UInt8]?
    /// While a key is down, a question about it must not wait for a whole turn.
    private var down = Set<Int>()

    init(transport: D200Transport, consumerID: UInt64, event: @escaping @Sendable (D200Transport.Event) -> Void) {
        self.transport = transport
        self.consumerID = consumerID
        self.event = event
        buffer = .allocate(capacity: D200Wire.reportSize)
        buffer.initialize(repeating: 0, count: D200Wire.reportSize)
    }

    deinit { buffer.deallocate() }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func run() {
        do {
            try check()
            try open()
            event(.open)
            // Lets the caller authorize right after `start()`. The gate itself is in `write`.
            _ = try pump(until: now + 3) { self.transport.authorized }
            try requestInfo()
            event(.info)
            try write(D200Wire.background)
            _ = try pump(until: now + 0.3)
            try serve()
        } catch {
            live = false
            let fault = error as? D200Fault ?? .malformed
            if fault != .stopped { event(.failed(fault.code)) }
        }
        event(.closed(close()))
    }

    private func serve() throws {
        var next = now + 2
        while true {
            try drain()
            if let hold = transport.takeHold() {
                let isSettled = try settle()
                event(.holding(hold, isSettled && live && down.count == 1))
            }
            if let zip = transport.take() {
                try transfer(zip)
                next = now + 2
            }
            if try pump(until: next, { self.transport.hasWork }) { continue }
            try write(D200Wire.background)
            event(.keepalive(Int(max(0, now - next) * 1000)))
            next = now + 2
        }
    }

    private func transfer(_ zip: Data) throws {
        let total = try D200Wire.reportCount(zip: zip)
        live = false
        duplicate = nil
        zipStarted = true
        for index in 0..<total {
            try write(D200Wire.report(zip: zip, index: index))
            event(.progress(index + 1, total))
            try drain()
        }
        _ = try pump(until: now + 3)
        try requestInfo()
        event(.ready)
        live = true
    }

    private func requestInfo() throws {
        try drain() // An older response must not answer this request.
        response = nil
        awaitingInfo = true
        try write(D200Wire.infoRequest)
        guard try pump(until: now + 3, { self.response != nil }), let info = response else {
            throw D200Fault.infoTimeout
        }
        try D200Wire.validate(info: info)
    }

    // MARK: Run loop

    private func check() throws {
        if transport.stopped { throw D200Fault.stopped }
        if let fault { throw fault }
    }

    private func turn(_ seconds: TimeInterval) -> CFRunLoopRunResult {
        autoreleasepool { CFRunLoopRunInMode(.defaultMode, seconds, true) }
    }

    /// Runs callbacks until `done` or the deadline. Returns whether `done` was met.
    private func pump(until deadline: TimeInterval, _ done: () -> Bool = { false }) throws -> Bool {
        while true {
            try check()
            if done() { return true }
            let left = deadline - now
            if left <= 0 { return false }
            // Without any source the run loop returns at once.
            if turn(min(left, down.isEmpty ? 0.1 : 0.02)) == .finished { Thread.sleep(forTimeInterval: min(left, 0.02)) }
        }
    }

    /// Handles what has already arrived, without waiting.
    private func drain() throws {
        for _ in 0..<32 where turn(0) != .handledSource { break }
        try check()
    }

    /// Like `drain`, but allows for a report still on its way. False if there may be more.
    private func settle() throws -> Bool {
        for _ in 0..<32 {
            let isDone = turn(0.005) != .handledSource
            try check()
            if isDone { return true }
        }
        return false
    }

    // MARK: Input

    private func received(_ result: IOReturn, _ type: IOHIDReportType, _ id: UInt32, _ bytes: [UInt8]) {
        guard fault == nil, !transport.stopped else { return }
        guard result == kIOReturnSuccess else { fault = .system(result); return }
        guard type == kIOHIDReportTypeInput, id == 0 else { fault = .malformed; return }
        do {
            switch try D200Wire.parse(bytes) {
            case .heartbeat: break
            case .notice: if !zipStarted { throw D200Fault.command(1, 11) }
            case .key(let index, let isDown):
                if isDown { down.insert(index) } else { down.remove(index) }
                if live || !isDown { event(.key(index, isDown, at: now)) }
            case .info(let payload):
                if awaitingInfo {
                    awaitingInfo = false
                    response = payload
                    duplicate = payload
                } else if duplicate == payload {
                    duplicate = nil
                } else {
                    throw D200Fault.unexpectedInfo
                }
            }
        } catch {
            fault = error as? D200Fault ?? .malformed
        }
    }

    private func wasRemoved() {
        removed = true
        fault = .removed
    }

    // MARK: Device

    /// The only place that writes.
    private func write(_ bytes: [UInt8]) throws {
        try check()
        guard let device, opened, bytes.count == D200Wire.reportSize else { throw D200Fault.malformed }
        guard transport.authorized else {
            throw transport.stopped ? D200Fault.stopped : D200Fault.unauthorized
        }
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, bytes, bytes.count)
        guard result == kIOReturnSuccess else { throw D200Fault.system(result) }
    }

    /// The caller releases the service.
    private func findService() throws -> io_service_t {
        guard let matching = IORegistryEntryIDMatching(consumerID) else { throw D200Fault.missing }
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard result == KERN_SUCCESS else { throw D200Fault.system(result) }
        defer { if iterator != 0 { IOObjectRelease(iterator) } }
        let service = IOIteratorNext(iterator)
        guard service != 0 else { throw D200Fault.missing }
        guard entryID(service) == consumerID, IOObjectConformsTo(service, "IOHIDDevice") != 0,
              D200Wire.isConsumer(get: {
                  IORegistryEntryCreateCFProperty(service, $0 as CFString, nil, 0)?.takeRetainedValue()
              }) else {
            IOObjectRelease(service)
            throw D200Fault.mismatch
        }
        return service
    }

    private func entryID(_ service: io_service_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS ? id : nil
    }

    private func verify(_ device: IOHIDDevice) throws {
        guard entryID(IOHIDDeviceGetService(device)) == consumerID,
              D200Wire.isConsumer(get: { IOHIDDeviceGetProperty(device, $0 as CFString) })
        else { throw D200Fault.mismatch }
    }

    private func open() throws {
        let service = try findService()
        defer { IOObjectRelease(service) }
        guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { throw D200Fault.create }
        self.device = device
        try verify(device)

        let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) // never seize
        guard result == kIOReturnSuccess else { throw D200Fault.system(result) }
        opened = true
        IOObjectRelease(try findService())
        try verify(device)

        let context = Unmanaged.passRetained(self)
        self.context = context
        IOHIDDeviceRegisterInputReportCallback(device, buffer, D200Wire.reportSize, {
            context, result, _, type, id, report, length in
            guard let context else { return }
            let bytes = Array(UnsafeBufferPointer(start: report, count: max(0, min(length, D200Wire.reportSize))))
            Unmanaged<D200Session>.fromOpaque(context).takeUnretainedValue().received(result, type, id, bytes)
        }, context.toOpaque())
        IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in
            guard let context else { return }
            Unmanaged<D200Session>.fromOpaque(context).takeUnretainedValue().wasRemoved()
        }, context.toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    /// Runs after every outcome, including a partial open.
    private func close() -> Int {
        guard let device else { return 0 }
        if let context {
            // The same context pointer is needed to unregister.
            IOHIDDeviceRegisterInputReportCallback(device, buffer, D200Wire.reportSize, nil, context.toOpaque())
            IOHIDDeviceRegisterRemovalCallback(device, nil, context.toOpaque())
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        }
        var code = 0
        if opened {
            opened = false
            let result = IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            if result != kIOReturnSuccess { code = D200Fault.system(result).code }
        }
        // The device refers to the buffer, so it goes first. `run` still holds self here.
        self.device = nil
        context?.release()
        context = nil
        return code
    }

}
