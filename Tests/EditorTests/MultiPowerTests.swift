import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Never opens a connection; tests deliver the frames.
@MainActor private final class PowerSocket: HASocket {
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?
    private var sent: [[String: Any]] = []

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) {
        sent.append((try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:])
    }
    func cancel() {} // Keeps the callback so tests can deliver late frames.
    func emit(_ frame: HAIncoming?) { callback?(frame) }

    func messages(_ type: String) -> [[String: Any]] { sent.filter { $0["type"] as? String == type } }
    func ids(_ type: String) -> [Int] { messages(type).compactMap { $0["id"] as? Int } }
    /// Each request as "domain.service entity".
    var calls: [String] {
        messages("call_service").map { call in
            let target = (call["target"] as? [String: String])?["entity_id"] ?? "?"
            return "\(call["domain"] as? String ?? "?").\(call["service"] as? String ?? "?") \(target)"
        }
    }
}

@MainActor private final class PowerWorld {
    var sockets: [PowerSocket] = []
    var session: ConsoleSession = .unlocked
    var time: TimeInterval = 1_000
    var isValid = true
}

@MainActor private final class Step {
    private(set) var result: MultiResult?
    private(set) var task: Task<MultiResult, Never>?

    init(_ run: @escaping @MainActor () async -> MultiResult) {
        task = Task {
            let result = await run()
            self.result = result
            return result
        }
    }

    func value() async throws -> MultiResult {
        let task = try #require(task)
        return await task.value
    }
}

@MainActor private final class PowerRig {
    let world: PowerWorld
    let home: HomeAssistant
    let credentials: HACredentials

    init() throws {
        let world = PowerWorld()
        self.world = world
        credentials = try HACredentials(address: "https://home.invalid", token: "synthetic")
        home = HomeAssistant(makeSocket: { _ in
            let socket = PowerSocket()
            world.sockets.append(socket)
            return socket
        }, console: { world.session }, now: { world.time }, automaticTimer: false)
    }

    func login(_ rows: [HAEntity]) throws -> PowerSocket {
        let socket = try #require(world.sockets.last)
        socket.emit(.challenge)
        socket.emit(.authorized)
        socket.emit(.result(1, true))
        socket.emit(.snapshot(2, rows))
        #expect(home.ready)
        return socket
    }

    /// The first request on the connection has the ID 3.
    func connect(_ rows: [HAEntity], to other: HACredentials? = nil) throws -> PowerSocket {
        home.connect(other ?? credentials)
        return try login(rows)
    }

    func run(_ command: MultiPower, _ id: String, server: UUID? = nil) async -> MultiResult {
        let world = world, home = home, generation = home.generation
        // Like a list, which is bound to the connection it started with.
        return await home.multiPower(command, serverID: server ?? credentials.id, entityID: id,
                                     isValid: { world.isValid && home.generation == generation })
    }

    /// Starts a step and lets it get as far as it can without an answer.
    func start(_ command: MultiPower, _ id: String) async -> Step {
        let step = Step { await self.run(command, id) }
        await settle()
        return step
    }

    func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    func press(_ id: String) -> Bool {
        home.invoke(HABinding(serverID: credentials.id, entityID: id), visible: true, preset: nil,
                    session: world.session)
    }

    func pass(_ seconds: TimeInterval) {
        world.time += seconds
        home.tick()
    }
}

private func entity(_ id: String, _ state: String, at seconds: TimeInterval = 100) -> HAEntity {
    HAEntity(id: id, name: "Test", state: state, updated: Date(timeIntervalSince1970: seconds))
}

private func change(_ id: String, _ state: String, at seconds: TimeInterval = 101) -> HAIncoming {
    .changed(1, id, entity(id, state, at: seconds))
}

private enum Kind { case done, requested, failed, blocked, unknown, skippedDependency }

private func kind(_ result: MultiResult?) -> Kind? {
    switch result {
    case .done?: .done
    case .requested?: .requested
    case .failed?: .failed
    case .blocked?: .blocked
    case .unknown?: .unknown
    case .skippedDependency?: .skippedDependency
    case nil: nil
    }
}

private let fan = "fan.desk"

@Suite(.timeLimit(.minutes(1)))
@MainActor struct MultiPowerTests {
    // MARK: Outcomes

