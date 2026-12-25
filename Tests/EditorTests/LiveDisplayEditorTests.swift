import DeckCore
import Foundation
import Testing
@testable import ColaDeck

private struct EmptyVault: OBSCredentialStore {
    func read() async throws -> OBSLogin { throw OBSVaultError.notFound }
    func save(_ login: OBSLogin) async throws {}
    func remove() async throws {}
}

/// Reports a running recording and replay buffer. No socket, OBS or keychain.
@MainActor private final class RecordingWire: OBSWire {
    /// Everything except status reads.
    private(set) var controls: [OBSRequest] = []
    private var closed = false
    private var queued: [OBSMessage] = []
    private var reader: CheckedContinuation<OBSMessage, any Error>?

    func open(port: UInt16, password: String) async throws {}

    func send(_ request: OBSRequest, id: String) async throws {
        guard !closed else { throw OBSFailure.offline }
        let data: OBSData
        switch request {
        case .version: data = .available(Set(OBSRequest.allCases.map(\.rawValue)))
        case .bufferStatus: data = .buffer(true)
        case .recordStatus: data = .recording(active: true, paused: false)
        default:
            controls.append(request)
            data = .none
        }
        let message = OBSMessage.response(id: id, request: request, code: 100, data: data)
        if let reader {
            self.reader = nil
            reader.resume(returning: message)
        } else {
            queued.append(message)
        }
    }

    func receive() async throws -> OBSMessage {
        guard !closed else { throw OBSFailure.offline }
        if !queued.isEmpty { return queued.removeFirst() }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }

    func close() {
        closed = true
        reader?.resume(throwing: OBSFailure.offline)
        reader = nil
    }
}

