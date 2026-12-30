import DeckCore
import SwiftUI

// MARK: - Display rules

extension KeyDisplay {
    /// The accepted filter hours for an alert. There is no default; 0 marks a missing choice.
    static let alertHourRange = 1...99_999

    /// Stands in for the server of a draft started without a connection. Choosing a sensor replaces it,
    /// and a draft without a sensor cannot be saved, so it is never stored.
    static let unconnectedServer = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Whether the source and, for an hours alert, the threshold were chosen.
    var isReadyToSave: Bool {
        guard !entityID.isEmpty else { return false }
        return thresholdHours.map { Self.alertHourRange.contains($0) } ?? true
    }

    /// Compares everything except the permission to show the value while locked.
    func hasSameSource(as other: KeyDisplay) -> Bool {
        var first = self, second = other
        first.showLocked = false
        second.showLocked = false
        return first == second
    }

    /// This display with `entity` as its source, or nil if the entity has no fitting value.
    func reading(_ entity: HAEntity) -> KeyDisplay? {
        // A stored alert may have an hours sensor without a limit, but only the hours mode offers one.
        if kind == .filterAlert, thresholdHours == nil, !entity.id.hasPrefix("binary_sensor.") { return nil }
        let attributes: [String?]
        switch kind {
        case .temperature: attributes = [nil, "current_temperature"]
        case .humidity: attributes = [nil, "current_humidity"]
        case .sensor, .filterHours, .filterAlert: attributes = [nil]
        }
        for attribute in attributes {
            // A climate can declare units even when it supplies no current reading.
            if attribute == "current_temperature", entity.currentTemperature == nil { continue }
            if attribute == "current_humidity", entity.currentHumidity == nil { continue }
            var candidate = self
            candidate.entityID = entity.id
            candidate.attribute = attribute
            // The sensor may be chosen before the threshold is entered.
            if thresholdHours != nil { candidate.thresholdHours = Self.alertHourRange.lowerBound }
            guard candidate.accepts(entity) else { continue }
            candidate.thresholdHours = thresholdHours
            return candidate
        }
        return nil
    }

    /// The whole hours typed by the user, or 0 if the text is not an accepted number.
    static func alertHours(from text: String) -> Int {
        guard let hours = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              alertHourRange.contains(hours) else { return 0 }
        return hours
    }
}

extension DisplayKind {
    /// The name in the menu of things to show.
    var menuTitle: String {
        switch self {
        case .sensor: return "센서 값"
        case .temperature: return "실내 온도"
        case .humidity: return "실내 습도"
        case .filterHours: return "필터 사용 시간"
        case .filterAlert: return "필터 교체 알림"
        }
    }

    /// The title suggested for a blank key.
    var readoutTitle: String {
        switch self {
        case .sensor: return "센서"
        case .temperature: return "온도"
        case .humidity: return "습도"
        case .filterHours: return "필터 시간"
        case .filterAlert: return "필터 알림"
        }
    }

    /// Shown in the menu, and suggested as the alternative icon of a blank key.
    var readoutSymbol: String {
        switch self {
        case .sensor: return "gauge"
        case .temperature: return "thermometer.medium"
        case .humidity: return "humidity.fill"
        case .filterHours: return "clock.fill"
        case .filterAlert: return "bell.fill"
        }
    }
}

/// Where dynamic information comes from, as offered in the display tab.
enum DisplayInformation: CaseIterable, Hashable, Sendable {
    case homeAssistant, discord, obs, aiUsage, battery

    /// Nil for a static icon.
    init?(_ service: ServiceDisplay) {
        switch service {
        case .fixed: return nil
        case .microphone, .deafen: self = .discord
        case .recording, .replay: self = .obs
        case .claudeMax, .claudePro, .codex: self = .aiUsage
        }
    }

    var menuTitle: String {
        switch self {
        case .homeAssistant: return "Home Assistant"
        case .discord: return "Discord"
        case .obs: return "OBS"
        case .aiUsage: return "AI 사용량"
        case .battery: return "배터리"
        }
    }

