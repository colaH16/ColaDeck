import Foundation
import Testing
import DeckCore
@testable import ColaDeck

/// Never opens a connection; tests deliver the frames.
@MainActor private final class SilentSocket: HASocket {
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?
    private(set) var sent: [String] = []

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) { sent.append(text) }
    func cancel() {}
    func emit(_ frame: HAIncoming?) { callback?(frame) }
}

@MainActor private final class SocketBox {
    var last: SilentSocket?
}

/// A Home Assistant connection that exists only in memory.
@MainActor private final class FakeHome {
    let home: HomeAssistant
    let credentials: HACredentials
    private let box: SocketBox

    init() throws {
        let box = SocketBox()
        self.box = box
        credentials = try HACredentials(address: "https://home.invalid", token: "synthetic-key-a")
        home = HomeAssistant(makeSocket: { _ in
            let socket = SilentSocket()
            box.last = socket
            return socket
        }, console: { .unlocked }, now: { 1_000 }, automaticTimer: false)
    }

    var socket: SilentSocket? { box.last }

    func connect(_ entities: [HAEntity], with other: HACredentials? = nil) throws {
        home.connect(other ?? credentials)
        let socket = try #require(box.last)
        socket.emit(.challenge)
        socket.emit(.authorized)
        socket.emit(.result(1, true))
        socket.emit(.snapshot(2, entities))
        #expect(home.ready)
    }
}

private func entity(
    _ id: String, _ name: String, _ state: String, unit: String? = nil, deviceClass: String? = nil
) -> HAEntity {
    HAEntity(id: id, name: name, state: state, updated: Date(timeIntervalSince1970: 100), unit: unit,
             deviceClass: deviceClass)
}

private let catalog = [
    entity("sensor.room_temperature", "거실 온도", "21.5", unit: "°C"),
    entity("sensor.room_humidity", "거실 습도", "48", unit: "%", deviceClass: "humidity"),
    entity("sensor.remote_battery", "리모컨 배터리", "80", unit: "%", deviceClass: "battery"),
    entity("sensor.filter_hours", "필터 사용", "1200", unit: "h"),
    entity("binary_sensor.filter_replace", "필터 교체", "off")
]

@MainActor
struct DisplayEditorTests {
    private let server = UUID()

