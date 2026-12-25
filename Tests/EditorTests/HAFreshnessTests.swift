import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Never opens a connection; tests deliver the frames.
@MainActor private final class ScriptedSocket: HASocket {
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

@MainActor private final class World {
    var sockets: [ScriptedSocket] = []
    var time: TimeInterval = 1_000
}

/// A synthetic home whose dates follow the same clock as its timeouts.
@MainActor private final class Rig {
    let world: World
    let home: HomeAssistant
    let credentials: HACredentials

    init(_ rows: (Date) -> [HAEntity]) throws {
        let world = World()
        self.world = world
        credentials = try HACredentials(address: "https://home.invalid", token: "synthetic")
        home = HomeAssistant(makeSocket: { _ in
            let socket = ScriptedSocket()
            world.sockets.append(socket)
            return socket
        }, console: { .unlocked }, now: { world.time }, automaticTimer: false)
        try connect(credentials, rows(date))
    }

    var date: Date { Date(timeIntervalSince1970: 1_800_000_000 + world.time) }

    func connect(_ credentials: HACredentials, _ rows: [HAEntity]) throws {
        home.connect(credentials)
        let socket = try #require(world.sockets.last)
        socket.emit(.challenge)
        socket.emit(.authorized)
        socket.emit(.result(1, true))
        socket.emit(.snapshot(2, rows))
        #expect(home.ready)
    }

    func text(_ kind: DisplayKind, _ id: String, attribute: String? = nil, server: UUID? = nil) -> String {
        home.displayText(KeyDisplay(kind: kind, serverID: server ?? credentials.id, entityID: id,
                                    attribute: attribute), now: date)
    }

    func temperature(_ id: String = "climate.a", server: UUID? = nil) -> String {
        text(.temperature, id, attribute: "current_temperature", server: server)
    }

    /// Moves the clock on, answering every ping. Returns whether the home stayed ready all the time.
    @discardableResult
    func pass(_ seconds: TimeInterval, reply: (ScriptedSocket, Int) -> Void = { _, _ in }) -> Bool {
        let end = world.time + seconds
        var stayedReady = home.ready
        while world.time < end, let socket = world.sockets.last {
            world.time += 5
            let seen = socket.sent.count
            home.tick()
            for message in socket.sent.dropFirst(seen) {
                switch message.type {
                case "ping": socket.emit(.pong(message.id))
                case "get_states": reply(socket, message.id)
                default: break
                }
            }
            stayedReady = stayedReady && home.ready
        }
        return stayedReady
    }

    /// Runs until the next background read was sent, and leaves it unanswered.
    func awaitRefresh() throws -> (socket: ScriptedSocket, id: Int) {
        let socket = try #require(world.sockets.last)
        let count = socket.ids("get_states").count
        for _ in 0..<1_000 where socket.ids("get_states").count == count { pass(5) }
        let id = try #require(socket.ids("get_states").last)
        #expect(socket.ids("get_states").count == count + 1 && home.ready)
        return (socket, id)
    }
}

private let longAgo = Date(timeIntervalSince1970: 1_790_000_000)
private let filter = "binary_sensor.filter", hours = "sensor.filter_hours"

/// A filter in need of replacement and an unused one, unchanged for months.
private func filters(updated: Date = longAgo, reported: Date?) -> [HAEntity] {
    [HAEntity(id: filter, name: "Filter", state: "on", updated: updated, reported: reported),
     HAEntity(id: hours, name: "Hours", state: "0", updated: updated, unit: "h", reported: reported)]
}

private func climate(_ temperature: Double?, id: String = "climate.a", humidity: Double? = nil,
                     unit: String? = nil, at date: Date) -> HAEntity {
    HAEntity(id: id, name: "Climate", state: "cool", updated: date, currentTemperature: temperature,
             currentHumidity: humidity, temperatureUnit: unit)
}

@MainActor struct HAFreshnessTests {
    // MARK: Unchanged states

