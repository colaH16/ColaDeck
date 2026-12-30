import Foundation
import Testing
import DeckCore
@testable import ColaDeck

@MainActor private final class FakeSocket: HASocket {
    let url: URL
    var sent: [String] = []
    var cancelled = false
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?
    init(url: URL) { self.url = url }
    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) { sent.append(text) }
    func cancel() { cancelled = true } // Keeps the callback so tests can deliver stale frames.
    func emit(_ frame: HAIncoming?) { callback?(frame) }
    var types: [String] { messages().compactMap { $0["type"] as? String } }
    func messages(_ type: String? = nil) -> [[String: Any]] {
        sent.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .filter { type == nil || $0["type"] as? String == type }
    }
    var calls: [[String: Any]] { messages("call_service") }
}
@MainActor private final class World {
    var sockets: [FakeSocket] = []
    var session: ConsoleSession = .unlocked
    var time: TimeInterval = 1_000
}
@MainActor private final class Rig {
    let world: World
    let home: HomeAssistant
    let credentials: HACredentials
    init() throws {
        let world = World()
        self.world = world
        credentials = try HACredentials(address: "https://home.invalid", token: "synthetic-key-a")
        home = HomeAssistant(makeSocket: { url in
            let socket = FakeSocket(url: url)
            world.sockets.append(socket)
            return socket
        }, console: { world.session }, now: { world.time }, automaticTimer: false)
    }
    func open(_ other: HACredentials? = nil) throws -> FakeSocket {
        home.connect(other ?? credentials)
        return try #require(world.sockets.last)
    }
    func handshake(_ socket: FakeSocket, _ entities: [HAEntity]) {
        socket.emit(.challenge); socket.emit(.authorized)
        socket.emit(.result(1, true)); socket.emit(.snapshot(2, entities))
    }
    func binding(_ id: String = "fan.desk", locked: Bool = false) -> HABinding {
        HABinding(serverID: credentials.id, entityID: id, controlLocked: locked)
    }
    func press(_ binding: HABinding, visible: Bool = true, preset: Int? = nil, as session: ConsoleSession? = nil) -> Bool {
        home.invoke(binding, visible: visible, preset: preset, session: session ?? world.session)
    }
}
private func entity(_ id: String, _ state: String, at seconds: TimeInterval = 100) -> HAEntity {
    HAEntity(id: id, name: "Test", state: state, updated: Date(timeIntervalSince1970: seconds))
}
private func isValid(_ binding: HABinding, visible: Bool = true) -> Bool {
    do { try binding.validate(visible: visible); return true } catch { return false }
}

