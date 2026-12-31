import Accessibility
import DeckCore
import SwiftUI

// AC-051

// MARK: - Sections

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, deck, startup, connections, quota, permissions, importing, backups, firstUse

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "일반"
        case .deck: "기기"
        case .startup: "시작"
        case .connections: "연결"
        case .quota: "AI 사용량"
        case .permissions: "권한"
        case .importing: "가져오기"
        case .backups: "백업 및 복원"
        case .firstUse: "처음 사용"
        }
    }

    /// Other views refer to these names, such as ‘설정 > 시작 설정’.
    var menuTitle: String {
        switch self {
        case .general: "일반 설정…"
        case .deck: "기기 설정…"
        case .startup: "시작 설정…"
        case .connections: "연결 설정…"
        case .quota: "AI 사용량 설정…"
        case .permissions: "권한…"
        case .importing: "Elgato 설정 가져오기…"
        case .backups: "백업 및 복원…"
        case .firstUse: "처음 사용 안내…"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .deck: "square.grid.3x3"
        case .startup: "power"
        case .connections: "link"
        case .quota: "chart.bar"
        case .permissions: "lock.shield"
        case .importing: "square.and.arrow.down"
        case .backups: "clock.arrow.circlepath"
        case .firstUse: "sparkles"
        }
    }
}

// MARK: - Effects and storage

/// When a change starts to count.
enum SettingsEffect: CaseIterable {
    case immediate, onApply, onConfirm, onKeySave, nextLaunch, nextLogin

    var title: String {
        switch self {
        case .immediate: "바로"
        case .onApply: "‘적용’을 누를 때"
        case .onConfirm: "내용을 확인하고 적용할 때"
        case .onKeySave: "키를 저장할 때"
        case .nextLaunch: "다음에 ColaDeck을 열 때"
        case .nextLogin: "다음에 Mac에 로그인할 때"
        }
    }
}

enum SettingsStorage: CaseIterable {
    case layout, mac, keychain, system, none

    var title: String {
        switch self {
        case .layout: "키 배치 파일"
        case .mac: "이 Mac의 ColaDeck 설정"
        case .keychain: "이 Mac의 키체인"
        case .system: "macOS"
        case .none: "저장 안 함"
        }
    }
}

struct SettingsFact: Identifiable, Equatable {
    let title: String
    let effect: SettingsEffect
    let storage: SettingsStorage
    let note: String

    var id: String { title }
    var scope: String { "적용: \(effect.title) · 저장: \(storage.title)" }
}