    @Test(arguments: [true, false]) func powerIsDoneOnlyWhenAcceptedAndConfirmed(answerFirst: Bool) async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off")])
        let step = await rig.start(.on, fan)
        #expect(socket.calls == ["fan.turn_on fan.desk"] && socket.ids("call_service") == [3])
        let answer = HAIncoming.result(3, true), report = change(fan, "on")
        socket.emit(answerFirst ? answer : report)
        await rig.settle()
        #expect(step.result == nil)
        socket.emit(answerFirst ? report : answer)
        #expect(try await step.value() == .done)
        #expect(socket.calls.count == 1 && rig.home.ready)
    }

    @Test(arguments: [("fan.a", "on"), ("switch.a", "on"), ("light.a", "on"), ("climate.a", "cool")])
    func powerUsesTheExactServiceOrNone(id: String, on: String) async throws {
        let domain = String(id.prefix { $0 != "." })
        for (command, state, service) in [(MultiPower.on, "off", "turn_on"), (.off, on, "turn_off"),
                                          (.toggle, "off", "turn_on"), (.toggle, on, "turn_off")] {
            let rig = try PowerRig(), socket = try rig.connect([entity(id, state)])
            let step = await rig.start(command, id)
            #expect(socket.calls == ["\(domain).\(service) \(id)"])
            socket.emit(.result(3, true))
            socket.emit(change(id, service == "turn_on" ? on : "off"))
            #expect(try await step.value() == .done)
        }
        for (command, state) in [(MultiPower.on, on), (.off, "off")] {
            let rig = try PowerRig(), socket = try rig.connect([entity(id, state)])
            #expect(await rig.run(command, id) == .done)
            #expect(socket.calls.isEmpty)
        }
    }

    @Test(arguments: [("scene.movie", "unknown"), ("script.hello", "off")])
    func scenesAndScriptsAreOnlyRequested(id: String, state: String) async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(id, state)])
        let step = await rig.start(.run, id)
        #expect(socket.calls == ["\(id.prefix { $0 != "." }).turn_on \(id)"])
        socket.emit(change(id, "on"))
        await rig.settle()
        #expect(step.result == nil)
        socket.emit(.result(3, true))
        #expect(try await step.value() == .requested)
    }

    @Test func stepsOnOneDeviceFollowEachOther() async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off")])
        let first = await rig.start(.on, fan)
        socket.emit(change(fan, "on"))
        socket.emit(.result(3, true))
        #expect(try await first.value() == .done)
        let second = await rig.start(.off, fan)
        #expect(socket.calls == ["fan.turn_on fan.desk", "fan.turn_off fan.desk"])
        socket.emit(change(fan, "off", at: 102))
        socket.emit(.result(4, true))
        #expect(try await second.value() == .done)
        #expect(!rig.press(fan)) // The cooldown still guards the keys.
    }

    // MARK: Nothing is sent

    @Test func unsupportedTargetsAreBlocked() async throws {
        let commands: [(MultiPower, String)] = [
            (.run, fan), (.run, "climate.a"), (.on, "scene.a"), (.toggle, "script.a"), (.on, "lock.door"),
            (.run, "lock.door"), (.off, "sensor.a"), (.on, "climate.all"), (.run, "scene.all"), (.on, "switch.bad__name")
        ]
        let rig = try PowerRig(), socket = try rig.connect(Set(commands.map { $0.1 }).map { entity($0, "off") })
        for (command, id) in commands {
            #expect(kind(await rig.run(command, id)) == .blocked, "\(command) \(id)")
        }
        #expect(socket.calls.isEmpty)
    }

    @Test func devicesThatCannotActFail() async throws {
        let rig = try PowerRig()
        let socket = try rig.connect([entity(fan, "unavailable"), entity("climate.a", "unknown"),
                                      entity("scene.a", "unavailable"), entity("script.a", "on")])
        for (command, id) in [(MultiPower.on, fan), (.off, fan), (.toggle, "climate.a"), (.run, "scene.a"),
                              (.run, "script.a"), (.on, "fan.missing")] {
            #expect(kind(await rig.run(command, id)) == .failed, "\(command) \(id)")
        }
        #expect(socket.calls.isEmpty)
    }

    @Test func everyConditionIsCheckedBeforeSending() async throws {
        let rig = try PowerRig()
        #expect(kind(await rig.run(.on, fan)) == .blocked) // Not connected
        rig.home.connect(rig.credentials)
        #expect(kind(await rig.run(.on, fan)) == .blocked) // Not logged in
        let socket = try rig.login([entity(fan, "off")])
        #expect(kind(await rig.run(.on, fan, server: UUID())) == .blocked)
        for session in [ConsoleSession.locked, .unknown] {
            rig.world.session = session
            #expect(kind(await rig.run(.on, fan)) == .blocked)
            #expect(kind(await rig.run(.off, fan)) == .blocked) // Not even if nothing needs to be sent.
        }
        rig.world.session = .unlocked
        rig.world.isValid = false
        #expect(kind(await rig.run(.on, fan)) == .blocked)
        #expect(socket.calls.isEmpty)
    }

    @Test func aStepCancelledBeforeItStartsSendsNothing() async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off")])
        let step = Step { await rig.run(.on, fan) }
        step.task?.cancel()
        #expect(kind(try await step.value()) == .blocked)
        #expect(socket.calls.isEmpty)
    }

    // MARK: Failures

    @Test func aRefusalLeavesTheConnectionReadyForTheNextStep() async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off"), entity("light.a", "off")])
        let refused = await rig.start(.on, fan)
        socket.emit(.result(3, false))
        #expect(kind(try await refused.value()) == .failed)
        #expect(rig.home.ready && socket.ids("get_states") == [2])
        let next = await rig.start(.on, "light.a")
        socket.emit(change("light.a", "on"))
        socket.emit(.result(4, true))
        #expect(try await next.value() == .done)
    }

    @Test func noAnswerIsUnknownAndNeverRepeated() async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off")])
        let step = await rig.start(.on, fan)
        rig.pass(HomeAssistant.responseTimeout - 1)
        await rig.settle()
        #expect(step.result == nil)
        rig.pass(1)
        #expect(kind(try await step.value()) == .unknown)
        // The states are read again, as after any lost request.
        #expect(socket.ids("get_states") == [2, 4])
        socket.emit(.result(3, true)) // Too late
        socket.emit(.snapshot(4, [entity(fan, "off", at: 110)]))
        rig.pass(1)
        #expect(rig.home.ready && socket.calls.count == 1)

        // A late answer to the old request says nothing about a new one.
        let next = await rig.start(.on, fan)
        socket.emit(change(fan, "on", at: 111))
        socket.emit(.result(3, true))
        await rig.settle()
        #expect(next.result == nil)
        socket.emit(.result(5, true))
        #expect(try await next.value() == .done)
    }

    @Test(arguments: [true, false]) func halfAnAnswerIsUnknown(isAccepted: Bool) async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off")])
        let step = await rig.start(.on, fan)
        socket.emit(isAccepted ? .result(3, true) : change(fan, "on"))
        rig.pass(HomeAssistant.responseTimeout)
        #expect(kind(try await step.value()) == .unknown)
        #expect(socket.calls.count == 1)
    }

    @Test func aRemovedDeviceIsUnknown() async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off")])
        let step = await rig.start(.on, fan)
        socket.emit(.changed(1, fan, nil))
        #expect(kind(try await step.value()) == .unknown)
    }

    @Test func aSnapshotCanConfirmTheState() async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off"), entity("sensor.a", "1")])
        let step = await rig.start(.on, fan)
        // A sensor that was removed and returns makes the client read all states again.
        socket.emit(.changed(1, "sensor.a", nil))
        socket.emit(change("sensor.a", "2"))
        #expect(!rig.home.ready && socket.ids("get_states") == [2, 4])
        socket.emit(.result(3, true))
        await rig.settle()
        #expect(step.result == nil)
        socket.emit(.snapshot(4, [entity(fan, "on", at: 102)]))
        #expect(try await step.value() == .done)
    }

    // MARK: Interruptions

    @Test(arguments: [(MultiPower.on, "fan.desk", false), (.on, "fan.desk", true), (.run, "scene.movie", false)])
    func aLostRequestIsUnknownAndNotReplayed(command: MultiPower, id: String, isAccepted: Bool) async throws {
        let rows = [entity(id, command == .run ? "unknown" : "off")]
        let rig = try PowerRig(), old = try rig.connect(rows)
        let step = await rig.start(command, id)
        if isAccepted { old.emit(.result(3, true)) } // Accepted, but the device never reported the state.
        old.emit(nil)
        #expect(kind(try await step.value()) == .unknown)

        rig.pass(1) // Reconnects on its own.
        let fresh = try rig.login(rows)
        await rig.settle()
        #expect(fresh !== old && fresh.calls.isEmpty && old.calls.count == 1)
    }

    @Test(arguments: 0..<4) func aStepStoppedAroundTheLossStaysBlocked(way: Int) async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off")])
        let step = await rig.start(.on, fan)
        switch way {
        case 0: step.task?.cancel()
        case 1: rig.world.session = .locked
        case 2: rig.world.isValid = false
        default: break
        }
        socket.emit(nil)
        if way == 3 { step.task?.cancel() } // Before the step could return.
        #expect(kind(try await step.value()) == .blocked)
        #expect(socket.calls.count == 1)
    }

    @Test(arguments: 0..<4) func aLostConnectionIsUnknown(way: Int) async throws {
        let rig = try PowerRig(), old = try rig.connect([entity(fan, "off")])
        let step = await rig.start(.on, fan)
        switch way {
        case 0: old.emit(nil)
        case 1: rig.home.disconnect()
        case 2: rig.home.systemWillSleep()
        default: rig.home.connect(try HACredentials(address: "https://second.invalid", token: "synthetic-b"))
        }
        #expect(kind(try await step.value()) == .unknown)

        // The same request ID on a new connection must not be answered by the old one.
        let fresh = try rig.connect([entity(fan, "off")])
        #expect(fresh !== old && fresh.calls.isEmpty)
        let next = await rig.start(.on, fan)
        #expect(fresh.ids("call_service") == [3])
        old.emit(change(fan, "on"))
        old.emit(.result(3, true))
        await rig.settle()
        #expect(next.result == nil && old.calls.count == 1)
        fresh.emit(change(fan, "on"))
        fresh.emit(.result(3, true))
        #expect(try await next.value() == .done)
    }

    @Test func cancellingReleasesTheStepButStillGuardsTheDevice() async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off")])
        let step = await rig.start(.on, fan)
        step.task?.cancel()
        #expect(kind(try await step.value()) == .blocked)
        rig.world.time += 1 // Past the cooldown
        #expect(!rig.press(fan))
        #expect(kind(await rig.run(.on, fan)) == .failed)
        #expect(socket.calls.count == 1)
        socket.emit(.result(3, true))
        socket.emit(change(fan, "on"))
        #expect(rig.press(fan))
        #expect(socket.calls == ["fan.turn_on fan.desk", "fan.turn_off fan.desk"])
    }

    @Test(arguments: [true, false]) func aStepEndsWhenItIsNoLongerPermitted(isLocked: Bool) async throws {
        for answers in [true, false] {
            let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off")])
            let step = await rig.start(.on, fan)
            if isLocked { rig.world.session = .locked } else { rig.world.isValid = false }
            if answers {
                socket.emit(change(fan, "on"))
                socket.emit(.result(3, true))
            } else {
                rig.pass(1) // Does not wait for the deadline.
            }
            #expect(kind(try await step.value()) == .blocked)
            #expect(socket.calls.count == 1)
        }
    }

    @Test func keysAndStepsNeverControlADeviceAtOnce() async throws {
        let rig = try PowerRig(), socket = try rig.connect([entity(fan, "off"), entity("light.a", "off")])
        #expect(rig.press(fan))
        // Even the wanted state proves nothing while it is about to change.
        for command in [MultiPower.on, .off, .toggle] {
            #expect(kind(await rig.run(command, fan)) == .failed)
        }
        #expect(socket.calls == ["fan.turn_on fan.desk"])

        let step = await rig.start(.on, "light.a")
        socket.emit(change("light.a", "on"))
        rig.world.time += 1
        #expect(!rig.press("light.a")) // The server has not answered yet.
        socket.emit(.result(4, true))
        #expect(try await step.value() == .done)
        #expect(rig.press("light.a"))
    }
}