@Suite("Home Assistant live: AC-006, AC-014, AC-015")
@MainActor struct HALiveTests {
    @Test func authSequenceAndNoControlBeforeSnapshot() throws {
        let rig = try Rig(), socket = try rig.open(), binding = rig.binding()
        #expect(socket.url.host == "home.invalid")
        #expect(socket.sent.isEmpty)
        socket.emit(.challenge)
        let auth = try #require(socket.messages().first)
        #expect(auth["type"] as? String == "auth")
        #expect(auth["access_token"] as? String == "synthetic-key-a")
        socket.emit(.authorized)
        let subscribe = try #require(socket.messages().last)
        #expect(subscribe["type"] as? String == "subscribe_events")
        #expect(subscribe["id"] as? Int == 1)
        #expect(subscribe["event_type"] as? String == "state_changed")
        socket.emit(.result(1, true))
        #expect(socket.messages().last?["id"] as? Int == 2)
        let early = rig.press(binding)
        #expect(!early && !rig.home.ready)
        #expect(socket.types == ["auth", "subscribe_events", "get_states"])
        socket.emit(.snapshot(2, [entity("fan.desk", "off")]))
        #expect(rig.home.ready && rig.home.serverID == rig.credentials.id)
        #expect(socket.calls.isEmpty)
    }
    @Test func deniedAndDroppedSessionsCannotControl() throws {
        let rig = try Rig(), denied = try rig.open()
        denied.emit(.challenge); denied.emit(.denied); denied.emit(.authorized)
        let afterDenial = rig.press(rig.binding())
        #expect(!afterDenial && !rig.home.ready)
        #expect(denied.types == ["auth"])
        let other = try Rig(), socket = try other.open()
        other.handshake(socket, [entity("fan.desk", "off")])
        socket.emit(nil)
        let afterDrop = other.press(other.binding())
        #expect(!afterDrop && !other.home.ready && socket.calls.isEmpty)
    }
    @Test func lockedPermissionLiveSessionAndServerAreChecked() throws {
        let rig = try Rig(), socket = try rig.open()
        rig.handshake(socket, [entity("fan.desk", "off"), entity("binary_sensor.desk", "off")])
        let foreign = HABinding(serverID: UUID(), entityID: "fan.desk", controlLocked: true)
        let mismatch = rig.press(foreign), disallowed = rig.press(rig.binding("binary_sensor.desk"))
        let missing = rig.press(rig.binding("fan.missing"))
        #expect(!mismatch && !disallowed && !missing)
        rig.world.session = .locked
        let locked = rig.press(rig.binding()), stale = rig.press(rig.binding(), as: .unlocked)
        let hidden = rig.press(rig.binding(locked: true), visible: false)
        #expect(!locked && !stale && !hidden)
        rig.world.session = .unknown
        let unknown = rig.press(rig.binding(), as: .unlocked)
        #expect(!unknown && socket.calls.isEmpty)
        rig.world.session = .locked
        let allowed = rig.press(rig.binding(locked: true))
        #expect(allowed && socket.calls.count == 1)
    }
    @Test func acknowledgementDoesNotConfirmOrPermitDuplicate() throws {
        let rig = try Rig(), socket = try rig.open(), binding = rig.binding()
        rig.handshake(socket, [entity("fan.desk", "off")])
        let first = rig.press(binding), duplicate = rig.press(binding)
        #expect(first && !duplicate)
        let call = try #require(socket.calls.first)
        #expect(call["id"] as? Int == 3)
        #expect(call["domain"] as? String == "fan")
        #expect(call["service"] as? String == "turn_on")
        #expect(call["target"] as? [String: String] == ["entity_id": "fan.desk"])
        #expect((call["service_data"] as? [String: Any])?.isEmpty ?? true)
        socket.emit(.result(3, true))
        #expect(rig.home.entities.first?.state == "off")
        socket.emit(.changed(1, "fan.desk", entity("fan.desk", "off", at: 101)))
        let unmatched = rig.press(binding)
        #expect(!unmatched && socket.calls.count == 1)
        socket.emit(.changed(1, "fan.desk", entity("fan.desk", "on", at: 102)))
        let bounce = rig.press(binding)
        #expect(!bounce && socket.calls.count == 1)
        rig.world.time += 1
        let next = rig.press(binding)
        #expect(next && socket.calls.count == 2)
        #expect(socket.calls.last?["service"] as? String == "turn_off")
    }
    @Test func timeoutResnapshotsWithoutReplay() throws {
        let rig = try Rig(), socket = try rig.open()
        rig.handshake(socket, [entity("fan.desk", "off")])
        let sent = rig.press(rig.binding())
        #expect(sent)
        socket.emit(.result(3, true))
        rig.world.time += 9
        rig.home.tick()
        #expect(socket.messages("get_states").count == 2 && socket.calls.count == 1)
        let id = try #require(socket.messages("get_states").last?["id"] as? Int)
        socket.emit(.snapshot(id, [entity("fan.desk", "off", at: 109)]))
        rig.home.tick()
        #expect(rig.home.ready && socket.calls.count == 1)
    }
    @Test func reconnectIgnoresStaleCallbacks() throws {
        let rig = try Rig(), old = try rig.open()
        rig.handshake(old, [entity("fan.desk", "off")])
        let replacement = try HACredentials(address: "https://second.invalid", token: "synthetic-key-b")
        let fresh = try rig.open(replacement)
        let oldCount = old.sent.count
        #expect(old !== fresh && old.cancelled)
        rig.handshake(old, [entity("fan.desk", "on")])
        #expect(!rig.home.ready && fresh.sent.isEmpty)
        rig.handshake(fresh, [entity("fan.desk", "off")])
        old.emit(.changed(1, "fan.desk", entity("fan.desk", "on", at: 200))); old.emit(nil)
        #expect(rig.home.ready && rig.home.serverID == replacement.id)
        #expect(rig.home.entities.first?.state == "off" && old.sent.count == oldCount)
        let wrongServer = rig.press(rig.binding())
        #expect(!wrongServer && fresh.calls.isEmpty)
    }
    @Test func retryReportsNewGenerationBeforeLogin() throws {
        let rig = try Rig(), old = try rig.open()
        rig.handshake(old, [entity("fan.desk", "off")])
        old.emit(nil)
        let waiting = rig.home.generation
        var heard: [UInt64] = []
        rig.home.onDisplayChange = { [weak home = rig.home] in
            if let home { heard.append(home.generation) }
        }
        rig.world.time += 1
        rig.home.tick()
        let fresh = try #require(rig.world.sockets.last)
        #expect(fresh !== old && fresh.sent.isEmpty && !rig.home.ready)
        #expect(rig.home.generation != waiting)
        #expect(heard == [rig.home.generation])
    }
    @Test func presetRequiresOwnPermissionAndTargetsExactly() throws {
        let rig = try Rig(), socket = try rig.open()
        rig.handshake(socket, [entity("climate.room", "off"), entity("scene.movie", "unknown")])
        var binding = rig.binding("climate.room", locked: true)
        binding.presets[0] = HAPreset(entityID: "scene.movie", title: "Movie", visible: true)
        rig.world.session = .locked
        let blocked = rig.press(binding, preset: 0), empty = rig.press(binding, preset: 1)
        #expect(!blocked && !empty && socket.calls.isEmpty)
        binding.presets[0]?.controlLocked = true
        let allowed = rig.press(binding, preset: 0)
        let call = try #require(socket.calls.first)
        #expect(allowed && call["domain"] as? String == "scene" && call["service"] as? String == "turn_on")
        #expect(call["target"] as? [String: String] == ["entity_id": "scene.movie"])
    }
    @Test func bindingValidationIsStrict() throws {
        let rig = try Rig(), long = "fan." + String(repeating: "a", count: 251)
        #expect(rig.binding().presets.count == 6 && isValid(rig.binding(long)))
        for id in ["", "all", "fan.*", "fan.", "fan.Desk", "fan.dësk", "fan.a.b", "fan.a\n", "bad/id", long + "a"] {
            #expect(!isValid(rig.binding(id)), "Accepted \(id)")
        }
        #expect(!isValid(rig.binding(locked: true), visible: false))
        for (main, id, title, valid) in [("climate.a", "script.a", "1234567890123456", true), ("climate.a", "scene.a", " ", false),
            ("climate.a", "scene.a", "12345678901234567", false), ("climate.a", "fan.a", "Fan", false), ("fan.a", "scene.a", "Scene", false)] {
            var binding = rig.binding(main)
            binding.presets[0] = HAPreset(entityID: id, title: title)
            #expect(isValid(binding) == valid, "\(main), \(id), \(title)")
        }
        var short = rig.binding()
        short.presets.removeLast()
        #expect(!isValid(short))
    }
    @Test func invocationsAreExplicitAndConfirmOnlyMatchingState() throws {
        for state in ["cool", "heat", "heat_cool", "auto", "dry", "fan_only"] {
            #expect(HAInvocation(entity: entity("climate.a", state))?.service == "turn_off")
        }
        let on = try #require(HAInvocation(entity: entity("climate.a", "off")))
        #expect(on.service == "turn_on" && on.expectedOn == true && on.confirmed(by: entity("climate.a", "cool")))
        #expect(!on.confirmed(by: entity("climate.b", "cool")) && !on.confirmed(by: entity("climate.a", "unavailable")))
        for (id, state) in [("fan.a", "unknown"), ("climate.a", "unavailable"), ("scene.a", "unavailable"), ("script.a", "on")] {
            #expect(HAInvocation(entity: entity(id, state)) == nil)
        }
        for (id, state) in [("scene.a", "unknown"), ("script.a", "off")] {
            let request = try #require(HAInvocation(entity: entity(id, state)))
            #expect(request.service == "turn_on" && request.expectedOn == nil && !request.confirmed(by: entity(id, "on")))
        }
    }
}