extension SettingsSection {
    var facts: [SettingsFact] {
        switch self {
        case .general:
            [SettingsFact(title: "누르기 시간과 취소", effect: .onApply, storage: .layout,
                          note: "배치의 모든 페이지와 폴더에 함께 적용합니다.")]
        case .deck:
            [SettingsFact(title: "MK.2 연결과 USB 반납", effect: .immediate, storage: .none,
                          note: "지금 연결만 바꿉니다. 시작할 때의 자동 연결 설정은 그대로입니다."),
             SettingsFact(title: "자동 복구", effect: .immediate, storage: .mac,
                          note: "사용 중 끊겼을 때만 쓰며, 시작할 때의 자동 연결과 별개입니다."),
             SettingsFact(title: "표시 세기와 화면 밝기", effect: .onApply, storage: .mac,
                          note: "기기가 연결되어 있지 않으면 밝기는 다음에 연결할 때 적용합니다.")]
        case .startup:
            [SettingsFact(title: "Mac 로그인 시 ColaDeck 실행", effect: .nextLogin, storage: .system,
                          note: "macOS의 로그인 항목입니다. 시스템 설정의 승인이 필요할 수 있습니다."),
             SettingsFact(title: "기기 자동 연결", effect: .nextLaunch, storage: .mac,
                          note: "‘프로필 관리’에서 기종마다 따로 정합니다. 지금 연결은 바뀌지 않습니다."),
             SettingsFact(title: "서비스 자동 연결", effect: .nextLaunch, storage: .mac,
                          note: "세 가지를 각각 켜고 끕니다. 지금 연결은 바뀌지 않습니다.")]
        case .connections:
            [SettingsFact(title: "저장된 로그인", effect: .immediate, storage: .keychain,
                          note: "다음 연결에 다시 쓰는 로그인입니다. 저장해도 자동 연결이 켜지지는 않습니다."),
             SettingsFact(title: "연결 해제", effect: .immediate, storage: .none,
                          note: "지금 연결만 끊습니다. 저장된 로그인과 시작 설정은 그대로입니다."),
             SettingsFact(title: "저장된 로그인 삭제", effect: .immediate, storage: .keychain,
                          note: "로그인을 지우고 연결을 끊으며, 그 서비스의 시작 자동 연결을 끕니다. 키 배치는 그대로입니다.")]
        case .quota:
            [SettingsFact(title: "키에 표시할 계정", effect: .onKeySave, storage: .layout,
                          note: "키마다 ‘표시’ 탭에서 고릅니다."),
             SettingsFact(title: "계정별 사용량 출처", effect: .immediate, storage: .mac,
                          note: "Mac, Home Assistant, 자동 중에서 고릅니다. 그 계정을 쓰는 모든 키에 적용합니다.")]
        case .permissions:
            [SettingsFact(title: "잠금 중 표시와 실행", effect: .onConfirm, storage: .layout,
                          note: "Mac이 잠겼을 때 보일 키와 실행할 입력입니다."),
             SettingsFact(title: "손쉬운 사용", effect: .immediate, storage: .system,
                          note: "단축키와 미디어 키에 필요합니다. 시스템 설정에서 직접 켜세요.")]
        case .importing:
            [SettingsFact(title: "새 페이지로 가져오기", effect: .onConfirm, storage: .layout,
                          note: "기존 페이지는 그대로 두고 끝에 새 페이지를 추가합니다."),
             SettingsFact(title: "표시 전용으로 해결", effect: .immediate, storage: .layout,
                          note: "확인할 목록에서만 뺍니다. 키 모양과 잠금 설정은 그대로입니다.")]
        case .backups:
            [SettingsFact(title: "자동 백업과 저장 위치", effect: .onApply, storage: .mac,
                          note: "배치는 이 Mac에 유지합니다. 지정 폴더에는 사본만 저장하며 자동 병합하지 않습니다."),
             SettingsFact(title: "복원", effect: .onConfirm, storage: .layout,
                          note: "미리 본 항목만 적용합니다. 계정, macOS 권한과 키체인은 옮기지 않습니다.")]
        case .firstUse:
            [SettingsFact(title: "편집 화면의 안내 표시", effect: .immediate, storage: .mac,
                          note: "숨겨도 ‘설정 > 처음 사용’에서 언제든 다시 볼 수 있습니다.")]
        }
    }
}

/// The device section is about one kind of deck, whichever profile is being edited.
extension SettingsSection {
    func facts(for grid: DeckGrid) -> [SettingsFact] {
        guard self == .deck, grid == .d200 else { return facts }
        return [SettingsFact(title: "D200 연결과 해제", effect: .immediate, storage: .none,
                             note: "지금 연결만 바꿉니다. 시작할 때의 자동 연결 설정은 그대로입니다. 권한 안내에서 ColaDeck을 재시작한 뒤에는 직접 연결하세요."),
                SettingsFact(title: "D200 헬퍼 등록", effect: .onConfirm, storage: .system,
                             note: "macOS의 로그인 항목입니다. 시스템 설정의 승인이 필요할 수 있습니다.")]
    }
}

/// Everything that can happen at startup. None of the choices depends on another.
enum StartupChoice: CaseIterable, Identifiable {
    case login, usb, d200, home, discord, obs

    /// Changed in the profile management window. The startup settings only lead there.
    static let devices: [Self] = [.usb, .d200]
    /// Changed in the startup settings.
    static let editable = allCases.filter { !devices.contains($0) }

    var id: Self { self }