@MainActor
struct LiveDisplayEditorTests {
    private let server = UUID()
    private let mute = KeyAction.discord(DiscordBinding(.mute))

    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoardStore(url: dir.appending(path: "board.json"))
        try store.save(Board(first: []))
        try check(EditorModel(store: store), store)
    }

    private func entry(_ service: ServiceDisplay? = nil, _ action: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: "키", symbol: "star.fill", colorIndex: 5), visible: true)
        entry.serviceDisplay = service
        entry.action = action
        return entry
    }

    /// Never connected, and unable to reach Discord or the keychain.
    private func offlineDiscord() -> DiscordClient {
        DiscordClient(session: { .unlocked }, open: { throw DiscordSocketError.closed },
                      load: { throw DiscordAuthError.storage }, renew: { $0 }, saveGrant: { _ in }, deleteGrant: {})
    }

    // MARK: Choosing information

    @Test func informationGroupsEveryService() {
        #expect(DisplayInformation(.fixed) == nil)
        for service in ServiceDisplay.allCases where service != .fixed {
            #expect(DisplayInformation(service)?.services.contains(service) == true)
        }
        #expect(DisplayInformation.discord.services == [.microphone, .deafen])
        #expect(DisplayInformation.obs.services == [.recording, .replay])
        #expect(DisplayInformation.aiUsage.services == [.claudeMax, .claudePro, .codex])
    }

    @Test func sensorReplacesTheServiceAndItsPermission() throws {
        try usingStore { model, _ in
            model.draft.title = "키"
            model.draft.visible = true
            let choices: [() -> Void] = [
                { model.chooseSensorDisplay(server: server) },
                { model.chooseClimateReadout(.temperature, server: server) }
            ]
            for choose in choices {
                model.chooseServiceDisplay(.microphone)
                model.setServiceLocked(true)
                #expect(model.draft.displayInformation == .discord && model.draft.serviceLocked)
                choose()
                #expect(model.draft.displayInformation == .homeAssistant)
                #expect(model.draft.display?.showLocked == false)
                #expect(model.draft.serviceDisplay == nil && !model.draft.serviceLocked && model.draft.showStatus)
            }
            model.chooseServiceDisplay(.recording)
            #expect(model.draft.display == nil && !model.draft.serviceLocked)
        }
    }

    @Test func staticChoiceOutranksTheActionButKeepsIt() throws {
        try usingStore { model, store in
            model.draft.title = "마이크"
            model.draft.action = mute
            #expect(model.draft.displayInformation == .discord)
            model.chooseStaticDisplay()
            #expect(model.draft.displayInformation == nil && model.draft.action == mute)
            model.saveDraft()
            let saved = try #require(try store.load().slots(model.page)[0])
            #expect(saved.serviceDisplay == .fixed && saved.action == mute)
        }
    }

    @Test func dynamicChoiceStartsWithTheStateOfTheAction() throws {
        let cases: [(KeyAction, ServiceDisplay)] = [
            (mute, .microphone), (.discord(DiscordBinding(.deafen)), .deafen),
            (.obs(.record), .recording), (.obs(.buffer), .replay)
        ]
        for (action, expected) in cases {
            try usingStore { model, _ in
                model.draft.title = "키"
                model.draft.action = action
                model.chooseStaticDisplay()
                model.chooseDynamicDisplay(server: server)
                #expect(model.draft.effectiveService == expected && model.draft.action == action)
            }
        }
        try usingStore { model, _ in
            model.chooseDynamicDisplay(server: server) // Nothing to follow, so a sensor is chosen as before.
            #expect(model.draft.display == KeyDisplay(kind: .sensor, serverID: server, entityID: ""))
        }
    }

    @Test func savedDisplayComesBackWithoutItsPermission() throws {
        try usingStore { _, store in
            // A key from an older board, which shows the state of its action without a choice.
            var board = try store.load()
            try board.set(entry(nil, mute), at: 0, on: board.normalStart)
            try store.save(board)
            let model = EditorModel(store: store)
            #expect(model.draft.serviceDisplay == nil && model.draft.displayInformation == .discord)
            model.chooseStaticDisplay()
            #expect(model.isDirty)
            model.chooseDynamicDisplay(server: server)
            #expect(model.draft.serviceDisplay == nil && model.draft.showStatus && !model.isDirty)

            model.chooseServiceDisplay(.replay)
            model.setServiceLocked(true)
            model.saveDraft()
            #expect(model.selectedEntry?.serviceLocked == true)
            model.chooseInformation(.homeAssistant, server: server)
            model.chooseInformation(.obs, server: server)
            #expect(model.draft.serviceDisplay == .replay && !model.draft.serviceLocked)
        }
    }

    @Test func lockedPreviewChangesNothing() throws {
        try usingStore { model, _ in
            model.draft.title = "키"
            model.chooseServiceDisplay(.recording)
            model.saveDraft()
            let draft = model.draft

            model.activeProfile = .locked
            let locked = model.draft
            model.chooseInformation(.discord, server: server)
            model.chooseInformation(.aiUsage, server: server)
            model.chooseStaticDisplay()
            model.chooseDynamicDisplay(server: server)
            #expect(model.draft == locked)
            model.activeProfile = .normal
            #expect(model.draft == draft && !model.isDirty)
        }
    }

    // MARK: Captions

    @Test func captionLimitsAndDeviceWidth() {
        let longest = String(repeating: "가", count: DeckSpec.maxTitleLength)
        let heavy = "e" + String(repeating: "\u{301}", count: Tile.maxTitleBytes)
        for isOneOfTwo in [false, true] {
            func check(_ text: String) -> CaptionCheck { CaptionCheck(text, isOneOfTwo: isOneOfTwo) }
            #expect(check("").count == 0 && !check("").isTooLong && !check("").mayBeCut)
            #expect(!check("거실").mayBeCut)
            #expect(check(longest).mayBeCut && !check(longest).isTooLong)
            #expect(check(longest + "나").isTooLong && !check(longest + "나").mayBeCut)
            #expect(check(heavy).count == 1 && check(heavy).isTooLong)
        }
    }

    @Test func draftPreviewUsesBothTrimmedLines() {
        var draft = TileDraft(title: " 거실 ", symbol: "star.fill", colorIndex: 2)
        draft.subtitle = "  "
        #expect(draft.previewEntry.tile.subtitle == nil)
        draft.subtitle = " 조명 "
        draft.display = KeyDisplay(kind: .sensor, serverID: server, entityID: "")
        let preview = KeyPreview(draft.previewEntry)
        #expect(preview.title == "거실" && preview.subtitle == "조명" && preview.captions == "거실 조명")
        #expect(draft.previewEntry.display == nil) // No source has been chosen yet.
    }

    // MARK: Preview

    @Test func stateValueAndWarningKeepTheirPlaces() {
        let entry = self.entry()
        let value = KeyPreview(entry, value: "23 °C")
        #expect(value.valueRow == "23 °C" && value.title == "키" && value.state == nil)
        let both = KeyPreview(entry, face: (entry.tile, "녹화 중"), value: "23 °C")
        #expect(both.state == "녹화 중" && both.title == "23 °C" && both.valueRow == nil)
        #expect(both.accessibilityText == "키, 녹화 중, 23 °C")

        // Two captions both stay, so the value gets its own row.
        var second = entry.tile
        second.subtitle = "거실"
        let full = KeyPreview(entry, face: (second, "녹화 중"), value: "23 °C")
        #expect(full.state == "녹화 중" && full.valueRow == "23 °C" && full.title == "키" && full.subtitle == "거실")

        var warning = entry.tile
        warning.title = "유지 시 취소"
        let armed = KeyPreview(entry, face: (warning, "떼면 종료"), value: "23 °C")
        #expect(armed.state == "떼면 종료" && armed.title == "유지 시 취소" && armed.value == nil)
    }

    @Test func onlyServiceKeysFollowAService() {
        #expect(!entry().followsService && !entry(nil, .nextPage).followsService)
        #expect(!entry(.fixed, .nextPage).followsService)
        #expect(entry(.microphone).followsService && entry(nil, .obs(.record)).followsService)
        // The shared helper decides what a static service key shows, including warnings.
        #expect(entry(.fixed, mute).followsService)
    }

    @Test func usageYieldsToAWarningAboutTheAction() {
        let obs = OBSClient(wireFactory: { RecordingWire() }, vault: EmptyVault(), session: { .unlocked },
                            retryDelay: .seconds(60))
        let discord = offlineDiscord()
        let usage = QuotaPresentation(account: "Codex", primary: "5h 80%", countdown: "3시간", secondary: nil,
                                      note: nil, detail: "Codex 사용량")
        func preview(_ action: KeyAction?) -> KeyPreview {
            let entry = self.entry(.codex, action)
            return KeyPreview(entry, face: DeviceFace.preview(entry, locked: false, discord: discord, obs: obs),
                              quota: usage)
        }
        #expect(preview(nil).quota == usage && preview(nil).state == nil)
        #expect(preview(.quota(QuotaBinding(.all))).quota == usage)
        #expect(preview(mute).quota == nil && preview(mute).state != nil) // Discord is not connected.
    }

    @Test func previewShowsTheRealStateWithoutControllingAnything() async throws {
        let wire = RecordingWire()
        let obs = OBSClient(wireFactory: { wire }, vault: EmptyVault(), session: { .unlocked },
                            retryDelay: .seconds(60))
        defer { obs.disconnect() }
        obs.connect(port: 4455, password: "mock", remember: false)
        let deadline = ContinuousClock.now + .seconds(3)
        while !(obs.ready && obs.state.recording == .recording) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(4))
        }
        let discord = offlineDiscord()
        func preview(_ entry: Entry, locked: Bool = false) -> KeyPreview {
            KeyPreview(entry, face: DeviceFace.preview(entry, locked: locked, discord: discord, obs: obs))
        }

        var key = entry(.recording)
        key.showStatus = true
        let live = preview(key)
        #expect(live.state == "녹화 중" && live.tile.colorIndex == 4)
        key.tile.subtitle = "거실"
        #expect(preview(key).state == nil && preview(key).subtitle == "거실")
        #expect(preview(key).tile.colorIndex == 4)

        // Hidden while locked until that is allowed for this key.
        key.tile.subtitle = nil
        #expect(preview(key, locked: true).tile.colorIndex == key.tile.colorIndex)
        #expect(preview(key, locked: true).state != "녹화 중")
        key.serviceLocked = true
        #expect(preview(key, locked: true).tile.colorIndex == 4)

        #expect(preview(entry(.fixed, .obs(.record))).tile.colorIndex == 5)
        #expect(wire.controls.isEmpty && !obs.hasPress && !discord.active)
    }
}