// AC-006, AC-014, AC-015: transport safety and concurrent requests.
extension HALiveTests {
    @Test func endpointUpgradeIsExactAndSecretStaysOutOfDescriptions() throws {
        let credentials = try HACredentials(address: "https://home.invalid:8123/", token: "synthetic-secret")
        let endpoint = credentials.endpoint
        #expect(endpoint.absoluteString == "wss://home.invalid:8123/api/websocket")
        #expect(LiveSocket.matches(endpoint, endpoint: endpoint))
        #expect(LiveSocket.matches(URL(string: "https://home.invalid:8123/api/websocket"), endpoint: endpoint))
        for bad in ["https://other.invalid:8123/api/websocket", "http://home.invalid:8123/api/websocket",
                    "https://home.invalid/api/websocket", "https://home.invalid:8123/elsewhere"] {
            #expect(!LiveSocket.matches(URL(string: bad), endpoint: endpoint))
        }
        for bad in ["http://home.invalid", "https://user@home.invalid", "https://home.invalid?a",
                    "https://home.invalid/#x", "https://home.invalid:65536", "https://home.invalid/sub"] {
            #expect(throws: HASecretsError.self) { try HACredentials(address: bad, token: "synthetic") }
        }
        #expect(!String(reflecting: credentials).contains(credentials.token))
        let saved = try JSONDecoder().decode(HACredentials.self, from: JSONEncoder().encode(credentials))
        #expect(saved.id == credentials.id && saved.endpoint == endpoint)
    }