    var title: String {
        switch self {
        case .login: "Mac 로그인 시 ColaDeck 실행"
        case .usb: DeviceSettingsRow.name(.mk2)
        case .d200: DeviceSettingsRow.name(.d200)
        case .home: LinkedService.home.title
        case .discord: LinkedService.discord.title
        case .obs: LinkedService.obs.title
        }
    }

    /// Nil for the login item, which only macOS knows. The hub never asks for it.
    var key: String? {
        switch self {
        case .login: nil
        case .usb: StartupPolicy.usbKey
        case .d200: StartupPolicy.d200Key
        case .home: LinkedService.home.startupKey
        case .discord: LinkedService.discord.startupKey
        case .obs: LinkedService.obs.startupKey
        }
    }
}

// MARK: - Navigation

/// The existing settings sheets, opened on top of the hub.
enum SettingsEditor: Hashable, Identifiable {
    case general, deck, startup, quota, permissions, lockPreview, elgato, importedKeys
    case connections(LinkedService)

    var id: Self { self }

    /// Why the sheet cannot be opened now, or nil.
    @MainActor
    func block(in model: EditorModel) -> String? {
        switch self {
        case .general:
            return model.saveAllBlock
        case .elgato:
            if let reason = model.saveAllBlock { return reason }
            // Importing opens a new page, which would end the choice.
            return model.hasIncompleteInput ? "고르던 동작이 있습니다. 먼저 정하거나 취소한 뒤 가져오세요." : nil
        case .permissions, .lockPreview, .importedKeys:
            return model.diagnostic == nil ? nil : "배치를 열지 못해 지금은 볼 수 없습니다."
        // The device settings belong to this Mac, not to the profile being edited.
        case .deck, .startup, .connections, .quota:
            return nil
        }
    }
}

/// Where the hub is. While a sheet is open on top, the section stays and the hub cannot close, so the
/// sheet alone decides what happens to its unsaved input.
struct SettingsNavigation: Equatable {
    private(set) var section: SettingsSection
    private(set) var editor: SettingsEditor?
    /// Set when a sheet leads back to the key layout. The hub closes only after that sheet is gone.
    private(set) var isLeaving = false

    init(_ section: SettingsSection) { self.section = section }

    var canClose: Bool { editor == nil }

    mutating func show(_ section: SettingsSection) {
        if editor == nil { self.section = section }
    }

    @MainActor
    mutating func open(_ editor: SettingsEditor, in model: EditorModel) {
        guard self.editor == nil, !isLeaving, editor.block(in: model) == nil else { return }
        self.editor = editor
    }

    mutating func closeEditor() { editor = nil }

    mutating func leaveFromEditor() {
        guard editor != nil else { return }
        editor = nil
        isLeaving = true
    }

    /// Call once the sheet is gone. Returns whether the hub should close as well.
    mutating func finishLeaving() -> Bool {
        defer { isLeaving = false }
        return isLeaving && editor == nil
    }
}

// MARK: - USB

/// What the USB button does now. A recovery can be stopped at any time, and is never toggled.
enum DeckUSBCommand: Equatable {
    case connect, giveBack, stopRecovery

    init(isConnected: Bool, recovering: Bool) {
        self = recovering ? .stopRecovery : isConnected ? .giveBack : .connect
    }

    @MainActor
    init(_ device: DeckController) {
        self.init(isConnected: device.isConnected, recovering: device.recovering)
    }

    var title: String {
        switch self {
        case .connect: "MK.2 연결"
        case .giveBack: "USB 반납"
        case .stopRecovery: "자동 복구 중지"
        }
    }

    var help: String {
        switch self {
        case .connect: "연결하면 실제 기기에 저장된 배치를 표시합니다. 할당한 키로 실제 가전과 Discord 마이크, OBS 녹화를 제어합니다."
        case .giveBack: "기기 연결을 끝내고 다른 앱이 쓸 수 있게 합니다."
        case .stopRecovery: "끊긴 MK.2에 다시 연결하려는 시도를 멈춥니다. 자동 복구 설정은 그대로입니다."
        }
    }

