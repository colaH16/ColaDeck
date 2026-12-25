import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Never opens a connection; tests deliver the frames.
@MainActor private final class QuotaSocket: HASocket {
    struct Message {
        let id: Int
        let type: String
    }

    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?
    private(set) var sent: [Message] = []

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) {
        let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        sent.append(Message(id: json?["id"] as? Int ?? 0, type: json?["type"] as? String ?? ""))
    }
    func cancel() {} // Keeps the callback so tests can deliver late frames.
    func emit(_ frame: HAIncoming?) { callback?(frame) }
    func ids(_ type: String) -> [Int] { sent.filter { $0.type == type }.map(\.id) }
}

@MainActor private final class QuotaWorld {
    var sockets: [QuotaSocket] = []
    var session: ConsoleSession = .unlocked
    var time: TimeInterval = 1_000
    var changes = 0
}

@MainActor private final class QuotaRig {
    let world: QuotaWorld
    let home: HomeAssistant
    let credentials: HACredentials

    init() throws {
        let world = QuotaWorld()
        self.world = world
        credentials = try HACredentials(address: "https://home.invalid", token: "synthetic")
        home = HomeAssistant(makeSocket: { _ in
            let socket = QuotaSocket()
            world.sockets.append(socket)
            return socket
        }, console: { world.session }, now: { world.time }, automaticTimer: false)
        home.onQuotaChange = { world.changes += 1 }
    }

    /// Connects up to the request for the first snapshot, which has the ID 2.
    func open(_ other: HACredentials? = nil) throws -> QuotaSocket {
        home.connect(other ?? credentials)
        return try login()
    }

    func login() throws -> QuotaSocket {
        let socket = try #require(world.sockets.last)
        socket.emit(.challenge)
        socket.emit(.authorized)
        socket.emit(.result(1, true))
        return socket
    }

    func connect(_ rows: [HAEntity], to other: HACredentials? = nil) throws -> QuotaSocket {
        let socket = try open(other)
        socket.emit(.snapshot(2, rows))
        #expect(home.ready)
        world.changes = 0
        return socket
    }

    func revision(_ target: QuotaTarget = .codex) -> Int? { home.quotaRecord(for: target)?.revision }

    func pressFan() -> Bool {
        home.invoke(HABinding(serverID: credentials.id, entityID: "fan.desk"), visible: true, preset: nil,
                    session: world.session)
    }
}

private func record(_ revision: Int, measured: TimeInterval? = 100, account: String = "ref-a",
                    used: Double = 40, error: String? = nil) -> HAQuotaRecord {
    let sample = measured.map {
        HAQuotaSample(accountRef: account, sampleID: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!,
                      measuredAt: Date(timeIntervalSince1970: $0),
                      windows: [HAQuotaWindow(minutes: 300, usedPercent: used, resetAt: nil)])
    }
    let attempt = error.map { HAQuotaAttempt(attemptedAt: Date(timeIntervalSince1970: 500), error: $0) }
    return HAQuotaRecord(revision: revision, sample: sample, lastAttempt: attempt)
}

private func sensorID(_ target: QuotaTarget) -> String { HAQuotaRecord.entityID(for: target) ?? "sensor.missing" }

private func entity(_ id: String, _ quota: HAQuotaRecord? = nil, state: String = "ok",
                    at time: TimeInterval) -> HAEntity {
    var entity = HAEntity(id: id, name: "Test", state: state, updated: Date(timeIntervalSince1970: time))
    entity.quota = quota
    return entity
}

private let accounts: [QuotaTarget] = [.claudeMax, .claudePro, .codex]

private func sensor(_ target: QuotaTarget, _ quota: HAQuotaRecord?, state: String = "ok",
                    at time: TimeInterval) -> HAEntity {
    entity(sensorID(target), quota, state: state, at: time)
}

/// The sensor of Codex.
private func sensor(_ quota: HAQuotaRecord?, state: String = "ok", at time: TimeInterval) -> HAEntity {
    sensor(.codex, quota, state: state, at: time)
}

private func change(_ entity: HAEntity) -> HAIncoming { .changed(1, entity.id, entity) }

@MainActor struct HAQuotaTransportTests {
    // MARK: Records