    /// The states to choose from. The first one is the default.
    var services: [ServiceDisplay] {
        switch self {
        case .homeAssistant, .battery: return []
        case .discord: return [.microphone, .deafen]
        case .obs: return [.recording, .replay]
        case .aiUsage: return [.claudeMax, .claudePro, .codex]
        }
    }
}

extension ServiceDisplay {
    var editorTitle: String {
        switch self {
        case .fixed: return "정적 아이콘"
        case .microphone: return "마이크 상태"
        case .deafen: return "듣기 상태"
        case .recording: return "녹화 상태"
        case .replay: return "리플레이 버퍼 상태"
        case .claudeMax: return "Claude Max"
        case .claudePro: return "Claude Pro"
        case .codex: return "Codex"
        }
    }

    var editorSymbol: String {
        switch self {
        case .fixed: return "square.dashed"
        case .microphone: return "mic.fill"
        case .deafen: return "headphones"
        case .recording: return "record.circle"
        case .replay: return "arrow.triangle.2.circlepath"
        case .claudeMax, .claudePro, .codex: return "chart.bar.fill"
        }
    }
}

extension TileDraft {
    /// Nil for a static icon. Includes the state that older keys show because of their action.
    var displayInformation: DisplayInformation? {
        if battery?.icon == true { return .battery }
        if display != nil { return .homeAssistant }
        return effectiveService.flatMap { DisplayInformation($0) }
    }

    /// The state that belongs to what the key does.
    fileprivate var suggestedService: ServiceDisplay? {
        ServiceDisplay.suggested(for: action ?? longAction)
    }

    /// A key shows either a value or a service, so nothing chosen for the service stays behind.
    fileprivate mutating func showValue(_ value: KeyDisplay) {
        removeBatteryIcon()
        if display == nil { showStatus = true }
        display = value
        serviceDisplay = nil
        serviceLocked = false
    }
}

// MARK: - Edits

/// What an open search was started for. A choice made for anything else is dropped.
struct DisplayScope: Hashable, Sendable {
    let page: UUID
    let selection: Int
    let keyKind: KeyKind
    let display: KeyDisplay
    let server: UUID?
    let generation: UInt64
}

extension EditorModel {
    /// Changes what any key shows, and nothing that it does. The saved source comes back with its kind;
    /// otherwise one has to be chosen. Without `server`, stays with the server of the draft or folder.
    func chooseClimateReadout(_ kind: DisplayKind, server: UUID? = nil) {
        guard !readOnly, draft.display?.kind != kind,
              let server = server ?? draft.display?.serverID ?? layout.climateSource(page)?.serverID else { return }
        var updated = draft
        if selectedEntry == nil, kind != .sensor {
            // Replaces a title or icon only while it is still the one suggested here.
            if let previous = updated.display?.kind, previous != .sensor {
                updated.renew(from: FaceSuggestion(title: previous.readoutTitle, symbol: previous.readoutSymbol),
                              to: FaceSuggestion(title: kind.readoutTitle, symbol: kind.readoutSymbol))
            }
            updated.suggest(title: kind.readoutTitle, symbol: kind.readoutSymbol)
        }
        if let saved = selectedEntry?.display, saved.kind == kind {
            updated.showValue(saved)
        } else {
            updated.showValue(KeyDisplay(kind: kind, serverID: server, entityID: ""))
        }
        draft = updated
    }

    /// Removes only the Home Assistant value. A key with a Discord or OBS action may still show its state.
    func chooseStaticIcon() {
        guard !readOnly else { return }
        draft.display = nil
    }

    /// Keeps the chosen icon whatever the key does, now or later.
    func chooseStaticDisplay() {
        chooseServiceDisplay(.fixed)
    }