    /// Without an assigned profile, a device can still be given back.
    func isEnabled(stopping: Bool, isBoardBlocked: Bool, isAssigned: Bool = true) -> Bool {
        switch self {
        case .connect: !stopping && !isBoardBlocked && isAssigned
        case .giveBack: !stopping
        case .stopRecovery: true
        }
    }

    /// `current` is read at the click. If the state has changed since the button was drawn, nothing happens.
    func perform(current: DeckUSBCommand, stopRecovery: () -> Void, toggle: () -> Void) {
        guard current == self else { return }
        if self == .stopRecovery { stopRecovery() } else { toggle() }
    }
}

struct DeckUSBButton: View {
    /// The profile that is active on the Stream Deck, which need not be the one being edited.
    @ObservedObject private var model: EditorModel
    @ObservedObject private var device: DeckController
    @ObservedObject private var workspace: EditorWorkspace

    init(device: DeckController) {
        _device = ObservedObject(wrappedValue: device)
        _workspace = ObservedObject(wrappedValue: device.workspace)
        _model = ObservedObject(wrappedValue: device.editor)
    }

    var body: some View {
        let command = DeckUSBCommand(device)
        Button(command.title) {
            guard isEnabled(command) else { return }
            command.perform(current: DeckUSBCommand(device), stopRecovery: { device.stopRecovery() },
                            toggle: { device.toggle(editor: model) })
        }
        .fixedSize()
        .disabled(device.handingOff || !isEnabled(command))
        .help(command == .connect && !isAssigned ? DeviceSettingsRow.unassignedNote(.mk2) : command.help)
        .accessibilityIdentifier("usb.command")
    }

    private var isAssigned: Bool { workspace.assignment(on: .mk2) != nil }

    private func isEnabled(_ command: DeckUSBCommand) -> Bool {
        command.isEnabled(stopping: device.stopping, isBoardBlocked: model.isProtected, isAssigned: isAssigned)
    }
}

/// The recovery history as text. The controller masks the lines before it publishes them.
enum RecoveryReport {
    static let limit = 10

    static func lines(_ history: [String]) -> [String] { Array(history.prefix(limit)) }

    /// Nil if there is nothing to copy.
    static func text(_ history: [String]) -> String? {
        history.isEmpty ? nil : (["ColaDeck USB 복구 진단 (최신순)"] + lines(history)).joined(separator: "\n")
    }

    /// Only for a click on the copy button.
    @MainActor
    static func copy(_ history: [String], with copier: DiagnosticCopier) -> EditorStatus? {
        guard let text = text(history) else { return nil }
        return copier.write(text) ? EditorStatus(kind: .success, text: "복사했습니다.")
            : EditorStatus(kind: .failure, text: "복사하지 못했습니다. 다시 시도하세요.")
    }
}

// MARK: - First use

enum FirstUseGuide {
    /// Set only when the user hides the banner. Says nothing about whether ColaDeck is new here.
    static let hiddenKey = "hideFirstUseBanner"

    /// The keys of a new installation.
    static let examples = ["음소거", "녹화", "사용량", "에어컨", "선풍기"]

    /// A board that cannot be read or saved is an existing one, so it never gets the offer.
    static func offersBanner(isHidden: Bool, isProtected: Bool) -> Bool { !isHidden && !isProtected }
}

/// Offers the guide without opening it.
struct FirstUseBanner: View {
    let onOpen: () -> Void
    let onSkip: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Label("ColaDeck이 처음인가요?", systemImage: "sparkles")
                .fontWeight(.semibold)
                .fixedSize()
            Text("키 만들기, Elgato 가져오기, 기기 연결 방법을 안내합니다.")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 8)
            Button("안내 보기", action: onOpen)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("처음 사용 안내 보기")
            Button("건너뛰기") {
                onSkip()
                AccessibilityNotification.Announcement("안내를 숨겼습니다. 설정의 처음 사용에서 다시 볼 수 있습니다.").post()
            }
            .accessibilityLabel("처음 사용 안내 건너뛰기")
            .help("안내를 숨깁니다. ‘설정 > 처음 사용’에서 다시 볼 수 있습니다.")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.14)))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Hub

