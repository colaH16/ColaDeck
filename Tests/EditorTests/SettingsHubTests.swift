import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-051: navigation, first use and the USB recovery controls.
// Temporary boards and recorded calls only. No window, device, service, login item, keychain or pasteboard.
@MainActor
struct SettingsHubTests {
    private static let editors: [SettingsEditor] =
        [.general, .deck, .startup, .quota, .permissions, .lockPreview, .elgato]
        + LinkedService.allCases.map { .connections($0) }

    private func using(_ check: (EditorModel, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "board.json")
        let store = BoardStore(url: url)
        try store.save(Board(first: []))
        try check(EditorModel(store: store), url)
    }

    // MARK: Navigation

    @Test func sectionsKeepTheirOrder() {
        #expect(SettingsSection.allCases.map(\.title)
            == ["일반", "기기", "시작","연결", "AI 사용량", "권한", "가져오기", "백업 및 복원", "처음 사용"])
        // Other settings point to these names.
        for name in ["시작 설정", "연결 설정", "AI 사용량 설정"] {
            #expect(SettingsSection.allCases.contains { $0.menuTitle.hasPrefix(name) }, "\(name)")
        }
    }

    @Test func openEditorHoldsTheHub() throws {
        try using { model, _ in
            for editor in Self.editors {
                var navigation = SettingsNavigation(.connections)
                navigation.open(editor, in: model)
                #expect(navigation.editor == editor && !navigation.canClose)

                navigation.show(.startup)
                navigation.open(editor == .startup ? .quota : .startup, in: model)
                #expect(navigation.section == .connections && navigation.editor == editor)

                navigation.closeEditor()
                #expect(navigation.section == .connections && navigation.canClose)
                navigation.show(.startup)
                #expect(navigation.section == .startup)
            }
        }
    }

    @Test func visitingEverythingKeepsTheKey() throws {
        try using { model, url in
            let original = try Data(contentsOf: url)
            model.select(4)
            model.draft.title = "작성 중"
            model.setIncomplete(true)
            let draft = model.draft, status = model.status, page = model.page

            var navigation = SettingsNavigation(.general)
            for section in SettingsSection.allCases {
                navigation.show(section)
                _ = section.facts
                for editor in Self.editors {
                    navigation.open(editor, in: model)
                    navigation.closeEditor()
                }
            }
            #expect(model.selection == 4 && model.page == page && model.draft == draft)
            #expect(model.hasIncompleteInput && model.isDirty && model.status == status)
            #expect(try Data(contentsOf: url) == original)
        }
    }

    // MARK: Availability

    @Test func unfinishedChoiceBlocksOnlyTheImport() throws {
        try using { model, _ in
            for editor in Self.editors { #expect(editor.block(in: model) == nil, "\(editor)") }
            model.setIncomplete(true)
            #expect(Self.editors.filter { $0.block(in: model) != nil } == [.elgato])

            var navigation = SettingsNavigation(.importing)
            navigation.open(.elgato, in: model)
            #expect(navigation.canClose && model.hasIncompleteInput)
        }
    }

    @Test func unreadableBoardKeepsIndependentSettings() {
        let store = BoardStore(url: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let model = EditorModel(store: store, load: { throw CocoaError(.fileReadCorruptFile) })
        #expect(model.diagnostic != nil)
        let blocked = Self.editors.filter { $0.block(in: model) != nil }
        // The devices do not depend on the profile being edited.
        #expect(blocked == [.general, .permissions, .lockPreview, .elgato])
        #expect(!FirstUseGuide.offersBanner(isHidden: false, isProtected: model.isProtected))
    }

    // MARK: What the hub explains

    @Test func factsTellEffectAndStorage() throws {
        for section in SettingsSection.allCases {
            #expect(!section.facts.isEmpty, "\(section)")
            #expect(Set(section.facts.map(\.id)).count == section.facts.count)
        }
        #expect(SettingsSection.general.facts.map(\.storage) == [.layout])
        #expect(SettingsSection.startup.facts.map(\.effect) == [.nextLogin, .nextLaunch, .nextLaunch])
        #expect(SettingsSection.startup.facts.map(\.storage) == [.system, .mac, .mac])
        #expect(SettingsSection.quota.facts.map(\.storage) == [.layout, .mac])
        #expect(SettingsSection.permissions.facts.map(\.storage) == [.layout, .system])

        let connections = SettingsSection.connections.facts
        #expect(connections.count == 3)
        let disconnect = try #require(connections.first { $0.title == "연결 해제" })
        #expect(disconnect.storage == .none && disconnect.note.contains("그대로"))
        let delete = try #require(connections.first { $0.title == "저장된 로그인 삭제" })
        #expect(delete.storage == .keychain && delete.note.contains("자동 연결을 끕니다"))
    }

    @Test func deviceSectionExplainsTheChosenModel() {
        for section in SettingsSection.allCases {
            #expect(section.facts(for: .mk2) == section.facts)
            guard section != .deck else { continue }
            #expect(section.facts(for: .d200) == section.facts)
        }
        // One menu item for all models.
        #expect(SettingsSection.allCases.filter { $0.menuTitle.contains("기기") } == [.deck])
        #expect(SettingsSection.deck.menuTitle == "기기 설정…")
        #expect(!SettingsSection.allCases.contains { $0.menuTitle.contains("Stream Deck") || $0.menuTitle.contains("D200") })
        let facts = SettingsSection.deck.facts(for: .d200)
        #expect(facts.map(\.effect) == [.immediate, .onConfirm] && facts.map(\.storage) == [.none, .system])
        #expect(!facts.contains { $0.title.contains("MK.2") || $0.note.contains("MK.2") })
    }

    // MARK: D200

    @Test func d200NeedsAnApprovedHelperOnlyToConnect() {
        #expect(!D200Link().canPerform)
        #expect(D200Link(isHelperReady: true).canPerform)
        #expect(!D200Link(isBusy: true, isHelperReady: true).canPerform)
        for isBusy in [false, true] {
            let link = D200Link(isConnected: true, isBusy: isBusy)
            #expect(link.command == .disconnect && link.canPerform)
            #expect(!D200Link(isConnected: true, isBusy: isBusy, isHelperReady: true).canConnect)
        }
        #expect(D200Link(isHelperReady: true).canConnect && !D200Link().canConnect)
        #expect(D200Helper.isRegistered(.enabled) && D200Helper.isRegistered(.requiresApproval))
        #expect(!D200Helper.isRegistered(.notRegistered) && !D200Helper.isRegistered(.notFound))
    }

    @Test func d200WarningNamesEveryRisk() {
        for mode in D200LinkMode.allCases {
            let message = D200Notice.connectMessage(mode)
            for risk in ["기본 키보드 매크로", "시작하기 전", "끝난 뒤", "실패", "다른 앱", "보장할 수 없습니다", "잠가도", "이전 화면",
                         "저장하고", "누르지 마세요", "무시될 수 있습니다"] {
                #expect(message.contains(risk), "\(mode) \(risk)")
            }
            #expect(D200Notice.connectTitle(mode).contains(mode.title))
        }
        let normal = D200Notice.connectMessage(.normal), diagnostic = D200Notice.connectMessage(.diagnostic)
        #expect(normal.contains("실제로 실행합니다") && normal.contains("허용한 키만"))
        #expect(diagnostic.contains("어떤 동작도 실행하지 않습니다") && diagnostic.contains("검은 화면"))
        #expect(D200Notice.registerMessage.contains("연결하지 않습니다"))
        #expect(D200Notice.registerTitle.contains("헬퍼") && D200Notice.removeTitle.contains("헬퍼"))
        #expect(D200Controller.End.serviceMissing.text.contains("헬퍼"))
    }

    @Test func firstUseNamesBothD200Modes() {
        for mode in D200LinkMode.allCases { #expect(D200Notice.modes.contains(mode.title)) }
        #expect(D200Notice.modes.contains("저장한 동작을 실행") && !D200Notice.modes.contains("페이지와 폴더만"))
    }

    @Test func startupChoicesAreIndependent() {
        #expect(StartupChoice.allCases.count == 6)
        let keys = StartupChoice.allCases.compactMap(\.key)
        #expect(Set(keys) == [StartupPolicy.usbKey, StartupPolicy.d200Key, StartupPolicy.haKey, StartupPolicy.discordKey,
                              StartupPolicy.obsKey])
        #expect(keys.count == 5 && StartupChoice.login.key == nil)
        // Reconnecting after a removal is a choice of its own.
        #expect(!keys.contains(USBRecovery.enabledKey) && !keys.contains(D200Controller.autoRecoverKey))
    }

    @Test func devicesHaveTheirChoicesInProfileManagement() {
        #expect(StartupChoice.devices.map(\.key) == [StartupPolicy.usbKey, StartupPolicy.d200Key])
        #expect(StartupChoice.devices.map(\.title) == DeckGrid.allCases.map(DeviceSettingsRow.name))
        #expect(StartupChoice.editable == [.login, .home, .discord, .obs])
        #expect(DeviceLaunchNote.place == "기기 자동 연결은 프로필 관리에서 설정할 수 있습니다.")
        for part in ["프로필을 지정한 기기만", "다음에", "잠금이 풀린", "잠긴 상태로", "나중에 기기를 꽂았거나", "두 대", "직접 연결"] {
            #expect(DeviceLaunchNote.conditions.contains(part), "\(part)")
        }
    }

    @Test func d200TextsAllowConnectingAtLaunch() throws {
        #expect(D200Helper.note(.enabled).contains(DeviceLaunchNote.place))
        #expect(!D200Helper.note(.enabled).contains("때만"))
        let connection = try #require(SettingsSection.deck.facts(for: .d200).first)
        #expect(!connection.note.contains("자동으로 연결하지 않습니다"))
        // The restart after a change of the permission still leaves the device alone.
        #expect(connection.note.contains("재시작한 뒤에는 직접 연결"))
        #expect(D200PermissionNotice.restartNote.contains("직접 연결"))
    }

    // MARK: USB

    @Test func recoveryTakesOverTheUSBButton() {
        #expect(DeckUSBCommand(isConnected: false, recovering: false) == .connect)
        #expect(DeckUSBCommand(isConnected: true, recovering: false) == .giveBack)
        for isConnected in [false, true] {
            #expect(DeckUSBCommand(isConnected: isConnected, recovering: true) == .stopRecovery)
        }
    }

    @Test func recoveryCanAlwaysBeStopped() {
        for stopping in [false, true] {
            for isBlocked in [false, true] {
                func isEnabled(_ command: DeckUSBCommand) -> Bool {
                    command.isEnabled(stopping: stopping, isBoardBlocked: isBlocked)
                }
                #expect(isEnabled(.stopRecovery))
                #expect(isEnabled(.giveBack) == !stopping)
                #expect(isEnabled(.connect) == (!stopping && !isBlocked))
            }
        }
    }

    @Test func withoutAProfileOnlyConnectingIsBlocked() {
        func isEnabled(_ command: DeckUSBCommand) -> Bool {
            command.isEnabled(stopping: false, isBoardBlocked: false, isAssigned: false)
        }
        #expect(!isEnabled(.connect) && isEnabled(.giveBack) && isEnabled(.stopRecovery))
    }

    @Test func outdatedClicksDoNothing() {
        let commands: [DeckUSBCommand] = [.connect, .giveBack, .stopRecovery]
        for shown in commands {
            for current in commands {
                var stops = 0, toggles = 0
                shown.perform(current: current, stopRecovery: { stops += 1 }, toggle: { toggles += 1 })
                #expect(stops == (shown == current && shown == .stopRecovery ? 1 : 0), "\(shown) \(current)")
                #expect(toggles == (shown == current && shown != .stopRecovery ? 1 : 0), "\(shown) \(current)")
            }
        }
    }

    @Test func historyIsCopiedOnlyOnRequest() {
        var copied: [String] = []
        let copier = DiagnosticCopier { copied.append($0); return true }
        let history = (1...12).map { "진단 \($0)" }

        #expect(RecoveryReport.lines(history) == Array(history.prefix(10)))
        #expect(RecoveryReport.text([]) == nil && RecoveryReport.copy([], with: copier) == nil)
        #expect(copied.isEmpty)

        #expect(RecoveryReport.copy(history, with: copier)?.kind == .success)
        #expect(copied.count == 1)
        #expect(copied.first?.split(separator: "\n").dropFirst().map(String.init) == Array(history.prefix(10)))
        #expect(RecoveryReport.copy(history, with: DiagnosticCopier { _ in false })?.kind == .failure)
    }

    // MARK: First use

    @Test func examplesMatchANewInstallation() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let board = try BoardStore(url: dir.appending(path: "board.json")).load()
        let entries = board.slots(board.normalStart).compactMap { $0 }
        #expect(entries.map(\.tile.title) == FirstUseGuide.examples)
        #expect(entries.allSatisfy { $0.kind == .regular && $0.action == nil && $0.longAction == nil })
    }

    @Test func bannerStaysUntilSkipped() {
        #expect(FirstUseGuide.offersBanner(isHidden: false, isProtected: false))
        #expect(!FirstUseGuide.offersBanner(isHidden: true, isProtected: false))
        #expect(!FirstUseGuide.offersBanner(isHidden: false, isProtected: true))
        // Kept apart from every startup choice.
        #expect(!StartupChoice.allCases.contains { $0.key == FirstUseGuide.hiddenKey })
    }
}