    @Test func failedRequestDoesNotClearOtherPendingDevice() throws {
        let rig = try Rig()
        let socket = try rig.open()
        let rows = [entity("fan.desk", "off"), entity("climate.room", "cool")]
        rig.handshake(socket, rows)
        #expect(rig.press(rig.binding()))
        #expect(rig.press(rig.binding("climate.room")))
        rig.world.time += 1
        socket.emit(.result(3, false))
        socket.emit(.snapshot(5, rows))
        #expect(rig.home.ready)
        #expect(!rig.press(rig.binding("climate.room")))
        #expect(socket.calls.count == 2)
    }

    @Test func lockedWakeRestoresFromMemoryAfterFreshSnapshot() throws {
        let rig = try Rig()
        let original = try rig.open()
        let rows = [entity("fan.desk", "off")]
        rig.handshake(original, rows)
        rig.world.session = .locked
        rig.home.systemWillSleep()
        rig.home.systemDidWake()
        let fresh = try #require(rig.world.sockets.last)
        #expect(original.cancelled && fresh !== original)
        #expect(!rig.press(rig.binding(locked: true)))
        rig.handshake(fresh, rows)
        #expect(fresh.calls.isEmpty)
        #expect(rig.press(rig.binding(locked: true)))
    }
}

// AC-006, AC-015, AC-017: opt-in is specific to a numeric RFC 1918 endpoint.
extension HALiveTests {
    @Test func localRequiresExplicitPermissionAndCanonicalAddress() throws {
        for host in ["10.0.0.1", "10.255.255.254", "172.16.0.1", "172.31.255.254", "192.168.1.20"] {
            let address = "http://\(host):8123/"
            #expect(HACredentials.canAllowLocalHTTP(address))
            #expect(throws: HASecretsError.self) { try HACredentials(address: address, token: "mock") }
            let local = try HACredentials(address: address, token: "mock", allowLocalHTTP: true)
            #expect(local.isLocalHTTP)
            #expect(local.endpoint.absoluteString == "ws://\(host):8123/api/websocket")
            #expect(LiveSocket.matches(URL(string: address + "api/websocket"), endpoint: local.endpoint))
            #expect(!LiveSocket.matches(URL(string: "http://10.1.2.3:8123/api/websocket"), endpoint: local.endpoint))
            let saved = try JSONEncoder().encode(local)
            let restored = try JSONDecoder().decode(HACredentials.self, from: saved)
            #expect(restored.id == local.id && restored.isLocalHTTP)
            #expect(restored.endpoint == local.endpoint)
        }
        for host in ["172.15.255.255", "172.32.0.1", "192.169.1.1", "127.0.0.1", "169.254.1.1",
                     "100.64.0.1", "8.8.8.8", "10.0.0.256", "10.0.0.01", "010.0.1.1", "10.1",
                     "0x0a000001", "167772161", "home.local", "10.1.2.3.example.com", "[::ffff:10.1.2.3]",
                     "10.1.2.3@host", "10.1.2.3:0", "10.1.2.3:65536", "10.1.2.3#foo", "10.1.2.3/x"] {
            let address = "http://" + host
            #expect(!HACredentials.canAllowLocalHTTP(address))
            #expect(throws: HASecretsError.self) {
                try HACredentials(address: address, token: "mock", allowLocalHTTP: true)
            }
        }
    }

    @Test func legacyKeychainOnlyRestoresSecureEndpoint() throws {
        func legacy(_ endpoint: String) throws -> HACredentials {
            let data = try JSONSerialization.data(withJSONObject: [
                "endpoint": endpoint, "id": UUID().uuidString, "token": "mock"
            ])
            return try JSONDecoder().decode(HACredentials.self, from: data)
        }
        for address in ["ws://example.org/api/websocket", "ws://8.8.8.8/api/websocket",
                        "wss://home.invalid/api/websocket", "ws://10.0.0.9/api/websocket?query"] {
            let data = try JSONSerialization.data(withJSONObject: [
                "endpoint": address, "id": UUID().uuidString, "token": "mock", "allowLocalHTTP": true
            ])
            #expect(throws: HASecretsError.self) { try JSONDecoder().decode(HACredentials.self, from: data) }
        }
        let secure = try legacy("wss://home.invalid/api/websocket")
        #expect(!secure.isLocalHTTP)
        #expect(throws: HASecretsError.self) { try legacy("ws://10.0.0.9/api/websocket") }
        #expect(!LiveSocket.matches(URL(string: "http://home.invalid/api/websocket"), endpoint: secure.endpoint))
    }
}