/// One place for all settings. Showing it or moving through it only reads what is already in memory or in
/// the preferences of this app: nothing connects, signs in, asks macOS or changes the selected key.
/// Only the D200 section also reads from macOS whether its helper is approved.
@MainActor
struct SettingsHub: View {
    @ObservedObject private var model: EditorModel
    @ObservedObject private var device: DeckController
    @State private var navigation: SettingsNavigation
    /// The kind of deck shown in the section about decks. Never decides what is edited, and changes only by a
    /// choice of the user while the hub is open.
    @State private var deckKind: DeckGrid
    @State private var copyResult: EditorStatus?
    @AppStorage(FirstUseGuide.hiddenKey) private var hidesBanner = false
    @Environment(\.dismiss) private var dismiss

    /// Without a `deck`, the section about decks starts with the one that suits the edited profile.
    init(model: EditorModel, device: DeckController, section: SettingsSection = .general, deck: DeckGrid? = nil) {
        _deckKind = State(initialValue: deck ?? DeviceSettingsChoice.initial(for: model.grid, device: device))
        _model = ObservedObject(wrappedValue: model)
        _device = ObservedObject(wrappedValue: device)
        _navigation = State(initialValue: SettingsNavigation(section))
    }

    var body: some View {
        VStack(spacing: 0) {
            // The devices are the same for every profile.
            Text(navigation.section == .deck ? "기기 설정" : "설정 · \(model.profileName)")
                .font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .accessibilityAddTraits(.isHeader)
            Divider()
            HStack(spacing: 0) {
                sidebar.frame(width: 180)
                Divider()
                Group {
                    if navigation.section == .backups {
                        BackupSettings(coordinator: device.backups(for: model.grid), model: model,
                                       session: device.workspace.session(for: model.grid), facts: factsSection)
                            .id(model.grid)
                    } else if navigation.section == .deck {
                        VStack(spacing: 0) {
                            DeviceSettingsList(device: device, selection: Binding(get: { deckKind }, set: {
                                deckKind = $0
                                DeviceSettingsChoice.remember($0)
                            }))
                            .padding([.horizontal, .top], 20)
                            if deckKind == .d200 {
                                D200Settings(controller: device.d200Controller, together: device.d200Together,
                                             workspace: device.workspace, facts: factsSection)
                            } else {
                                Form {
                                    deck
                                    factsSection
                                }
                                .formStyle(.grouped)
                            }
                        }
                    } else {
                        Form {
                            detail
                            factsSection
                        }
                        .formStyle(.grouped)
                    }
                }
                .id(navigation.section)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                SettingsNote("닫으면 키 배치로 돌아갑니다. 편집하던 입력은 그대로입니다.")
                Spacer()
                Button("닫기") { close() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 760, height: 600)
        .interactiveDismissDisabled(!navigation.canClose)
        .sheet(item: editor, onDismiss: {
            guard navigation.finishLeaving() else { return }
            dismiss()
            AccessibilityNotification.Announcement(model.status.text).post()
        }) { sheet($0) }
        .onChange(of: device.recoveryHistory) { copyResult = nil }
    }

    private var editor: Binding<SettingsEditor?> {
        Binding(get: { navigation.editor }, set: { if $0 == nil { navigation.closeEditor() } })
    }

    private func close() {
        if navigation.canClose { dismiss() }
    }

    private var sidebar: some View {
        List(selection: Binding<SettingsSection?>(
            get: { navigation.section },
            // A click on the empty part of the list keeps the current section.
            set: { if let section = $0 { navigation.show(section) } }
        )) {
            ForEach(SettingsSection.allCases) { section in
                Label(section.title, systemImage: section.symbol).tag(section)
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("설정 항목")
        .accessibilityIdentifier("settings.sections")
    }

    @ViewBuilder private func sheet(_ editor: SettingsEditor) -> some View {
        switch editor {
        case .general: LongPressSettingsView(model: model)
        case .deck:
            StreamDeckSettings(status: device.status, brightnessFailed: device.brightnessFailed) { [device] settings in
                device.applyBrightness(settings)
            }
        case .startup: StartupSettings()
        case .quota: QuotaSettings(quota: device.quota, home: device.home)
        case .permissions: LockPermissions(model: model, device: device)
        case .lockPreview: LockPreview(model: model, device: device)
        case .elgato: ElgatoImportSheet(model: model).environmentObject(device.home)
        case .importedKeys: ImportResolutionSheet(model: model) { navigation.leaveFromEditor() }.environmentObject(device.home)
        case .connections(let service):
            ConnectionSettings(home: device.home, discord: device.discord, obs: device.obs, selection: service)
        }
    }

    // MARK: Sections

    @ViewBuilder private var detail: some View {
        switch navigation.section {
        case .general: general
        case .deck: EmptyView() // Has a form for each kind of deck.
        case .startup: startup
        case .connections: connections
        case .quota: quota
        case .permissions: permissions
        case .importing: importing
        case .backups: EmptyView() // Has its own form to host the restore sheet.
        case .firstUse: firstUse
        }
    }

    private var factsSection: some View {
        Section("적용 시점과 저장 위치") {
            ForEach(navigation.section.facts(for: deckKind)) { fact in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: fact.title)
                    Text(verbatim: fact.scope).font(.caption)
                    SettingsNote(fact.note)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder private func openButton(_ title: String, _ editor: SettingsEditor) -> some View {
        let block = editor.block(in: model)
        VStack(alignment: .leading, spacing: 5) {
            Button(title) { navigation.open(editor, in: model) }
                .disabled(block != nil)
                .accessibilityHint(block ?? "")
            if let block {
                Label(block, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var general: some View {
        Section("키 누르기") {
            SettingsNote("길게 누르기를 인식하는 시간과 취소 방식을 정하고 화면에서 연습합니다.")
            openButton("일반 설정 열기…", .general)
        }
    }

    // MARK: Stream Deck

    @ViewBuilder private var deck: some View {
        Section("지금 연결") {
            LabeledContent("Stream Deck MK.2", value: device.status)
            DeckUSBButton(device: device)
            Button(ElgatoHandoff.title(connected: device.isConnected || device.recovering)) {
                device.openElgato()
            }
            .disabled(device.stopping || device.handingOff)
            .accessibilityIdentifier("usb.elgato")
            SettingsNote(ElgatoHandoff.notice + " 종료한 뒤 MK.2를 직접 연결하세요.")
            if device.brightnessFailed { BrightnessWarning() }
        }
        Section("자동 복구") {
            Toggle("끊기면 자동으로 다시 연결", isOn: Binding(
                get: { device.recoveryEnabled }, set: { device.setRecoveryEnabled($0) }
            ))
            .accessibilityIdentifier("usb.recovery")
            if device.recovering {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("다시 연결하는 중입니다. 위의 ‘\(DeckUSBCommand.stopRecovery.title)’로 멈출 수 있습니다.").font(.callout)
                }
                .accessibilityElement(children: .combine)
            }
            SettingsNote("ColaDeck을 쓰는 중에 MK.2 연결이 끊긴 경우에만 시도합니다.")
        }
        Section("최근 복구 기록") {
            let lines = RecoveryReport.lines(device.recoveryHistory)
            if lines.isEmpty {
                SettingsNote("복구 기록이 없습니다.")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(.caption.monospaced())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 10) {
                    Button("진단 내용 복사") { copyHistory() }
                    if let copyResult {
                        Label(copyResult.text, systemImage: copyResult.kind == .success
                              ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(copyResult.kind == .success ? Color.green : Color.red)
                    }
                }
                SettingsNote("최근 \(RecoveryReport.limit)개까지 표시합니다. 개인 정보를 가린 내용이며, 버튼을 누를 때만 복사합니다.")
            }
        }
        Section("화면") {
            SettingsNote("누름 표시 세기와 기기 화면의 밝기를 정합니다.")
            openButton("MK.2 화면 설정…", .deck)
        }
    }

    private func copyHistory() {
        copyResult = RecoveryReport.copy(device.recoveryHistory, with: .system)
        if let copyResult { AccessibilityNotification.Announcement(copyResult.text).post() }
    }

    // MARK: Startup and connections

    @ViewBuilder private var startup: some View {
        Section("기기") {
            ForEach(StartupChoice.devices) { choice in
                if let key = choice.key { StartupValue(title: "\(choice.title) 자동 연결", key: key) }
            }
            SettingsNote(DeviceLaunchNote.place)
            // Opens a window of its own, which no sheet of the editor blocks.
            ProfileManagerButton().accessibilityIdentifier("startup.profiles")
            SettingsNote(DeviceLaunchNote.conditions)
        }
        Section("시작 설정") {
            ForEach(StartupChoice.editable) { choice in
                if let key = choice.key {
                    StartupValue(title: "\(choice.title) 자동 연결", key: key)
                } else {
                    LabeledContent(choice.title, value: "시작 설정에서 확인")
                }
            }
            openButton("시작 설정 열기…", .startup)
        }
    }

    @ViewBuilder private var connections: some View {
        Section("서비스") {
            HubServiceRow(service: .home, client: device.home, link: { $0.linkState }, open: { open(.home) })
            HubServiceRow(service: .discord, client: device.discord, link: { $0.linkState }, open: { open(.discord) })
            HubServiceRow(service: .obs, client: device.obs, link: { $0.linkState }, open: { open(.obs) })
            SettingsNote("창을 열어도 연결하거나 로그인하지 않습니다.")
        }
        Section("연결하는 세 가지 방법") {
            way("지금 연결", "연결 설정에서 버튼을 누를 때 연결합니다.")
            way("시작할 때 연결", "시작 설정에서 켠 서비스만 다음에 ColaDeck을 열 때 연결합니다.")
            way("자동 재연결", "연결한 뒤 끊기면 ColaDeck이 실행 중인 동안 다시 시도합니다. ‘연결 해제’를 누르면 멈춥니다.")
            Button("시작 항목 보기") { navigation.show(.startup) }
        }
    }

    private func open(_ service: LinkedService) { navigation.open(.connections(service), in: model) }

    private func way(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            SettingsNote(text)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Usage, permissions and import

    private var quota: some View {
        Section("표시할 계정과 출처") {
            SettingsNote("어느 계정을 보일지는 키에서, 그 계정의 값을 어디서 읽을지는 여기서 정합니다.")
            openButton("AI 사용량 설정 열기…", .quota)
            Button("키 배치로 가기") { close() }
        }
    }

    @ViewBuilder private var permissions: some View {
        Section("Mac이 잠겼을 때") {
            SettingsNote("잠금 화면에 보일 키와 실행할 입력을 정하고, 실제 동작 없이 미리 봅니다.")
            openButton("잠금 권한 열기…", .permissions)
            openButton("잠금 미리보기 열기…", .lockPreview)
        }
        Section("macOS 권한") {
            SettingsNote("ColaDeck은 이 권한을 직접 바꾸지 않습니다. 잠금 권한과는 별개입니다.")
            AccessibilitySettingsButton()
        }
    }

    @ViewBuilder private var importing: some View {
        Section("가져온 키 확인") {
            let keys = model.layout.unresolvedImports
            if keys.isEmpty, model.diagnostic == nil {
                SettingsNote("동작을 정해야 할 가져온 키가 없습니다.")
            } else {
                let counts = ImportCounts(keys, in: model.layout)
                if !keys.isEmpty {
                    LabeledContent("동작이 없는 키 \(counts.total)곳", value: counts.places)
                    SettingsNote(counts.reasons)
                }
                openButton("확인할 키 보기…", .importedKeys)
            }
        }
        Section("Elgato 프로필") {
            SettingsNote("프로필을 고르면 먼저 내용을 보여 줍니다. 적용하기 전에는 저장하거나 실행하지 않습니다.")
            openButton("Elgato 설정 가져오기…", .elgato)
            if model.hasUnsavedInput {
                SettingsNote("저장하지 않은 키가 있어 지금은 미리 볼 수만 있습니다. 가져오려면 먼저 저장하거나 되돌리세요.")
            }
            Button("키 배치로 가기") { close() }
        }
    }

    // MARK: First use

    @ViewBuilder private var firstUse: some View {
        // Only the first profile starts with examples.
        if model.grid == .mk2 { examples }
        firstUseSteps
    }

    private var examples: some View {
        Section("예시 키") {
            SettingsNote("새로 설치하면 \(FirstUseGuide.examples.joined(separator: "·")) 예시 키 \(FirstUseGuide.examples.count)개가 보입니다. 이름과 아이콘만 있고 할당된 동작이 없어 눌러도 실행되지 않습니다.")
            SettingsNote("이미 쓰던 배치는 바꾸지 않습니다. 아래 순서는 자유롭게 골라도 됩니다.")
        }
    }

    @ViewBuilder private var firstUseSteps: some View {
        Section("키 만들기") {
            SettingsNote("빈 칸이나 예시 키를 고르고 오른쪽 ‘입력’ 탭에서 동작을 정한 뒤 ‘추가’나 ‘저장’을 누르세요.")
            Button("키 배치로 가기") { close() }
        }
        Section("Elgato에서 옮기기 (선택)") {
            SettingsNote("쓰던 프로필을 미리 본 뒤 새 페이지로 가져옵니다.")
            openButton("Elgato 설정 가져오기…", .elgato)
        }
        Section("MK.2 연결하기") {
            LabeledContent("현재 상태", value: device.status)
            SettingsNote("Elgato 앱을 종료한 뒤 버튼을 누르세요. 안내를 보는 것만으로는 연결하지 않습니다.")
            if device.workspace.assignment(on: .mk2) == nil {
                SettingsNote(DeviceSettingsRow.unassignedNote(.mk2))
                ProfileManagerButton()
            }
            HStack {
                DeckUSBButton(device: device)
                Button("시작할 때 자동 연결…") { navigation.show(.startup) }
            }
        }
        Section("D200 연결하기") {
            SettingsNote("‘프로필 관리’에서 지정한 프로필을 씁니다. 15번 키는 D200에 표시하지 않고 격자 옆 보관함에서 편집합니다.")
            SettingsNote(D200Notice.modes)
            Button("D200 설정 보기") {
                deckKind = .d200
                navigation.show(.deck)
            }
        }
        Section("서비스 연결하기 (선택)") {
            SettingsNote("Home Assistant, Discord, OBS 동작을 쓸 때만 필요합니다.")
            Button("연결 항목 보기") { navigation.show(.connections) }
        }
        Section("안내") {
            Toggle("편집 화면에 처음 사용 안내 표시", isOn: Binding(
                get: { !hidesBanner }, set: { hidesBanner = !$0 }
            ))
            if !hidesBanner {
                Button("안내 건너뛰기") {
                    hidesBanner = true
                    close()
                }
            }
        }
    }
}

// MARK: - Rows

/// Shows a stored startup choice without a way to change it here.
private struct StartupValue: View {
    let title: String
    @AppStorage private var isOn: Bool

    init(title: String, key: String) {
        self.title = title
        _isOn = AppStorage(wrappedValue: false, key)
    }

    var body: some View { LabeledContent(title, value: isOn ? "켜짐" : "꺼짐") }
}

/// Observes only the client of one service.
@MainActor
private struct HubServiceRow<Client: ObservableObject>: View {
    let service: LinkedService
    @ObservedObject var client: Client
    let link: @MainActor (Client) -> LinkState
    let open: @MainActor () -> Void

    var body: some View {
        let state = link(client)
        HStack(spacing: 8) {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(state.color)
                .accessibilityHidden(true)
            Text(service.title)
            Text(state.title).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("연결 설정…") { open() }
                .accessibilityLabel("\(service.title) 연결 설정 열기")
        }
    }
}