    /// Returns to the saved display, or waits for a sensor to be chosen from `server`.
    func chooseSensorDisplay(server: UUID?) {
        guard !readOnly, draft.display == nil else { return }
        var updated = draft
        if let saved = selectedEntry?.display {
            updated.showValue(saved)
        } else if let server {
            updated.showValue(KeyDisplay(kind: .sensor, serverID: server, entityID: ""))
        } else {
            return
        }
        draft = updated
    }

    /// Makes a static key dynamic: with what was saved, else the state of its own action, else a sensor.
    func chooseDynamicDisplay(server: UUID?) {
        guard !readOnly, draft.displayInformation == nil else { return }
        if selectedEntry?.battery?.icon == true { return chooseInformation(.battery, server: server) }
        if selectedEntry?.display == nil {
            if restoreSavedService() { return }
            if let service = draft.suggestedService { return chooseServiceDisplay(service) }
        }
        chooseSensorDisplay(server: server)
    }

    func chooseInformation(_ information: DisplayInformation, server: UUID?) {
        guard !readOnly, draft.displayInformation != information else { return }
        if information == .battery {
            draft.useBatteryIcon(savedTarget: selectedEntry?.battery?.target)
            return
        }
        if information == .homeAssistant { return chooseSensorDisplay(server: server) }
        guard let first = information.services.first, !restoreSavedService(from: information) else { return }
        let suggested = draft.suggestedService.flatMap { information.services.contains($0) ? $0 : nil }
        chooseServiceDisplay(suggested ?? first)
    }

    /// Brings back the saved service and its status line, but never the permission to show it while locked.
    private func restoreSavedService(from information: DisplayInformation? = nil) -> Bool {
        guard let entry = selectedEntry, entry.display == nil else { return false }
        let saved = TileDraft(entry: entry)
        var restored = draft
        restored.removeBatteryIcon()
        restored.display = nil
        restored.serviceDisplay = saved.serviceDisplay
        restored.serviceLocked = false
        restored.showStatus = saved.showStatus
        // An automatic state counts only while the action still leads to it.
        guard let service = restored.effectiveService, service == saved.effectiveService,
              information == nil || DisplayInformation(service) == information else { return false }
        draft = restored
        return true
    }

    func setDisplayShownWhileLocked(_ isShown: Bool) {
        guard !readOnly, draft.display?.isReadyToSave == true else { return }
        draft.display?.showLocked = isShown
    }

    /// Switches a filter alert between a signal sensor and a limit on an hours sensor.
    func setAlertUsesHours(_ usesHours: Bool) {
        guard !readOnly, var display = draft.display, display.kind == .filterAlert,
              (display.thresholdHours != nil) != usesHours else { return }
        display.entityID = ""
        display.thresholdHours = usesHours ? 0 : nil
        draft.display = display
    }

    func setAlertHours(_ hours: Int) {
        guard !readOnly, let display = draft.display, display.kind == .filterAlert,
              let current = display.thresholdHours, current != hours else { return }
        draft.display?.thresholdHours = hours
    }

    func displayScope(_ home: HomeAssistant) -> DisplayScope? {
        let draft = self.draft
        guard let display = draft.display else { return nil }
        return DisplayScope(page: page, selection: selection, keyKind: draft.kind, display: display,
                            server: home.serverID, generation: home.generation)
    }

    /// The draft's display with each matching entity as its source. Empty while offline.
    func displaySources(_ home: HomeAssistant, matching term: String) -> [KeyDisplay] {
        guard home.ready, let base = displayBase(home) else { return [] }
        return home.entities.compactMap { $0.matches(term) ? base.reading($0) : nil }
    }

    /// Returns false when the choice is stale, offline or not a fitting source.
    func chooseDisplaySource(_ id: String, scope: DisplayScope, home: HomeAssistant) -> Bool {
        guard !readOnly, scope == displayScope(home), home.ready, let entity = home.entity(id),
              let next = displayBase(home)?.reading(entity) else { return false }
        draft.display = next
        return draft.display?.hasSameSource(as: next) == true
    }