    @Test func unchangedSensorsStayAvailableForDaysOnOneConnection() throws {
        let rig = try Rig { filters(reported: $0) }
        let generation = rig.home.generation
        let stayedReady = rig.pass(50 * 3_600) { $0.emit(.snapshot($1, filters(reported: rig.date))) }
        #expect(stayedReady && rig.home.generation == generation && rig.world.sockets.count == 1)
        #expect(rig.text(.filterAlert, filter) == "교체 필요")
        #expect(rig.text(.filterHours, hours) == "0시간")
        let rows = [filter, hours].map { rig.home.entity($0) }
        #expect(rig.home.entities == rows.compactMap(\.self) && rig.home.entities.count == 2)
        // The first read belongs to the login; the others are at least an hour apart.
        let socket = try #require(rig.world.sockets.first)
        #expect((40...51).contains(socket.ids("get_states").count))
    }

    @Test func aServerWithoutReportDatesIsJudgedByItsUpdates() throws {
        let rig = try Rig { filters(updated: $0, reported: nil) }
        rig.pass(26 * 3_600) { $0.emit(.snapshot($1, filters(updated: rig.date, reported: nil))) }
        #expect(rig.text(.filterAlert, filter) == "교체 필요")
    }

    @Test func aSilentSensorStillExpires() throws {
        var first: Date?
        let rig = try Rig { first = $0; return filters(reported: $0) }
        let last = try #require(first)
        // The server answers every time, but the sensor itself has stopped reporting.
        let answer: (ScriptedSocket, Int) -> Void = { $0.emit(.snapshot($1, filters(reported: last))) }
        rig.pass(23 * 3_600, reply: answer)
        #expect(rig.text(.filterAlert, filter) == "교체 필요")
        let stayedReady = rig.pass(2 * 3_600, reply: answer)
        #expect(stayedReady && rig.text(.filterAlert, filter) == "확인 불가")
        #expect(rig.text(.filterHours, hours) == "확인 불가")
        rig.pass(2 * 3_600) { $0.emit(.snapshot($1, filters(reported: rig.date))) }
        #expect(rig.text(.filterHours, hours) == "0시간")
    }

    @Test(arguments: [false, true]) func failedReadsNeverEndTheConnection(refused: Bool) throws {
        let rig = try Rig { filters(reported: $0) }
        let stayedReady = rig.pass(25 * 3_600) { if refused { $0.emit(.result($1, false)) } }
        let socket = try #require(rig.world.sockets.last)
        #expect(stayedReady && rig.world.sockets.count == 1)
        #expect(socket.ids("get_states").count <= 26 && !socket.ids("ping").isEmpty)
        #expect(rig.text(.filterAlert, filter) == "확인 불가")
    }

    @Test func aLateAnswerIsIgnored() throws {
        let rig = try Rig { filters(reported: $0) }
        let before = rig.home.entity(filter)
        let (socket, id) = try rig.awaitRefresh()
        rig.pass(HomeAssistant.refreshTimeout + 5)
        socket.emit(.snapshot(id, filters(reported: rig.date)))
        #expect(rig.home.ready && rig.home.entity(filter) == before)
    }

    @Test func anUnansweredReadStillRevealsALostConnection() throws {
        let rig = try Rig { filters(reported: $0) }
        let (socket, _) = try rig.awaitRefresh()
        let pings = socket.ids("ping").count
        rig.world.time += HomeAssistant.refreshTimeout
        rig.home.tick()
        #expect(socket.ids("ping").count == pings + 1 && rig.home.ready)
        rig.world.time += 10
        rig.home.tick()
        #expect(!rig.home.ready && rig.home.isWaitingToRetry)
    }

    // MARK: Reads next to events and requests