    @Test func everyAccountHasItsOwnSensor() {
        #expect(Set(HAQuotaMirror.sensors.keys) == [.claudeMax, .claudePro, .codex])
        #expect(Set(HAQuotaMirror.sensors.values).count == 3)
        #expect(HAQuotaMirror.sensors(for: [.all]) == HAQuotaMirror.sensors(for: [.claudeMax, .claudePro, .codex]))
        #expect(HAQuotaMirror.sensors(for: [.codex]) == [sensorID(.codex)])
    }

    @Test func anEmptyRecordDiffersFromAnOutage() throws {
        let rig = try QuotaRig()
        _ = try rig.connect([
            sensor(.claudeMax, record(4, measured: nil), at: 10),
            sensor(.claudePro, record(5), state: "unavailable", at: 10),
            sensor(.codex, nil, at: 10) // Invalid attributes
        ])
        #expect(rig.home.quotaRecord(for: .claudeMax) == record(4, measured: nil))
        #expect(rig.home.quotaRecord(for: .claudePro) == nil && rig.home.quotaRecord(for: .codex) == nil)
        #expect(rig.home.quotaRecord(for: .all) == nil)
    }

    @Test func otherSensorsAreIgnored() throws {
        let rig = try QuotaRig()
        let socket = try rig.connect([entity("sensor.other", record(1), at: 10)])
        socket.emit(change(entity("sensor.other", record(2), at: 11)))
        #expect(QuotaTarget.allCases.allSatisfy { rig.home.quotaRecord(for: $0) == nil })
        #expect(rig.world.changes == 0)
    }

    @Test func pushedRecordsArriveWithoutARequest() throws {
        let rig = try QuotaRig()
        let socket = try rig.connect([sensor(record(1), at: 10)])
        socket.emit(change(sensor(record(2, measured: 200, used: 55), at: 11)))
        #expect(rig.home.quotaRecord(for: .codex) == record(2, measured: 200, used: 55) && rig.world.changes == 1)
        socket.emit(change(sensor(.claudeMax, record(1), at: 12)))
        #expect(rig.revision(.claudeMax) == 1 && rig.revision() == 2 && rig.world.changes == 2)
        #expect(socket.ids("get_states") == [2])
    }

    @Test func repeatedAndOlderRecordsChangeNothing() throws {
        let rig = try QuotaRig()
        let current = record(5, measured: 200)
        let socket = try rig.connect([sensor(current, at: 10)])
        // Each state is newer for the server, but its record is not.
        let stale = [current, record(5, measured: 300), record(5, measured: 200, account: "ref-b"),
                     record(4, measured: 300), record(6, measured: 199)]
        for (offset, quota) in stale.enumerated() {
            socket.emit(change(sensor(quota, at: 11 + TimeInterval(offset))))
            #expect(rig.home.quotaRecord(for: .codex) == current)
        }
        #expect(rig.world.changes == 0)
        socket.emit(change(sensor(record(7, measured: 200, error: "timeout"), at: 20)))
        #expect(rig.home.quotaRecord(for: .codex) == record(7, measured: 200, error: "timeout"))
        #expect(rig.world.changes == 1)
    }

    @Test func anEmptyRecordClearsTheSampleForGood() throws {
        let rig = try QuotaRig()
        let socket = try rig.connect([sensor(record(1, measured: 200), at: 10)])
        socket.emit(change(sensor(record(2, measured: nil), at: 11)))
        #expect(rig.home.quotaRecord(for: .codex) == record(2, measured: nil))
        socket.emit(change(sensor(record(3, measured: 150), at: 12)))
        #expect(rig.home.quotaRecord(for: .codex) == record(2, measured: nil) && rig.world.changes == 1)
        // The dates of two accounts are unrelated.
        socket.emit(change(sensor(record(4, measured: 150, account: "ref-b"), at: 13)))
        #expect(rig.home.quotaRecord(for: .codex) == record(4, measured: 150, account: "ref-b"))
    }

    @Test func theSameRecordReturnsAfterAnOutage() throws {
        let rig = try QuotaRig()
        let socket = try rig.connect([sensor(record(3), at: 10)])
        socket.emit(change(sensor(nil, state: "unavailable", at: 11)))
        #expect(rig.home.quotaRecord(for: .codex) == nil && rig.world.changes == 1)
        socket.emit(change(sensor(record(2), at: 12)))
        #expect(rig.home.quotaRecord(for: .codex) == nil && rig.world.changes == 1)
        socket.emit(change(sensor(record(3), at: 13)))
        #expect(rig.home.quotaRecord(for: .codex) == record(3) && rig.world.changes == 2)
    }