    /// A new source always comes from the connected server.
    private func displayBase(_ home: HomeAssistant) -> KeyDisplay? {
        guard var display = draft.display, let server = home.serverID else { return nil }
        display.serverID = server
        return display
    }
}

// MARK: - Inspector sections

private struct DisplayNote: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct DisplayLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

/// Chooses between the static icon and dynamic information, for any key.
struct DisplaySection: View {
    @ObservedObject var home: HomeAssistant
    /// Observed only by the readout of an AI usage display.
    let quota: QuotaCoordinator
    @ObservedObject var model: EditorModel
    /// What the key does, which this section never changes.
    let actionText: String

    /// Without a connection the unfinished draft still opens, to explain what is missing.
    private var server: UUID { home.serverID ?? KeyDisplay.unconnectedServer }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            DisplayLabel(text: "표시 방식")
            Picker("표시 방식", selection: Binding(
                get: { model.draft.displayInformation != nil }, set: { choose($0) }
            )) {
                Text("정적 아이콘").tag(false)
                Text("동적 아이콘").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if let information = model.draft.displayInformation {
                informationPicker(information)
                if information == .homeAssistant {
                    DisplayItemEditor(home: home, model: model)
                } else if information == .battery {
                    BatteryEditor(model: model, editsBackground: false)
                } else {
                    ServiceDisplayEditor(model: model, quota: quota, information: information)
                }
            }
            DisplayNote(text: "입력 · \(actionText)\n표시 방식을 바꿔도 동작은 그대로입니다.")
        }
    }

    private func informationPicker(_ current: DisplayInformation) -> some View {
        Picker("정보 종류", selection: Binding(
            get: { current }, set: { model.chooseInformation($0, server: server) }
        )) {
            ForEach(DisplayInformation.allCases, id: \.self) { item in
                Text(item.menuTitle).tag(item)
            }
        }
        .pickerStyle(.menu)
    }

    private func choose(_ dynamic: Bool) {
        if dynamic {
            model.chooseDynamicDisplay(server: server)
        } else {
            model.chooseStaticDisplay()
        }
    }
}

// MARK: Discord and OBS states, AI usage

/// Which state to show, with its status line or usage and lock permission. Never changes what the key does.
private struct ServiceDisplayEditor: View {
    @ObservedObject var model: EditorModel
    let quota: QuotaCoordinator
    let information: DisplayInformation

    /// Older keys show the state of their action without a choice.
    private var isAutomatic: Bool { model.draft.serviceDisplay == nil }
    private var isHidden: Bool { model.draft.kind == .regular && !model.draft.visible }
    private var hasSecondLine: Bool { !model.draft.trimmedSubtitle.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            itemPicker
            if let target = model.draft.effectiveService?.quotaTarget {
                if !model.isStorage(model.selection) {
                    QuotaReadout(monitor: quota, target: target, isHidden: model.preview && !model.draft.serviceLocked)
                }
            } else {
                statusToggle
            }
            lockToggle
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var itemPicker: some View {
        Picker("표시 항목", selection: Binding(
            get: { model.draft.serviceDisplay },
            set: { if let service = $0 { model.chooseServiceDisplay(service) } }
        )) {
            if isAutomatic, let service = model.draft.effectiveService {
                Label("자동 · \(service.editorTitle)", systemImage: service.editorSymbol)
                    .tag(nil as ServiceDisplay?)
            }
            ForEach(information.services, id: \.self) { service in
                Label(service.editorTitle, systemImage: service.editorSymbol).tag(Optional(service))
            }
        }
        .pickerStyle(.menu)
    }

    private var statusToggle: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("평소 상태 문구 표시", isOn: $model.draft.showStatus)
                .toggleStyle(.checkbox)
                .disabled(hasSecondLine)
            DisplayNote(text: hasSecondLine
                ? "둘째 줄을 쓰는 동안에는 평소 상태 문구를 숨깁니다. 경고는 계속 표시합니다."
                : "꺼도 아이콘이나 색으로 상태를 알리고, 경고는 계속 표시합니다.")
        }
    }

    private var lockToggle: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("잠금 중 상태 표시", isOn: Binding(
                get: { model.draft.serviceLocked }, set: { model.setServiceLocked($0) }
            ))
            .disabled(isHidden || isAutomatic)
            DisplayNote(text: lockText)
        }
    }

    private var lockText: String {
        if isAutomatic, information == .aiUsage {
            return "자동 표시는 잠금 중에 보이지 않습니다. 허용하려면 ‘표시 항목’을 직접 고르세요."
        }
        if isAutomatic { return "자동 표시는 기존 잠금 권한을 따릅니다. 따로 허용하려면 ‘표시 항목’을 직접 고르세요." }
        if isHidden { return "‘잠금 중 표시’를 먼저 켜세요." }
        return "켜면 잠금 중에도 누구나 이 상태를 볼 수 있습니다. 잠금 중 제어 권한은 바뀌지 않습니다."
    }
}