    @Test func aReadNeverOverridesLiveChanges() throws {
        let rig = try Rig { filters(reported: $0) }
        let (socket, id) = try rig.awaitRefresh()
        let off = HAEntity(id: filter, name: "Filter", state: "off", updated: rig.date)
        socket.emit(.changed(1, filter, off))
        socket.emit(.changed(1, hours, nil))
        let added = HAEntity(id: "sensor.new", name: "New", state: "1", updated: rig.date)
        socket.emit(.snapshot(id, filters(reported: rig.date.addingTimeInterval(1)) + [added]))
        #expect(rig.home.ready && rig.home.entities == [off])
        #expect(rig.text(.filterAlert, filter) == "정상")
        // A row that the answer leaves out is not removed either.
        let next = try rig.awaitRefresh()
        next.socket.emit(.snapshot(next.id, []))
        #expect(rig.home.entities == [off])
    }

    @Test(arguments: ["off", "on"]) func aReadLeavesARunningRequestAlone(state: String) throws {
        func fan(_ state: String, _ date: Date) -> HAEntity {
            HAEntity(id: "fan.desk", name: "Fan", state: state, updated: date)
        }
        let rig = try Rig { [fan("off", $0)] }
        let binding = HABinding(serverID: rig.credentials.id, entityID: "fan.desk")
        let before = rig.home.entity("fan.desk")
        let (socket, id) = try rig.awaitRefresh()
        #expect(rig.home.invoke(binding, visible: true, preset: nil, session: .unlocked))
        socket.emit(.snapshot(id, [fan(state, rig.date)]))
        #expect(rig.home.entity("fan.desk") == before)
        #expect(rig.home.label("fan.desk", server: rig.credentials.id) == "대기")
        socket.emit(.changed(1, "fan.desk", fan("on", rig.date)))
        #expect(rig.home.label("fan.desk", server: rig.credentials.id) == "켜짐")
        #expect(socket.ids("call_service").count == 1)
    }

    @Test func aReadWaitsForARunningRequest() throws {
        let rig = try Rig { [HAEntity(id: "fan.desk", name: "Fan", state: "off", updated: $0)] }
        let socket = try #require(rig.world.sockets.last)
        // Skips the pings before the read is due.
        rig.world.time += HomeAssistant.refreshInterval
        let binding = HABinding(serverID: rig.credentials.id, entityID: "fan.desk")
        #expect(rig.home.invoke(binding, visible: true, preset: nil, session: .unlocked))
        rig.home.tick()
        #expect(socket.ids("get_states").count == 1 && socket.ids("ping").count == 1)
    }

    // MARK: Temperature unit

    @Test func unitlessClimateUsesTheUnitOfItsServer() throws {
        let rig = try Rig { [climate(21.5, at: $0), climate(70, id: "climate.b", unit: "°F", at: $0),
                             climate(nil, id: "climate.c", at: $0)] }
        let socket = try #require(rig.world.sockets.last), revision = rig.home.catalogRevision
        #expect(socket.sent.map(\.type) == ["auth", "subscribe_events", "get_states", "get_config"])
        #expect(rig.temperature() == "확인 불가" && rig.temperature("climate.b") == "70°F")

        socket.emit(.temperatureUnit(99, "°F")) // Not the answer to this request.
        #expect(rig.temperature() == "확인 불가")
        socket.emit(.temperatureUnit(3, "°C"))
        #expect(rig.temperature() == "21.5°C" && rig.temperature("climate.b") == "70°F")
        #expect(rig.home.catalogRevision != revision) // An open search lists the climate now.
        let offered = rig.home.entities.filter {
            KeyDisplay(kind: .temperature, serverID: rig.credentials.id, entityID: $0.id,
                       attribute: "current_temperature").accepts($0)
        }
        #expect(offered.map(\.id) == ["climate.a", "climate.b"])

        rig.world.time += 1
        socket.emit(.changed(1, "climate.a", climate(0, at: rig.date)))
        socket.emit(.changed(1, "climate.c", climate(19, id: "climate.c", at: rig.date)))
        #expect(rig.temperature() == "0°C" && rig.temperature("climate.c") == "19°C")
        #expect(socket.ids("get_config") == [3])
    }