    @Test(arguments: [300.0, 100.0]) func aRecreatedSensorMayRestartItsRevisions(measured: Double) throws {
        let rig = try QuotaRig()
        let socket = try rig.connect([sensor(record(9, measured: 200), at: 10)])
        socket.emit(.changed(1, sensorID(.codex), nil))
        #expect(rig.home.quotaRecord(for: .codex) == nil && rig.world.changes == 1)
        let created = sensor(record(1, measured: measured), at: 12)
        socket.emit(change(created)) // The index asks for a snapshot to confirm it.
        #expect(!rig.home.ready && rig.home.quotaRecord(for: .codex) == nil)
        let id = try #require(socket.ids("get_states").last)
        socket.emit(.snapshot(id, [created]))
        let expected: Int? = measured > 200 ? 1 : nil // Its measurements still never go back.
        #expect(rig.home.ready && rig.revision() == expected)
    }

    // MARK: Measurements from the future

    @Test func aFutureMeasurementIsPublishedButHoldsNothingBack() throws {
        // The client uses the real clock, so these dates are far from it: 1970 and 2999.
        let rig = try QuotaRig()
        let socket = try rig.connect([sensor(record(1, measured: 200), at: 10)])
        let future = record(2, measured: 32_472_144_000)
        socket.emit(change(sensor(future, at: 11)))
        #expect(rig.home.quotaRecord(for: .codex) == future && rig.world.changes == 1)
        // What was plausible before still counts.
        socket.emit(change(sensor(record(3, measured: 199), at: 12)))
        #expect(rig.home.quotaRecord(for: .codex) == future && rig.world.changes == 1)
        socket.emit(change(sensor(record(4, measured: 300), at: 13)))
        #expect(rig.home.quotaRecord(for: .codex) == record(4, measured: 300) && rig.world.changes == 2)
        // Neither its revision nor its date brings the wrong record back.
        socket.emit(change(sensor(future, at: 14)))
        socket.emit(change(sensor(record(5, measured: 299), at: 15)))
        #expect(rig.revision() == 4 && rig.world.changes == 2)
    }

    /// Whatever the policy refuses as a future date must not hold back a later record, and nothing else.
    @Test(arguments: [(60.0, false), (61.0, true)])
    func theToleranceIsThatOfThePolicy(ahead: TimeInterval, isRefused: Bool) throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let first = record(1, measured: 10_000 + ahead), second = record(2, measured: 10_000)

        let suite = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let status = QuotaPreferences(defaults: defaults)
            .evaluate(.codex, mac: QuotaReading(), ha: first, serverID: UUID(), now: now)
        #expect((status.ha.error == .invalidData) == isRefused && (status.ha.sample == nil) == isRefused)