    /// Only with `allowingExposure` may a save open a page to the lock screen.
    private func usingStore(allowingExposure: Bool = false,
                            _ check: (EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store, confirmPageExposure: { _ in allowingExposure }), store)
    }

    private func sensor(_ id: String = "sensor.room_temperature", on server: UUID? = nil) -> KeyDisplay {
        KeyDisplay(kind: .sensor, serverID: server ?? self.server, entityID: id)
    }

    /// Opens a new, empty folder for the climate `climate.a` of `server`.
    private func openClimateFolder(_ model: EditorModel, server: UUID? = nil) throws -> UUID {
        let climate = HABinding(serverID: server ?? self.server, entityID: "climate.a")
        let folder = try #require(model.createFolder(name: "에어컨", climate: climate))
        model.navigate(to: folder)
        #expect(model.page == folder)
        return folder
    }

    private func sources(_ model: EditorModel, _ fake: FakeHome, _ term: String = "") -> [String] {
        model.displaySources(fake.home, matching: term).map(\.entityID)
    }

    // MARK: Static or dynamic

    @Test func displayIsStoredWithoutChangingTheKey() throws {
        #expect(TileDraft.blank.display == nil)
        try usingStore { model, store in
            model.select(3)
            var draft = TileDraft(title: "조명", symbol: "bolt.fill", colorIndex: 4)
            draft.visible = true
            draft.action = .ha(HABinding(serverID: server, entityID: "light.a", controlLocked: true))
            draft.longAction = .nextPage
            model.draft = draft
            model.saveDraft()
            let before = try #require(model.selectedEntry)
            #expect(before.display == nil)

            model.draft.display = sensor()
            model.saveDraft()
            var expected = before
            expected.display = sensor()
            #expect(model.selectedEntry == expected)
            #expect(try store.load().slots(model.page)[3] == expected)
            #expect(EditorModel(store: store).slots[3].flatMap { TileDraft(entry: $0).display } == sensor())

            model.chooseStaticIcon()
            #expect(model.draft.display == nil && model.isDirty)
            model.chooseSensorDisplay(server: nil) // The saved sensor comes back, even offline.
            #expect(model.draft.display == sensor() && !model.isDirty)

            model.chooseStaticIcon()
            model.saveDraft()
            #expect(try store.load().slots(model.page)[3] == before)
        }
    }

    @Test func unfinishedChoiceCannotBeSavedAndCanBeUndone() throws {
        try usingStore { model, _ in
            model.draft.title = "센서"
            model.saveDraft()
            let before = model.layout
            model.chooseSensorDisplay(server: nil)
            #expect(model.draft.display == nil)
            model.chooseSensorDisplay(server: server)
            #expect(model.draft.display == sensor("") && model.isDirty && !model.canSave)
            model.setDisplayShownWhileLocked(true)
            #expect(model.draft.display?.showLocked == false)
            model.saveDraft()
            #expect(model.layout == before)
            model.chooseStaticIcon()
            #expect(!model.isDirty)
        }
    }

    @Test func sensorFitsEveryKindOfKey() throws {
        try usingStore { model, store in
            let root = model.page
            let kinds: [(Int, KeyKind)] = [(1, .folder), (2, .previous), (3, .next)]
            for (index, kind) in kinds {
                model.select(index)
                model.chooseKind(kind)
                model.draft.display = sensor()
                model.saveDraft()
                #expect(model.selectedEntry?.kind == kind && model.selectedEntry?.display == sensor())
            }
            let folder = try openClimateFolder(model)
            model.select(0)
            model.draft.display = sensor()
            model.saveDraft()
            #expect(model.selectedEntry?.kind == .back && model.selectedEntry?.display == sensor())
            model.select(1)
            let preset = ClimatePreset(serverID: server, climateID: "climate.a",
                                       item: HAPreset(entityID: "scene.cool", title: "냉방"))
            model.draft.preset = preset
            model.draft.display = sensor()
            model.saveDraft()
            #expect(model.selectedEntry?.action == .preset(preset) && model.selectedEntry?.display == sensor())

            let saved = try store.load()
            #expect(saved == model.layout)
            #expect(saved.slots(root).compactMap { $0?.display }.count == 3)
            #expect(saved.slots(folder).compactMap { $0?.display }.count == 2)
        }
    }

    // MARK: Lock permission

    @Test func lockPermissionBelongsToOneSource() throws {
        try usingStore { model, _ in
            model.draft.title = "온도"
            model.draft.visible = true
            var allowed = sensor()
            allowed.showLocked = true
            model.draft.display = allowed // A new source never arrives with permission.
            #expect(model.draft.display == sensor())
            model.setDisplayShownWhileLocked(true)
            #expect(model.draft.display == allowed)
            model.saveDraft()
            #expect(model.selectedEntry?.display == allowed)

            var otherServer = sensor(on: UUID())
            otherServer.showLocked = true
            var otherSensor = sensor("sensor.other")
            otherSensor.showLocked = true
            for changed in [otherServer, otherSensor] {
                model.draft.display = changed
                #expect(model.draft.display?.hasSameSource(as: changed) == true)
                #expect(model.draft.display?.showLocked == false)
                // Going back does not restore it either.
                model.draft.display = allowed
                #expect(model.draft.display == sensor())
                model.revertDraft()
                #expect(model.draft.display == allowed)
            }

            model.draft.title = "거실"
            #expect(model.draft.display == allowed)
            model.draft.visible = false
            model.draft.visible = true
            #expect(model.draft.display == sensor())
            model.revertDraft()
            model.chooseKind(.next)
            #expect(model.draft.display == sensor())
        }
    }

    @Test func hiddenKeyCannotShowItsValueWhileLocked() throws {
        try usingStore { model, _ in
            model.draft.title = "온도"
            model.draft.display = sensor()
            model.setDisplayShownWhileLocked(true)
            #expect(model.draft.display?.showLocked == false && !model.draft.visible)
        }
    }

    // MARK: Climate readouts

    @Test func climateValuesFitEveryKindOfKey() throws {
        try usingStore { model, store in
            model.chooseClimateReadout(.temperature) // Neither a server nor a climate folder is known.
            #expect(!model.isDirty)

            let root = model.page
            let temperature = KeyDisplay(kind: .temperature, serverID: server, entityID: "sensor.room_temperature")
            for (index, kind) in [(1, .folder), (2, .previous), (3, .next)] as [(Int, KeyKind)] {
                model.select(index)
                model.chooseKind(kind)
                let title = model.draft.title, symbol = model.draft.symbol
                model.chooseClimateReadout(.temperature, server: server)
                model.draft.display?.entityID = "sensor.room_temperature"
                model.saveDraft()
                #expect(model.selectedEntry?.kind == kind && model.selectedEntry?.display == temperature)
                #expect(model.draft.title == title && model.draft.symbol == symbol)
            }

            let folder = try openClimateFolder(model)
            model.chooseClimateReadout(.temperature) // Back, on the server of its folder
            model.draft.display?.entityID = "sensor.room_temperature"
            model.saveDraft()
            #expect(model.selectedEntry?.kind == .back && model.selectedEntry?.display == temperature)

            model.select(1)
            let preset = ClimatePreset(serverID: server, climateID: "climate.a",
                                       item: HAPreset(entityID: "scene.cool", title: "냉방"))
            model.draft.preset = preset
            model.saveDraft()
            model.chooseClimateReadout(.temperature)
            model.draft.display?.entityID = "sensor.room_temperature"
            model.saveDraft()
            #expect(model.selectedEntry?.action == .preset(preset) && model.selectedEntry?.display == temperature)

            let saved = try store.load()
            #expect(saved == model.layout)
            #expect(saved.slots(root).compactMap { $0?.display }.count == 3)
            #expect(saved.slots(folder).compactMap { $0?.display }.count == 2)
        }
    }

    @Test func changingTheDisplayKeepsEverythingElse() throws {
        try usingStore { model, store in
            var draft = TileDraft(title: "조명", symbol: "bolt.fill", colorIndex: 4)
            draft.visible = true
            draft.action = .ha(HABinding(serverID: server, entityID: "light.a", controlLocked: true))
            draft.longAction = .nextPage
            draft.cancelOverride = false
            model.draft = draft
            model.saveDraft()
            let before = try #require(model.selectedEntry)
            #expect(TileDraft(entry: before) == draft)

            for kind in DisplayKind.allCases {
                model.chooseClimateReadout(kind, server: server)
                #expect(model.draft.display == KeyDisplay(kind: kind, serverID: server, entityID: "") && !model.canSave)
                var rest = model.draft
                rest.display = nil
                #expect(rest == draft, "\(kind)")
            }
            model.chooseStaticIcon()
            #expect(!model.isDirty)

            model.chooseClimateReadout(.humidity, server: server)
            model.draft.display?.entityID = "sensor.room_humidity"
            model.saveDraft()
            var expected = before
            expected.display = KeyDisplay(kind: .humidity, serverID: server, entityID: "sensor.room_humidity")
            #expect(try store.load().slots(model.page)[0] == expected)

            model.chooseStaticIcon()
            model.saveDraft()
            #expect(try store.load().slots(model.page)[0] == before)
        }
    }

    @Test func formerReadoutAcceptsActionsWithoutChangingItsDisplay() throws {
        try usingStore { model, store in
            let folder = try openClimateFolder(model)
            model.select(4)
            model.chooseClimateReadout(.temperature)
            model.draft.display?.entityID = "sensor.room_temperature"
            model.draft.visible = true
            model.setDisplayShownWhileLocked(true)
            model.saveDraft()
            let display = KeyDisplay(kind: .temperature, serverID: server,
                                     entityID: "sensor.room_temperature", showLocked: true)
            let readout = try #require(try store.load().slots(folder)[4])
            // Nothing is bound because of what the key shows.
            #expect(readout.kind == .regular && readout.action == nil && readout.longAction == nil)
            #expect(readout.display == display)

            let light = KeyAction.ha(HABinding(serverID: server, entityID: "light.a"))
            let actions: [KeyAction] = [light, .discord(DiscordBinding(.talk)), .obs(.record), .nextPage]
            for action in actions {
                model.draft.bind(action, longPress: false)
                #expect(model.draft.action == action && model.draft.display == display)
            }
            model.draft.bind(light, longPress: false)
            model.draft.bind(.previousPage, longPress: true)
            model.saveDraft()
            var expected = readout
            expected.action = light // Showing the value while locked does not permit control.
            expected.longAction = .previousPage
            #expect(try store.load().slots(folder)[4] == expected)

            model.draft.bind(nil, longPress: false)
            model.draft.bind(nil, longPress: true)
            model.saveDraft()
            #expect(try store.load().slots(folder)[4] == readout)
        }
    }

    @Test func lockPermissionEndsWithTheKindItWasGivenFor() throws {
        try usingStore(allowingExposure: true) { model, _ in
            model.chooseClimateReadout(.temperature, server: server)
            model.draft.display?.entityID = "sensor.room_temperature"
            model.draft.visible = true
            model.setDisplayShownWhileLocked(true)
            model.saveDraft()
            let saved = try #require(model.selectedEntry?.display)
            #expect(saved.showLocked)
            var withoutPermission = saved
            withoutPermission.showLocked = false

            model.chooseClimateReadout(.humidity, server: server)
            #expect(model.draft.display?.showLocked == false && model.draft.visible)
            model.chooseClimateReadout(.temperature, server: server)
            #expect(model.draft.display == withoutPermission) // The saved source, but not its permission.
            model.chooseStaticIcon()
            model.chooseSensorDisplay(server: server)
            #expect(model.draft.display == withoutPermission && model.draft.visible)
            model.revertDraft()
            #expect(model.draft.display == saved)

            // The permission alone shows nothing while the page is off.
            model.activeProfile = .locked
            #expect(model.selectedEntry == nil && model.draft.display == nil)
            model.activeProfile = .normal
            #expect(model.setPageLocked(model.page, enabled: true))

            model.activeProfile = .locked
            model.chooseClimateReadout(.humidity, server: server)
            model.chooseStaticIcon()
            #expect(model.draft.display == saved && !model.isDirty)
        }
    }

    @Test func onlyANewReadoutIsNamedAutomatically() throws {
        try usingStore { model, _ in
            _ = try openClimateFolder(model)
            model.select(5)
            model.chooseClimateReadout(.temperature)
            #expect(model.draft.title == "온도" && model.draft.symbol == DisplayKind.temperature.readoutSymbol)
            #expect(!model.canSave && !model.draft.visible)
            model.chooseClimateReadout(.humidity)
            #expect(model.draft.title == "습도" && model.draft.symbol == DisplayKind.humidity.readoutSymbol)
            model.draft.display?.entityID = "sensor.room_humidity"
            model.saveDraft()
            #expect(!model.isDirty)

            model.chooseClimateReadout(.filterHours)
            #expect(model.draft.title == "습도" && model.draft.symbol == DisplayKind.humidity.readoutSymbol)
            #expect(model.draft.display == KeyDisplay(kind: .filterHours, serverID: server, entityID: ""))

            model.select(6)
            model.draft.title = "내 이름"
            model.draft.symbol = "heart.fill"
            model.chooseClimateReadout(.temperature)
            #expect(model.draft.title == "내 이름" && model.draft.symbol == "heart.fill")
        }
    }

    @Test func alertNeedsASignalOrAnExplicitLimit() throws {
        try usingStore { model, _ in
            _ = try openClimateFolder(model)
            model.select(7)
            model.chooseClimateReadout(.filterAlert)
            #expect(model.draft.display?.thresholdHours == nil)
            model.setAlertHours(500) // Has no meaning for a signal.
            #expect(model.draft.display?.thresholdHours == nil)
            model.draft.display?.entityID = "binary_sensor.filter_replace"
            #expect(model.canSave)

            model.setAlertUsesHours(true)
            #expect(model.draft.display?.entityID == "")
            model.draft.display?.entityID = "sensor.filter_hours"
            #expect(!model.canSave) // There is no default limit.
            model.setAlertHours(2_000)
            #expect(model.canSave)
            model.draft.visible = true
            model.setDisplayShownWhileLocked(true)
            #expect(model.draft.display?.showLocked == true)
            model.setAlertHours(2_500)
            #expect(model.draft.display?.showLocked == false)
            model.saveDraft()
            #expect(model.selectedEntry?.display == KeyDisplay(
                kind: .filterAlert, serverID: server, entityID: "sensor.filter_hours", thresholdHours: 2_500))
        }
    }

    @Test(arguments: [("2000", 2_000), (" 1 ", 1), ("99999", 99_999), ("", 0), ("0", 0), ("-5", 0), ("1.5", 0),
                      ("100000", 0), ("많이", 0)])
    func alertHoursAreWholeAndBounded(text: String, hours: Int) {
        #expect(KeyDisplay.alertHours(from: text) == hours)
    }

    // MARK: Choosing a source

    @Test func searchFindsSourcesByNameAndID() throws {
        let fake = try FakeHome()
        try fake.connect(catalog)
        try usingStore { model, _ in
            model.chooseSensorDisplay(server: fake.home.serverID)
            #expect(sources(model, fake, "습도") == ["sensor.room_humidity"])
            #expect(sources(model, fake, "ROOM_temp") == ["sensor.room_temperature"])
            #expect(sources(model, fake, "없는 이름").isEmpty)
            #expect(model.displaySources(fake.home, matching: "").allSatisfy { $0.attribute == nil && !$0.showLocked })

            fake.socket?.emit(nil)
            #expect(!fake.home.ready && sources(model, fake).isEmpty)
        }
    }

    @Test func readoutsOfferOnlyFittingSources() throws {
        let fake = try FakeHome()
        try fake.connect(catalog)
        try usingStore { model, _ in
            _ = try openClimateFolder(model, server: fake.credentials.id)
            model.select(1)
            model.chooseClimateReadout(.temperature)
            #expect(sources(model, fake) == ["sensor.room_temperature"])
            model.chooseClimateReadout(.humidity)
            #expect(sources(model, fake) == ["sensor.room_humidity"])
            model.chooseClimateReadout(.filterHours)
            #expect(sources(model, fake) == ["sensor.filter_hours"])
            model.chooseClimateReadout(.filterAlert)
            #expect(sources(model, fake) == ["binary_sensor.filter_replace"])
            model.setAlertUsesHours(true)
            #expect(sources(model, fake) == ["sensor.filter_hours"])

            // The sensor can be chosen before the limit, which stays missing.
            let scope = try #require(model.displayScope(fake.home))
            #expect(!model.chooseDisplaySource("sensor.room_humidity", scope: scope, home: fake.home))
            #expect(model.chooseDisplaySource("sensor.filter_hours", scope: scope, home: fake.home))
            #expect(model.draft.display?.thresholdHours == 0 && !model.canSave)
        }
    }

    @Test func climatesOfferTheirMeasuredValuesOnAnyPage() throws {
        func climate(_ id: String, temperature: Double?, humidity: Double?) -> HAEntity {
            HAEntity(id: id, name: "에어컨", state: "cool", updated: Date(timeIntervalSince1970: 100),
                     currentTemperature: temperature, currentHumidity: humidity, temperatureUnit: "°C")
        }
        let fake = try FakeHome()
        try fake.connect(catalog + [climate("climate.a", temperature: 24, humidity: 55),
                                    climate("climate.dry", temperature: 22, humidity: nil)])
        let home = fake.home, id = fake.credentials.id
        try usingStore { model, _ in
            model.chooseSensorDisplay(server: home.serverID)
            #expect(!sources(model, fake).contains("climate.a"))
            model.chooseClimateReadout(.temperature, server: home.serverID)
            #expect(Set(sources(model, fake)) == ["sensor.room_temperature", "climate.a", "climate.dry"])
            var scope = try #require(model.displayScope(home))
            #expect(model.chooseDisplaySource("climate.a", scope: scope, home: home))
            #expect(model.draft.display == KeyDisplay(kind: .temperature, serverID: id, entityID: "climate.a",
                                                      attribute: "current_temperature"))

            model.chooseClimateReadout(.humidity, server: home.serverID)
            #expect(model.draft.display?.attribute == nil)
            #expect(Set(sources(model, fake)) == ["sensor.room_humidity", "climate.a"])
            // A choice made for the previous kind is dropped.
            #expect(!model.chooseDisplaySource("climate.a", scope: scope, home: home))
            scope = try #require(model.displayScope(home))
            #expect(!model.chooseDisplaySource("climate.dry", scope: scope, home: home))
            #expect(model.chooseDisplaySource("climate.a", scope: scope, home: home))
            model.saveDraft()
            #expect(model.selectedEntry?.display == KeyDisplay(kind: .humidity, serverID: id, entityID: "climate.a",
                                                               attribute: "current_humidity"))
            #expect(model.selectedEntry?.action == nil) // Reading a climate does not control it.
        }
    }

    @Test func alertModesOfferDifferentSources() throws {
        let fake = try FakeHome()
        try fake.connect(catalog)
        try usingStore { model, _ in
            _ = try openClimateFolder(model, server: fake.credentials.id)
            model.select(1)
            model.chooseClimateReadout(.filterAlert)
            var scope = try #require(model.displayScope(fake.home))
            #expect(!model.chooseDisplaySource("sensor.filter_hours", scope: scope, home: fake.home))
            #expect(model.draft.display?.entityID == "")
            #expect(model.chooseDisplaySource("binary_sensor.filter_replace", scope: scope, home: fake.home))
            #expect(model.draft.display?.thresholdHours == nil && model.canSave)

            model.setAlertUsesHours(true)
            scope = try #require(model.displayScope(fake.home))
            #expect(!model.chooseDisplaySource("binary_sensor.filter_replace", scope: scope, home: fake.home))
            #expect(model.draft.display?.entityID == "" && model.draft.display?.thresholdHours == 0)
        }
    }

    /// An hours sensor without a limit is valid when stored, even though it is no longer offered.
    @Test func storedAlertWithoutALimitIsKept() throws {
        let fake = try FakeHome()
        try fake.connect(catalog)
        try usingStore { model, _ in
            _ = try openClimateFolder(model, server: fake.credentials.id)
            model.select(1)
            model.chooseClimateReadout(.filterAlert)
            model.draft.display?.entityID = "sensor.filter_hours"
            model.draft.visible = true
            model.setDisplayShownWhileLocked(true)
            model.saveDraft()
            let saved = KeyDisplay(kind: .filterAlert, serverID: fake.credentials.id,
                                   entityID: "sensor.filter_hours", showLocked: true)
            #expect(model.selectedEntry?.display == saved)

            #expect(sources(model, fake) == ["binary_sensor.filter_replace"])
            let scope = try #require(model.displayScope(fake.home))
            #expect(!model.chooseDisplaySource("sensor.filter_hours", scope: scope, home: fake.home))
            #expect(model.draft.display == saved && !model.isDirty)

            model.setAlertUsesHours(true)
            #expect(model.draft.display?.entityID == "" && model.draft.display?.showLocked == false)
            model.revertDraft()
            #expect(model.draft.display == saved)
        }
    }

    @Test func searchingNeverChangesTheChosenSource() throws {
        let fake = try FakeHome()
        try fake.connect(catalog)
        let id = "sensor.room_temperature"
        try usingStore { model, _ in
            model.draft.title = "온도"
            model.draft.visible = true
            model.chooseSensorDisplay(server: fake.home.serverID)
            let empty = try #require(model.displayScope(fake.home))
            #expect(model.chooseDisplaySource(id, scope: empty, home: fake.home))
            model.setDisplayShownWhileLocked(true)
            model.saveDraft()
            let draft = model.draft
            let scope = try #require(model.displayScope(fake.home))

            for term in ["", "습도", "없는 이름", "filter"] {
                #expect(!sources(model, fake, term).contains(id) || term.isEmpty)
                #expect(model.draft == draft && model.displayScope(fake.home) == scope)
            }

            // The chosen sensor disappears from the list while the search is open.
            fake.socket?.emit(.changed(1, id, nil))
            #expect(!sources(model, fake).isEmpty && !sources(model, fake).contains(id))
            #expect(!model.chooseDisplaySource(id, scope: scope, home: fake.home))
            #expect(model.draft == draft && !model.isDirty)
        }
    }

    @Test func lateOrOfflineChoicesAreDropped() throws {
        let fake = try FakeHome()
        try fake.connect(catalog)
        try usingStore { model, _ in
            model.chooseSensorDisplay(server: fake.home.serverID)
            let scope = try #require(model.displayScope(fake.home))
            model.select(1)
            model.chooseSensorDisplay(server: fake.home.serverID)
            let id = "sensor.room_temperature"
            #expect(!model.chooseDisplaySource(id, scope: scope, home: fake.home))
            #expect(model.draft.display?.entityID == "")

            model.select(0)
            #expect(!model.chooseDisplaySource("sensor.missing", scope: scope, home: fake.home))
            fake.socket?.emit(nil)
            let offline = try #require(model.displayScope(fake.home))
            #expect(!model.chooseDisplaySource(id, scope: scope, home: fake.home))
            #expect(!model.chooseDisplaySource(id, scope: offline, home: fake.home))
            #expect(model.draft.display?.entityID == "")
        }
    }

    /// The same entity ID on another server is another sensor.
    @Test func anotherServerNeedsANewPermission() throws {
        let fake = try FakeHome()
        try fake.connect(catalog)
        let first = fake.credentials.id
        let second = try HACredentials(address: "https://second.invalid", token: "synthetic-key-b")
        let id = "sensor.room_temperature"
        try usingStore { model, _ in
            model.draft.title = "온도"
            model.draft.visible = true
            model.chooseSensorDisplay(server: first)
            var scope = try #require(model.displayScope(fake.home))
            #expect(model.chooseDisplaySource(id, scope: scope, home: fake.home))
            model.setDisplayShownWhileLocked(true)
            model.saveDraft()
            scope = try #require(model.displayScope(fake.home))
            #expect(model.chooseDisplaySource(id, scope: scope, home: fake.home))
            #expect(!model.isDirty) // Choosing the same sensor again keeps the permission.

            try fake.connect(catalog, with: second)
            #expect(model.draft.display?.serverID == first)
            scope = try #require(model.displayScope(fake.home))
            #expect(model.chooseDisplaySource(id, scope: scope, home: fake.home))
            #expect(model.draft.display == sensor(id, on: second.id))
            #expect(model.selectedEntry?.display?.serverID == first)

            // The folder's climate does not limit what its keys show.
            _ = try openClimateFolder(model, server: first)
            model.select(1)
            model.chooseClimateReadout(.temperature)
            #expect(model.draft.display?.serverID == first)
            scope = try #require(model.displayScope(fake.home))
            #expect(model.chooseDisplaySource(id, scope: scope, home: fake.home))
            #expect(model.draft.display == KeyDisplay(kind: .temperature, serverID: second.id, entityID: id))
        }
    }
}