    @Test func theUnitIsRequestedOnlyWhenNeeded() throws {
        let rig = try Rig { [climate(21, unit: "°C", at: $0), climate(nil, id: "climate.b", at: $0)] }
        let socket = try #require(rig.world.sockets.last)
        #expect(socket.ids("get_config").isEmpty)
        for value in [20.0, 21] {
            rig.world.time += 1
            socket.emit(.changed(1, "climate.b", climate(value, id: "climate.b", at: rig.date)))
        }
        #expect(socket.ids("get_config") == [3])
        socket.emit(.temperatureUnit(3, "°F"))
        #expect(rig.temperature("climate.b") == "21°F")
    }

    @Test(arguments: [nil, .result(3, false), .result(3, true), .snapshot(3, [])] as [HAIncoming?])
    func aUselessConfigAnswerChangesNothing(answer: HAIncoming?) throws {
        let rig = try Rig { [climate(21, at: $0), HAEntity(id: "fan.desk", name: "Fan", state: "off", updated: $0)] }
        let socket = try #require(rig.world.sockets.last)
        if let answer { socket.emit(answer) }
        #expect(rig.home.ready && rig.home.entities.count == 2 && rig.temperature() == "확인 불가")
        let binding = HABinding(serverID: rig.credentials.id, entityID: "fan.desk")
        #expect(rig.home.invoke(binding, visible: true, preset: nil, session: .unlocked))
        socket.emit(.changed(1, "fan.desk", HAEntity(id: "fan.desk", name: "Fan", state: "on", updated: rig.date)))

        // Asked again with the next background read, not before.
        #expect(rig.pass(3_500) && socket.ids("get_config") == [3])
        #expect(rig.pass(200) && rig.world.sockets.count == 1)
        #expect(socket.ids("get_config").count == 2)
        let latest = try #require(socket.ids("get_config").last)
        socket.emit(.temperatureUnit(3, "°F"))
        #expect(rig.temperature() == "확인 불가")
        socket.emit(.temperatureUnit(latest, "°C"))
        #expect(rig.temperature() == "21°C")
    }

    @Test func lateAnswersNeverReachTheNextServer() throws {
        let rig = try Rig { [climate(21, at: $0)] + filters(reported: $0) }
        let (old, read) = try rig.awaitRefresh()
        let unit = try #require(old.ids("get_config").last)
        let other = try HACredentials(address: "https://second.invalid", token: "synthetic-b")
        try rig.connect(other, [climate(70, at: rig.date)] + filters(reported: longAgo))
        let fresh = try #require(rig.world.sockets.last)
        #expect(fresh !== old && fresh.ids("get_config") == [3])
        for id in [3, unit] { old.emit(.temperatureUnit(id, "°C")) }
        old.emit(.snapshot(read, filters(reported: rig.date)))
        #expect(rig.temperature(server: other.id) == "확인 불가")
        #expect(rig.text(.filterAlert, filter, server: other.id) == "확인 불가")
        fresh.emit(.temperatureUnit(3, "°F"))
        #expect(rig.temperature(server: other.id) == "70°F" && rig.temperature() == "미연결")

        // The same server is asked again after a reconnect, too.
        fresh.emit(nil)
        rig.home.retryNow()
        let again = try #require(rig.world.sockets.last)
        again.emit(.challenge)
        again.emit(.authorized)
        again.emit(.result(1, true))
        again.emit(.snapshot(2, [climate(70, at: rig.date)]))
        fresh.emit(.temperatureUnit(3, "°F"))
        #expect(rig.temperature(server: other.id) == "확인 불가" && again.ids("get_config") == [3])
    }

    // MARK: Attribute changes

    @Test(.timeLimit(.minutes(1))) func attributeChangesArePublished() async throws {
        func sensor(_ deviceClass: String?, _ date: Date) -> HAEntity {
            HAEntity(id: "sensor.a", name: "Sensor", state: "5", updated: date, unit: "%", deviceClass: deviceClass)
        }
        let rig = try Rig { [climate(21, humidity: 40, unit: "°C", at: $0), sensor(nil, $0)] }
        let socket = try #require(rig.world.sockets.last)
        let date = rig.date.addingTimeInterval(1)
        // The state itself stays the same in each step.
        for entity in [climate(22, humidity: 40, unit: "°C", at: date), climate(22, humidity: 41, unit: "°C", at: date),
                       climate(22, humidity: 41, unit: "°F", at: date), sensor("humidity", date)] {
            await withCheckedContinuation { done in
                rig.home.onDisplayChange = {
                    rig.home.onDisplayChange = nil
                    done.resume()
                }
                socket.emit(.changed(1, entity.id, entity))
            }
            #expect(rig.home.entity(entity.id) == entity)
        }
    }