// MARK: Home Assistant values

/// What to show, where it comes from and, for an alert, when it is due.
private struct DisplayItemEditor: View {
    @ObservedObject var home: HomeAssistant
    @ObservedObject var model: EditorModel

    private var kind: DisplayKind { model.draft.display?.kind ?? .sensor }
    private var usesHours: Bool { model.draft.display?.thresholdHours != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("표시 항목", selection: Binding(
                get: { kind }, set: { model.chooseClimateReadout($0, server: home.serverID) }
            )) {
                ForEach(DisplayKind.allCases, id: \.self) {
                    Label($0.menuTitle, systemImage: $0.readoutSymbol).tag($0)
                }
            }
            .pickerStyle(.menu)
            if kind == .filterAlert { alertBasis }
            DisplaySourceEditor(home: home, model: model)
            if usesHours {
                AlertHoursField(model: model).id("\(model.page)/\(model.selection)")
            }
        }
    }

    private var alertBasis: some View {
        Picker("알림 기준", selection: Binding(get: { usesHours }, set: { model.setAlertUsesHours($0) })) {
            Text("교체 신호").tag(false)
            Text("사용 시간").tag(true)
        }
        .pickerStyle(.segmented)
    }
}

private struct AlertHoursField: View {
    @ObservedObject var model: EditorModel
    @State private var text: String

    init(model: EditorModel) {
        self.model = model
        _text = State(initialValue: Self.text(model.draft.display?.thresholdHours))
    }

    private var hours: Int? { model.draft.display?.thresholdHours }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                let scope = model.modeScope
                TextField("기준 시간", text: Binding(get: { text }, set: { new in
                    guard model.modeScope == scope, new != text else { return }
                    text = new
                    model.setAlertHours(KeyDisplay.alertHours(from: new))
                }))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                Text("시간 이상이면 알림")
            }
            if KeyDisplay.alertHours(from: text) == 0 {
                DisplayNote(text: "1~99999 사이의 시간을 숫자로 입력하세요.", color: .orange)
            }
        }
        // Follows a revert, but never rewrites what is being typed.
        .onChange(of: hours) { _, new in
            if KeyDisplay.alertHours(from: text) != new ?? 0 { text = Self.text(new) }
        }
    }

    private static func text(_ hours: Int?) -> String {
        guard let hours, hours > 0 else { return "" }
        return String(hours)
    }
}

/// The source, current value and lock permission of the draft's display.
@MainActor
private struct DisplaySourceEditor: View {
    private struct Request: Identifiable {
        let id = UUID()
        let scope: DisplayScope
    }