        var mirror = HAQuotaMirror(wallClock: { now })
        mirror.observe(.codex, sensor(first, at: 10))
        #expect(mirror.records[.codex] == first)
        mirror.observe(.codex, sensor(second, at: 11))
        #expect(mirror.records[.codex] == (isRefused ? second : first))
    }

    @Test func aWrongDateStaysHarmlessOnceTheClockReachesIt() {
        var time: TimeInterval = 10_000
        var mirror = HAQuotaMirror(wallClock: { Date(timeIntervalSince1970: time) })
        mirror.observe(.codex, sensor(record(1, measured: 13_600), at: 10))
        time = 13_590
        mirror.observe(.codex, sensor(record(2, measured: 13_580), at: 11))
        #expect(mirror.records[.codex]?.revision == 2)
        mirror.observe(.codex, sensor(record(3, measured: 13_570), at: 12))
        #expect(mirror.records[.codex]?.revision == 2)
    }

    @Test func futureMeasurementsKeepTheirOwnOrder() {
        var mirror = HAQuotaMirror(wallClock: { Date(timeIntervalSince1970: 10_000) })
        mirror.observe(.codex, sensor(record(1, measured: 30_000), at: 10))
        mirror.observe(.codex, sensor(record(2, measured: 20_000), at: 11))
        #expect(mirror.records[.codex]?.revision == 1)
        mirror.observe(.codex, sensor(record(3, measured: 40_000), at: 12))
        #expect(mirror.records[.codex]?.revision == 3)
        mirror.observe(.codex, sensor(record(4, measured: 9_000), at: 13))
        #expect(mirror.records[.codex]?.revision == 4)
        // The correct record ended the old order.
        mirror.observe(.codex, sensor(record(5, measured: 20_000), at: 14))
        #expect(mirror.records[.codex]?.revision == 5)
    }

    @Test func aCorrectedMacClockFreesTheRecords() {
        var time: TimeInterval = 50_000 // Far too late
        var mirror = HAQuotaMirror(wallClock: { Date(timeIntervalSince1970: time) })
        mirror.observe(.codex, sensor(record(1, measured: 40_000), at: 10))
        time = 10_000
        mirror.observe(.codex, sensor(record(2, measured: 9_000), at: 11))
        #expect(mirror.records[.codex]?.revision == 2)
    }

    @Test func aRecreatedSensorIsNotHeldBackByAFutureMeasurement() {
        var mirror = HAQuotaMirror(wallClock: { Date(timeIntervalSince1970: 10_000) })
        mirror.observe(.codex, sensor(record(8, measured: 9_000), at: 10))
        mirror.observe(.codex, sensor(record(9, measured: 30_000), at: 11))
        mirror.observe(.codex, nil)
        mirror.observe(.codex, sensor(record(1, measured: 8_000), at: 12))
        #expect(mirror.records.isEmpty)
        mirror.observe(.codex, sensor(record(2, measured: 9_500), at: 13))
        #expect(mirror.records[.codex]?.revision == 2)
    }

    // MARK: Events during a full snapshot

    @Test func eventsDuringTheFirstSnapshotCount() throws {
        let rig = try QuotaRig(), socket = try rig.open()
        rig.world.changes = 0
        socket.emit(change(sensor(.claudeMax, record(3, measured: 300), at: 30)))
        socket.emit(change(sensor(.claudePro, record(1, measured: 100), at: 10)))
        socket.emit(.changed(1, sensorID(.codex), nil))
        #expect(rig.home.quotaRecord(for: .claudeMax) == nil && rig.world.changes == 0)
        socket.emit(.snapshot(2, [sensor(.claudeMax, record(2, measured: 200), at: 20),
                                  sensor(.claudePro, record(2, measured: 200), at: 20),
                                  sensor(.codex, record(2, measured: 200), at: 20)]))
        #expect(rig.revision(.claudeMax) == 3 && rig.revision(.claudePro) == 2 && rig.revision(.codex) == nil)
        #expect(rig.world.changes == 1)
    }

    @Test func aRepeatedSnapshotNeverRewinds() throws {
        let rig = try QuotaRig()
        let fan = entity("fan.desk", state: "off", at: 10)
        let socket = try rig.connect([fan, sensor(record(5, measured: 200), at: 10)])
        #expect(rig.pressFan())
        socket.emit(.result(3, false)) // A refused device request reads everything again.
        #expect(socket.ids("get_states") == [2, 4] && !rig.home.ready)
        #expect(rig.home.quotaRecord(for: .codex) == nil && !rig.home.requestQuota([.codex]))
        socket.emit(.snapshot(4, [fan, sensor(record(4, measured: 100), at: 20)]))
        #expect(rig.home.ready && rig.home.quotaRecord(for: .codex) == record(5, measured: 200))
        #expect(rig.world.changes == 2)
    }

    // MARK: Explicit reads

    @Test func requestsShareOneReadOfOnlyTheirAccounts() throws {
        let rig = try QuotaRig()
        let fan = entity("fan.desk", state: "off", at: 10)
        let socket = try rig.connect([fan] + accounts.map { sensor($0, record(1), at: 10) })
        #expect(rig.home.requestQuota([.codex]) && rig.home.requestQuota([.codex, .claudeMax]))
        #expect(socket.ids("get_states") == [2, 3] && rig.home.ready && rig.world.changes == 0)

        // A device request runs at the same time, and only its own event confirms it.
        #expect(rig.pressFan())
        let newer = accounts.map { sensor($0, record(2, measured: 200), at: 20) }
        socket.emit(.snapshot(3, [entity("fan.desk", state: "on", at: 20)] + newer))
        #expect(rig.home.ready && rig.revision(.codex) == 2 && rig.revision(.claudeMax) == 2)
        #expect(rig.revision(.claudePro) == 1 && rig.world.changes == 1)
        #expect(rig.home.entity("fan.desk") == fan)
        #expect(rig.home.label("fan.desk", server: rig.credentials.id) == "대기")
        #expect(rig.home.entities.first { $0.id == sensorID(.codex) }?.quota?.revision == 2)
        socket.emit(change(entity("fan.desk", state: "on", at: 21)))
        #expect(rig.home.label("fan.desk", server: rig.credentials.id) == "켜짐")
        #expect(socket.sent.map(\.type) == ["auth", "subscribe_events", "get_states", "get_states", "call_service"])
    }

    @Test func rapidRequestsAreNotRepeated() throws {
        let rig = try QuotaRig()
        let rows = [sensor(record(1), at: 10)]
        let socket = try rig.connect(rows)
        #expect(rig.home.requestQuota([.codex]))
        socket.emit(.snapshot(3, rows))
        #expect(rig.world.changes == 0) // An unchanged answer is no news.
        #expect(rig.home.requestQuota([.codex]) && socket.ids("get_states") == [2, 3])
        #expect(rig.home.requestQuota([.claudePro]) && socket.ids("get_states") == [2, 3, 4])
        socket.emit(.snapshot(4, rows))
        rig.world.time += HomeAssistant.quotaCooldown
        #expect(rig.home.requestQuota([.all]) && socket.ids("get_states") == [2, 3, 4, 5])
    }

    @Test func liveChangesBeatARunningRead() throws {
        let rig = try QuotaRig()
        let old = accounts.map { sensor($0, record(1), at: 10) }
        let socket = try rig.connect(old)
        #expect(rig.home.requestQuota([.all]))
        socket.emit(change(sensor(.claudeMax, record(2, measured: 200), at: 20)))
        socket.emit(.changed(1, sensorID(.claudePro), nil))
        // The answer still has the old states and leaves one sensor out.
        socket.emit(.snapshot(3, Array(old.prefix(2))))
        #expect(rig.revision(.claudeMax) == 2 && rig.revision(.claudePro) == nil && rig.revision(.codex) == 1)
        #expect(rig.world.changes == 2 && rig.home.ready && socket.ids("get_states") == [2, 3])
    }

    @Test func aRefusedReadKeepsTheConnectionAndCanBeRepeated() throws {
        let rig = try QuotaRig()
        let socket = try rig.connect([sensor(record(1), at: 10)])
        #expect(rig.home.requestQuota([.codex]))
        socket.emit(.result(3, false))
        #expect(rig.home.ready && rig.revision() == 1 && rig.world.changes == 0)
        #expect(rig.home.requestQuota([.codex]) && socket.ids("get_states") == [2, 3, 4])
    }

    @Test func anUnansweredReadExpiresAndRevealsALostConnection() throws {
        let rig = try QuotaRig()
        let socket = try rig.connect([sensor(record(1), at: 10)])
        #expect(rig.home.requestQuota([.codex]))
        rig.world.time += HomeAssistant.refreshTimeout - 1
        rig.home.tick()
        #expect(rig.home.requestQuota([.codex]))
        #expect(socket.ids("ping").isEmpty && socket.ids("get_states") == [2, 3])
        rig.world.time += 1
        rig.home.tick()
        #expect(rig.home.ready && socket.ids("ping").count == 1)
        socket.emit(.snapshot(3, [sensor(record(2, measured: 200), at: 20)]))
        #expect(rig.revision() == 1) // Too late

        // Another read must not hide that the ping stays unanswered.
        #expect(rig.home.requestQuota([.codex]) && socket.ids("get_states").count == 3)
        rig.world.time += 10
        rig.home.tick()
        #expect(!rig.home.ready && rig.home.isWaitingToRetry && rig.home.quotaRecord(for: .codex) == nil)
        #expect(!rig.home.requestQuota([.codex]))
    }

    @Test func aPongLeavesTheRunningReadItsTime() throws {
        let rig = try QuotaRig()
        let socket = try rig.connect([sensor(record(1), at: 10)])
        rig.world.time += 15
        rig.home.tick()
        let ping = try #require(socket.ids("ping").last)
        #expect(rig.home.requestQuota([.codex]))
        socket.emit(.pong(ping))
        rig.world.time += 20
        rig.home.tick()
        #expect(socket.ids("ping") == [ping] && rig.home.ready)
        let id = try #require(socket.ids("get_states").last)
        socket.emit(.snapshot(id, [sensor(record(2, measured: 200), at: 20)]))
        #expect(rig.revision() == 2)
    }

    @Test(arguments: [true, false])
    func aFinishedRefreshLeavesTheRunningReadItsTime(isAnswered: Bool) throws {
        let rig = try QuotaRig()
        let rows = [sensor(record(1), at: 10)]
        let socket = try rig.connect(rows)
        rig.world.time += HomeAssistant.refreshInterval
        rig.home.tick()
        #expect(socket.ids("get_states") == [2, 3])
        rig.world.time += 10
        #expect(rig.home.requestQuota([.codex]) && socket.ids("get_states") == [2, 3, 4])
        socket.emit(isAnswered ? .snapshot(3, rows) : .result(3, false))
        rig.world.time += HomeAssistant.refreshTimeout - 1
        rig.home.tick()
        #expect(socket.ids("ping").isEmpty && rig.home.ready)
        socket.emit(.snapshot(4, [sensor(record(2, measured: 200), at: 20)]))
        #expect(rig.revision() == 2 && rig.world.changes == 1)
        // The usual pings go on after the answer.
        rig.world.time += 15
        rig.home.tick()
        #expect(socket.ids("ping").count == 1)
    }

    @Test func aFullSnapshotReplacesARunningRead() throws {
        let rig = try QuotaRig()
        let fan = entity("fan.desk", state: "off", at: 10)
        let socket = try rig.connect([fan, sensor(record(1), at: 10)])
        #expect(rig.home.requestQuota([.codex]) && rig.pressFan())
        socket.emit(.result(4, false))
        socket.emit(.snapshot(3, [sensor(record(2, measured: 200), at: 20)]))
        #expect(!rig.home.ready && rig.home.quotaRecord(for: .codex) == nil)
        socket.emit(.snapshot(5, [fan, sensor(record(3, measured: 300), at: 30)]))
        #expect(rig.home.ready && rig.revision() == 3)
    }

    @Test func requestsNeedAnAccountAConnectionAndAKnownSession() throws {
        let rig = try QuotaRig()
        #expect(!rig.home.requestQuota([.codex]))
        let early = try rig.open()
        #expect(!rig.home.requestQuota([.codex]) && early.ids("get_states") == [2])
        let socket = try rig.connect([sensor(record(1), at: 10)])
        rig.world.session = .unknown
        #expect(!rig.home.requestQuota([.codex]))
        rig.world.session = .unlocked
        #expect(!rig.home.requestQuota([]) && socket.ids("get_states") == [2])
        rig.world.session = .locked // The coordinator decides which accounts are permitted.
        #expect(rig.home.requestQuota([.codex]))
    }

    // MARK: Connections

    @Test func aLostConnectionClearsRecordsAndStartsOver() throws {
        let rig = try QuotaRig()
        let old = try rig.connect([sensor(record(9, measured: 200), at: 10)])
        #expect(rig.home.requestQuota([.codex]))
        old.emit(nil)
        #expect(rig.home.quotaRecord(for: .codex) == nil && rig.world.changes == 1)
        rig.home.retryNow()
        let fresh = try rig.login()
        #expect(fresh !== old)
        // A new connection trusts its own snapshot, even if the server was restored from a backup.
        fresh.emit(.snapshot(2, [sensor(record(1, measured: 100), at: 5)]))
        old.emit(.snapshot(3, [sensor(record(10, measured: 300), at: 30)]))
        old.emit(change(sensor(record(10, measured: 300), at: 30)))
        #expect(rig.revision() == 1 && rig.world.changes == 2)
        // The read that was lost does not hold back the next one.
        #expect(rig.home.requestQuota([.codex]) && fresh.ids("get_states") == [2, 3])
    }

    @Test func anotherServerNeverShowsTheOldRecords() throws {
        let rig = try QuotaRig()
        let old = try rig.connect([sensor(record(9), at: 10)])
        var seen: [(server: UUID?, revision: Int?)] = []
        rig.home.onQuotaChange = { [weak home = rig.home] in
            seen.append((home?.serverID, home?.quotaRecord(for: .codex)?.revision))
        }
        let other = try HACredentials(address: "https://second.invalid", token: "synthetic-b")
        let fresh = try rig.open(other)
        #expect(seen.map { $0.server } == [nil, other.id])
        #expect(seen.allSatisfy { $0.revision == nil })
        old.emit(change(sensor(record(10, measured: 200), at: 20)))
        #expect(rig.home.quotaRecord(for: .codex) == nil && seen.count == 2)
        fresh.emit(.snapshot(2, [sensor(record(1, account: "ref-b"), at: 5)]))
        #expect(seen.last?.server == other.id && seen.last?.revision == 1)
        rig.home.disconnect()
        #expect(rig.home.quotaRecord(for: .codex) == nil && seen.count == 4 && seen.last?.server == nil)
    }
}