    /// Delivers one change and returns whether an open picker searches again.
    private func refreshesPicker(_ rig: Rig, _ entity: (Date) -> HAEntity) throws -> Bool {
        let socket = try #require(rig.world.sockets.last), revision = rig.home.catalogRevision
        rig.world.time += 1
        let next = entity(rig.date)
        socket.emit(.changed(1, next.id, next))
        #expect(rig.home.entity(next.id)?.updated == next.updated)
        return rig.home.catalogRevision != revision
    }

    @Test func humidityRefreshesThePickerOnlyWhenItAppearsOrStops() throws {
        let rig = try Rig { [climate(21, unit: "°C", at: $0)] }
        let steps: [(humidity: Double?, refreshes: Bool)] = [(nil, false), (40, true), (41, false), (0, false),
                                                             (nil, true), (nil, false)]
        for step in steps {
            let refreshed = try refreshesPicker(rig) { climate(22, humidity: step.humidity, unit: "°C", at: $0) }
            #expect(refreshed == step.refreshes)
            let base = KeyDisplay(kind: .humidity, serverID: rig.credentials.id, entityID: "")
            #expect(rig.home.entities.compactMap { base.reading($0) }.count == (step.humidity == nil ? 0 : 1))
        }
    }

    @Test func aClimateUnitWithoutCurrentTemperatureDoesNotOfferAReading() throws {
        let rig = try Rig { [climate(nil, unit: "°C", at: $0)] }
        let display = KeyDisplay(kind: .temperature, serverID: rig.credentials.id, entityID: "")
        #expect(rig.home.entities.compactMap { display.reading($0) }.isEmpty)
        #expect(try refreshesPicker(rig) { climate(0, unit: "°C", at: $0) })
        #expect(rig.home.entities.compactMap { display.reading($0) }.count == 1)
        #expect(try !refreshesPicker(rig) { climate(21, unit: "°C", at: $0) })
        #expect(try refreshesPicker(rig) { climate(nil, unit: "°C", at: $0) })
        #expect(rig.home.entities.compactMap { display.reading($0) }.isEmpty)
    }

    @Test func unitAndDeviceClassRefreshThePicker() throws {
        func sensor(_ state: String, _ unit: String?, _ deviceClass: String?, _ date: Date) -> HAEntity {
            HAEntity(id: "sensor.a", name: "Sensor", state: state, updated: date, unit: unit, deviceClass: deviceClass)
        }
        let rig = try Rig { [sensor("5", nil, nil, $0), climate(21, unit: "°C", at: $0)] }
        #expect(try refreshesPicker(rig) { sensor("5", "%", nil, $0) })
        #expect(try refreshesPicker(rig) { sensor("5", "%", "humidity", $0) })
        #expect(try !refreshesPicker(rig) { sensor("6", "%", "humidity", $0) })
        #expect(try refreshesPicker(rig) { climate(21, unit: "K", at: $0) })
        #expect(try !refreshesPicker(rig) { climate(23, unit: "K", at: $0) })
    }

    @Test func aFirstTemperatureInTheServersUnitRefreshesThePicker() throws {
        let rig = try Rig { [climate(21, at: $0), climate(nil, id: "climate.b", at: $0)] }
        try #require(rig.world.sockets.last).emit(.temperatureUnit(3, "°C"))
        #expect(try refreshesPicker(rig) { climate(19, id: "climate.b", at: $0) })
        #expect(try !refreshesPicker(rig) { climate(20, id: "climate.b", at: $0) })
    }
}