// AC-002, AC-006, AC-015: a domain shown in the picker need not be executable.
extension HALiveTests {
    @Test func catalogAndPowerTarget() throws {
        let rig = try Rig(), socket = try rig.open()
        let power = ["switch.fan", "light.room"]
        let readOnly = ["lock.door", "binary_sensor.door", "scene.morning", "script.hello",
                        "camera.front", "sensor.temperature", "climate.all", "switch.all", "switch.bad__name"]
        rig.handshake(socket, (power + readOnly).map { entity($0, "off") })
        #expect(rig.home.entities.map(\.id) == (power + readOnly).sorted())
        for id in readOnly {
            let binding = rig.binding(id)
            try binding.validate(visible: true)
            #expect(!binding.canTogglePower)
            #expect(!rig.press(binding))
            #expect(!rig.press(rig.binding(id, locked: true), as: .locked))
            #expect(rig.home.label(id, server: rig.credentials.id) == "꺼짐")
        }
        #expect(socket.calls.isEmpty)
        rig.world.session = .locked
        for id in power {
            let binding = rig.binding(id, locked: true)
            #expect(!rig.press(rig.binding(id)))
            #expect(!rig.press(binding, visible: false))
            #expect(rig.press(binding))
            #expect(!rig.press(binding))
            let last = try #require(socket.calls.last)
            #expect(last["domain"] as? String == String(id.prefix { $0 != "." }))
            #expect(last["service"] as? String == "turn_on")
            #expect(last["target"] as? [String: String] == ["entity_id":id])
            socket.emit(.changed(1, id, entity(id, "on", at: 101)))
            #expect(rig.home.label(id, server: rig.credentials.id) == "켜짐")
            socket.emit(.changed(1, id, entity(id, "unavailable", at: 102)))
            rig.world.time += 1
            #expect(!rig.press(binding))
        }
        #expect(socket.calls.count == 2)
    }

    @Test func largeCatalogSearchAndLiveValues() throws {
        let rig = try Rig(), socket = try rig.open()
        var rows = (0..<5000).map { entity("sensor.value_\($0)", "12") }
        rows += ["switch.office", "switch.kitchen"].map { HAEntity(id: $0, name: "선풍기", state: "off") }
        rig.handshake(socket, rows)
        #expect(rig.home.entities.count == 5002)
        #expect(rig.home.entities.filter { $0.matches("선풍기".decomposedStringWithCanonicalMapping) }.count == 2)
        #expect(rig.home.entities.filter { $0.matches("  SWITCH.Office ") }.map(\.id) == ["switch.office"])
        let id = "sensor.value_3000", revision = rig.home.catalogRevision
        socket.emit(.changed(1, id, entity(id, "34", at: 200)))
        #expect(rig.home.label(id, server: rig.credentials.id) == "34")
        #expect(rig.home.catalogRevision == revision)
        socket.emit(.changed(1, id, HAEntity(id: id, name: "새 이름", state: "35",
                    updated: Date(timeIntervalSince1970: 201), unit: "°C")))
        #expect(rig.home.catalogRevision != revision)
        #expect(rig.home.entity(id)?.displayState == "35 °C")
        socket.emit(.changed(1, id, nil))
        #expect(rig.home.entity(id) == nil)
        #expect(rig.home.entities.count == 5001)
        #expect(socket.calls.isEmpty)
    }
}

extension HALiveTests {
    @Test func backupMappingRequiresReadyConnectionAndExpiresOnReconnect() throws {
        let rig = try Rig()
        let first = try rig.open()
        #expect(rig.home.restoreDestination == nil)
        rig.handshake(first, [entity("fan.desk", "off")])
        let a = try #require(rig.home.restoreDestination)
        #expect(a.address == "https://home.invalid")
        #expect(a.id == rig.credentials.id)
        rig.home.disconnect()
        #expect(rig.home.restoreDestination == nil)
        let second = try rig.open()
        rig.handshake(second, [entity("fan.desk", "off")])
        let b = try #require(rig.home.restoreDestination)
        #expect(b.id == a.id && b.generation != a.generation)
        #expect(first.calls.isEmpty && second.calls.isEmpty)
    }
}