    @ObservedObject var home: HomeAssistant
    @ObservedObject var model: EditorModel
    @State private var request: Request?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let display = model.draft.display {
                sourceButton(display)
                notes(display)
                if display.isReadyToSave {
                    LabeledContent("현재 표시") { Text(value(display)).lineLimit(1) }
                }
                lockToggle(display)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: model.displayScope(home)) { request = nil }
        .sheet(item: $request) { sheet($0) }
    }

    private func sourceButton(_ display: KeyDisplay) -> some View {
        let title = sourceName(display)
        return Button {
            request = model.displayScope(home).map { Request(scope: $0) }
        } label: {
            HStack {
                Text(title).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel("센서")
        .accessibilityValue(title)
    }

    /// Entity IDs from another server must not be looked up in this one.
    private func sourceName(_ display: KeyDisplay) -> String {
        guard !display.entityID.isEmpty else { return "센서 선택" }
        guard display.serverID == home.serverID else { return display.entityID }
        return home.entity(display.entityID)?.name ?? display.entityID
    }

    @ViewBuilder private func notes(_ display: KeyDisplay) -> some View {
        let isUnchosen = display.entityID.isEmpty
        if isUnchosen, home.serverID == nil {
            DisplayNote(text: "Home Assistant에 연결되지 않아 센서를 고를 수 없습니다. "
                + "‘설정 > 연결 설정’에서 연결한 뒤 센서를 골라야 저장할 수 있습니다.", color: .orange)
        } else if !isUnchosen, home.serverID != nil, display.serverID != home.serverID {
            DisplayNote(text: "이전 서버의 센서입니다. 다시 선택하세요.", color: .orange)
        } else if !home.ready {
            DisplayNote(text: "오프라인: 연결 후 센서를 선택할 수 있습니다.", color: .orange)
        } else if isUnchosen {
            DisplayNote(text: "센서를 골라야 저장할 수 있습니다.", color: .orange)
        }
    }

    private func value(_ display: KeyDisplay) -> String {
        if model.isStorage(model.selection) { return "보관함" }
        return model.preview && !display.showLocked ? "잠금 중 숨김" : home.displayText(display)
    }

    @ViewBuilder private func lockToggle(_ display: KeyDisplay) -> some View {
        let isHidden = model.draft.kind == .regular && !model.draft.visible
        Toggle("잠금 중 동적 정보 표시", isOn: Binding(
            get: { model.draft.display?.showLocked == true },
            set: { model.setDisplayShownWhileLocked($0) }
        ))
        .disabled(isHidden || !display.isReadyToSave)
        DisplayNote(text: isHidden ? "‘잠금 중 표시’를 먼저 켜세요."
            : "끄면 잠금 중에는 동적 정보를 숨깁니다. 센서나 기준을 바꾸면 다시 꺼집니다.")
    }

    private func sheet(_ request: Request) -> some View {
        let display = request.scope.display
        return DisplaySourcePicker(
            home: home,
            title: "\(display.kind.menuTitle) 선택",
            hint: Self.hint(display),
            selectedID: display.serverID == home.serverID ? display.entityID : nil,
            find: { model.displaySources(home, matching: $0) },
            onPick: { id in
                let accepted = model.chooseDisplaySource(id, scope: request.scope, home: home)
                if accepted { self.request = nil }
                return accepted
            },
            onClose: { self.request = nil }
        )
    }

    private static func hint(_ display: KeyDisplay) -> String {
        switch display.kind {
        case .sensor: return "값을 표시할 수 있는 센서만 보입니다."
        case .temperature: return "온도 센서와 현재 온도를 알려 주는 에어컨만 보입니다."
        case .humidity: return "습도 센서와 현재 습도를 알려 주는 에어컨만 보입니다."
        case .filterHours: return "시간 단위 센서만 보입니다. 필터 사용 시간인지 확인하세요."
        case .filterAlert:
            return display.thresholdHours == nil
                ? "켜짐·꺼짐 센서만 보입니다. 켜지면 교체가 필요한 신호인지 확인하세요."
                : "시간 단위 센서만 보입니다. 필터 사용 시간인지 확인하세요."
        }
    }
}

// MARK: - Source search

/// Caches the matching sources only; visible rows read live values.
@MainActor
private struct DisplaySourcePicker: View {
    @ObservedObject var home: HomeAssistant
    let title: String
    let hint: String
    let selectedID: String?
    let find: (String) -> [KeyDisplay]
    let onPick: (String) -> Bool
    let onClose: () -> Void
    @State private var query = ""
    @State private var applied: String?
    @State private var results: [KeyDisplay] = []
    @State private var highlight: String?
    @State private var failed = false
    @FocusState private var searching: Bool

    private struct Key: Hashable {
        let term: String
        let generation: UInt64
        let ready: Bool
        let revision: UInt64
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var key: Key {
        Key(term: term, generation: home.generation, ready: home.ready, revision: home.catalogRevision)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.title2.bold())
                Spacer()
                Button("닫기", action: onClose).keyboardShortcut(.cancelAction)
            }
            TextField("이름, ID로 검색", text: $query)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($searching)
                .onSubmit(submit)
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
            DisplayNote(text: hint)
            if failed {
                DisplayNote(text: "이 센서는 선택할 수 없습니다. 연결 상태를 확인하세요.", color: .red)
            }
            list.frame(maxWidth: .infinity, maxHeight: .infinity)
            DisplayNote(text: "\(results.count)개 · ↑↓ 이동 · Return 선택 · Esc 닫기")
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 640, minHeight: 440, idealHeight: 560)
        .onAppear { searching = true }
        .task(id: key) {
            if let applied, applied != term {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            refresh()
        }
    }

    @ViewBuilder private var list: some View {
        if !home.ready {
            ContentUnavailableView("오프라인", systemImage: "wifi.slash",
                                   description: Text("연결 후 선택할 수 있습니다."))
        } else if applied != nil && results.isEmpty {
            ContentUnavailableView("맞는 센서 없음", systemImage: "magnifyingglass",
                                   description: Text(term.isEmpty ? hint : "다른 이름이나 ID로 검색하세요."))
        } else {
            ScrollViewReader { proxy in
                List(results, id: \.entityID, selection: $highlight) { row($0) }
                    .onKeyPress(.return) { submit(); return .handled }
                    .onChange(of: highlight) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
    }

    private func row(_ source: KeyDisplay) -> some View {
        let id = source.entityID
        let item = home.entity(id)
        return Button { choose(id) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item?.name ?? "찾을 수 없는 항목").lineLimit(1)
                    Text(id)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Text(value(source, item)).lineLimit(1)
                Image(systemName: "checkmark").opacity(id == selectedID ? 1 : 0).accessibilityHidden(true)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(item == nil)
        .accessibilityAddTraits(id == selectedID ? .isSelected : [])
    }

    /// An alert row shows the sensor's own state, because its threshold may still be missing.
    private func value(_ source: KeyDisplay, _ item: HAEntity?) -> String {
        guard let item else { return "—" }
        return source.attribute == nil ? item.displayState : home.displayText(source)
    }

    private func refresh() {
        let term = self.term
        let changed = applied != term
        results = find(term)
        if changed {
            highlight = term.isEmpty ? nil : results.first?.entityID
        } else if let id = highlight, !results.contains(where: { $0.entityID == id }) {
            highlight = nil // Return must not pick another sensor because the list changed.
        }
        applied = term
        failed = false
    }

    /// If typing outran the search, the first Return only shows the new results.
    private func submit() {
        guard applied == term else { refresh(); return }
        if let highlight { choose(highlight) }
    }

    private func choose(_ id: String) {
        guard applied == term else { refresh(); return }
        failed = !onPick(id)
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        guard !results.isEmpty else { return .ignored }
        let index = highlight.flatMap { id in results.firstIndex { $0.entityID == id } }
        highlight = results[index.map { min(max($0 + delta, 0), results.count - 1) } ?? 0].entityID
        return .handled
    }
}
