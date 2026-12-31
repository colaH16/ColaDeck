import DeckCore
import SwiftUI

extension FaceSuggestion {
    static func device(_ id: String, title: String?) -> FaceSuggestion {
        FaceSuggestion(title: title, symbol: haSymbol(id))
    }
}

extension TileDraft {
    /// Names a new key after the entity picked for `next`, before that is bound. Titles and icons are
    /// replaced only if blank or left over from the replaced entity, and a Discord or OBS state that
    /// stays on the key keeps them. `oldTitle` is nil if the name of the replaced entity is unknown.
    mutating func suggestHA(_ id: String, title newTitle: String, for next: KeyAction,
                            replacing oldID: String?, oldTitle: String?) {
        if let oldID, followsState(of: next) {
            renew(from: .device(oldID, title: oldTitle), to: .device(id, title: newTitle))
        }
        suggest(title: newTitle, symbol: haSymbol(id))
    }
}

extension HAPower {
    /// The same command as a step of a multi action, which also names it.
    var multiPower: MultiPower {
        switch self {
        case .on: .on
        case .off: .off
        case .toggle: .toggle
        }
    }
    var title: String { multiPower.multiTitle }

    /// When a press sends nothing. A toggle always has something to do.
    var idleNote: String? {
        switch self {
        case .on: "이미 켜져 있으면 요청을 보내지 않습니다."
        case .off: "이미 꺼져 있으면 요청을 보내지 않습니다."
        case .toggle: nil
        }
    }
}

extension HABinding {
    /// Names a fixed direction. Nil for a toggle and for entities that only show their state.
    var fixedPowerTitle: String? { canTogglePower && power != .toggle ? power.title : nil }

    /// Another entity for the same gesture. It keeps the direction if it has power, but no permission.
    static func picked(_ entityID: String, on server: UUID, replacing old: HABinding?) -> HABinding {
        var next = HABinding(serverID: server, entityID: entityID)
        if next.canTogglePower, let old { next.power = old.power }
        return next
    }
}

extension TileDraft {
    /// Changes only what one gesture does to its device. Permissions and the other gesture stay.
    mutating func setPower(_ power: HAPower, longPress: Bool) {
        guard case .ha(var binding)? = boundAction(longPress: longPress), binding.canTogglePower,
              binding.power != power else { return }
        binding.power = power
        if longPress { longAction = .ha(binding) } else { action = .ha(binding) }
    }
}

/// Edits the Home Assistant action of one slot of the selected key: tap or long press.
/// Inside a preset folder, the tap slot can also run a scene or script of that climate.
@MainActor
struct HAEditor: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var home: HomeAssistant
    let longPress: Bool
    @State private var request: Request?

    init(model: EditorModel, home: HomeAssistant, longPress: Bool) {
        self.model = model
        self.home = home
        self.longPress = longPress
    }

    private enum Slot: Hashable, Sendable {
        case empty, other
        case device(server: UUID, id: String)
        case preset(server: UUID, climate: String, id: String)
    }
    /// Captured at render time, so late callbacks cannot edit another key, slot, device or connection.
    private struct Scope: Hashable, Sendable {
        let page: UUID, selection: Int, longPress: Bool, slot: Slot
        let server: UUID?, generation: UInt64
        let sourceServer: UUID?, sourceClimate: String?
    }
    private enum Target { case device, preset }
    /// An open search sheet.
    private struct Request: Identifiable {
        let id = UUID(), scope: Scope, target: Target
    }

    /// Includes the tap built into folder and page keys, so that they do not look unassigned.
    private var action: KeyAction? { model.draft.shownAction(longPress: longPress) }
    private var binding: HABinding? {
        if case .ha(let binding)? = action { binding } else { nil }
    }
    private var preset: ClimatePreset? {
        if !longPress, case .preset(let preset)? = action { preset } else { nil }
    }
    /// The climate of the preset folder being edited.
    private var source: HABinding? { longPress ? nil : model.layout.climateSource(model.page) }
    private var current: HABinding? {
        guard let binding, binding.serverID == home.serverID else { return nil }
        return binding
    }
    private var slot: Slot {
        switch action {
        case nil: .empty
        case .ha(let binding)?: .device(server: binding.serverID, id: binding.entityID)
        case .preset(let preset)?:
            .preset(server: preset.serverID, climate: preset.climateID, id: preset.item.entityID)
        default: .other
        }
    }
    private var scope: Scope {
        let source = self.source
        return Scope(page: model.page, selection: model.selection, longPress: longPress, slot: slot,
                     server: home.serverID, generation: home.generation,
                     sourceServer: source?.serverID, sourceClimate: source?.entityID)
    }
    /// A temporary Discord hold uses the whole press, so it cannot have a long action.
    private var isBlocked: Bool { longPress && model.draft.discord?.action.temporary == true }
    /// A stored key is on no device. Its target can be edited, but its live state is not shown.
    private var isStored: Bool { model.isStorage(model.selection) }

    var body: some View {
        let scope = self.scope
        VStack(alignment: .leading, spacing: 10) {
            if isBlocked {
                note("누르는 동안만 작동하는 Discord 키에는 길게 누르기를 지정할 수 없습니다.")
            } else {
                if preset != nil || (source != nil && action == nil) { presetSection(scope) }
                if preset == nil { deviceSection(scope) }
                if !home.ready { note("오프라인: 연결 후 기기를 선택할 수 있습니다.", .orange) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(scope)
        .onChange(of: scope) { request = nil }
        // Only the name matters here, so a state change must not count as one.
        .onChange(of: assigned.map { [$0.id, $0.name] }, initial: true) { if let assigned { remember(assigned) } }
        .sheet(item: $request) { sheet($0) }
    }

    /// The live entity of this slot. The suggestion next to this editor needs its name.
    private var assigned: HAEntity? {
        let id = preset.flatMap { $0.serverID == home.serverID ? $0.item.entityID : nil } ?? current?.entityID
        return id.flatMap { home.entity($0) }
    }

    private func remember(_ item: HAEntity) {
        guard let server = home.serverID, !isBlank(item.name) else { return }
        model.rememberTitle(autoName(item), of: item.id, on: server)
    }

    // MARK: - Sections

    @ViewBuilder private func deviceSection(_ scope: Scope) -> some View {
        Text("Home Assistant").font(.headline)
        openButton(binding == nil ? "기기 선택" : current.map { name($0.entityID) } ?? "다시 선택 필요",
                   label: longPress ? "길게 누르기 기기" : "기기", Request(scope: scope, target: .device))
        if let ha = current {
            if !isStored { stateRow(ha.entityID) }
            if haDomain(ha.entityID) == "switch" { note(haSwitchWarning, .orange) }
            if ha.canTogglePower {
                powerPicker(scope, ha)
                Toggle("잠금 중 제어 허용", isOn: Binding(
                    get: { model.draft.visible && current?.controlLocked == true },
                    set: { setDeviceLocked(scope, $0) }
                )).disabled(!model.draft.visible)
                if !model.draft.visible { note("‘잠금 중 표시’를 먼저 켜세요.") }
                if !longPress && haDomain(ha.entityID) == "climate" {
                    note("제어를 허용하면 이 키로 여는 같은 에어컨의 프리셋 폴더도 잠금 중에 열 수 있습니다.")
                }
            } else {
                note("상태만 표시합니다. 이 키를 눌러도 기기는 작동하지 않습니다.")
            }
        } else if binding != nil {
            note(home.serverID == nil ? "서버에 연결되지 않아 편집할 수 없습니다."
                : "이전 서버의 기기입니다. 다시 선택하세요.", .orange)
        }
    }

    @ViewBuilder private func powerPicker(_ scope: Scope, _ ha: HABinding) -> some View {
        Picker("전원", selection: Binding(
            get: { current?.power ?? ha.power }, set: { setPower(scope, $0) }
        )) {
            ForEach(HAPower.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel(longPress ? "길게 누르기 전원 동작" : "짧게 누르기 전원 동작")
        .accessibilityValue(ha.power.title)
        if let text = ha.power.idleNote { note(text) }
    }

    @ViewBuilder private func presetSection(_ scope: Scope) -> some View {
        Text("에어컨 프리셋").font(.headline)
        openButton(preset.map { presetName($0) } ?? "장면·스크립트 선택",
                   label: "프리셋", Request(scope: scope, target: .preset))
        note("장면·스크립트는 다른 기기도 조작할 수 있습니다.", .orange)
        if let source, source.serverID != home.serverID {
            note(home.serverID == nil ? "서버에 연결되지 않아 프리셋을 선택할 수 없습니다."
                : "다른 서버의 에어컨 폴더입니다. 원래 서버에 연결해야 프리셋을 선택할 수 있습니다.", .orange)
        }
        if let preset {
            if belongs(preset) {
                if !isStored && preset.serverID == home.serverID { stateRow(preset.item.entityID) }
                Toggle("잠금 중 제어 허용", isOn: Binding(
                    get: { model.draft.visible && self.preset?.item.controlLocked == true },
                    set: { setPresetLocked(scope, $0) }
                )).disabled(!model.draft.visible)
                note(model.draft.visible
                    ? "잠금 중에는 제어를 허용한 같은 에어컨 키로만 이 폴더를 열 수 있습니다."
                    : "‘잠금 중 표시’를 먼저 켜세요.")
            } else {
                note("이 폴더의 에어컨과 맞지 않는 프리셋입니다. 다시 선택하거나 할당을 해제하세요.", .red)
            }
        }
    }

    private func sheet(_ request: Request) -> some View {
        let isPreset = request.target == .preset
        return HAEntityPicker(
            home: home,
            title: isPreset ? "프리셋 선택" : longPress ? "길게 누르기 기기 선택" : "기기 선택",
            filter: isPreset ? .presets : longPress ? .controllable : .all,
            selectedID: isPreset ? preset.flatMap { belongs($0) ? $0.item.entityID : nil } : current?.entityID,
            canClear: isPreset ? preset != nil : binding != nil,
            onPick: { id in
                let accepted = isPreset ? selectPreset(request.scope, id) : select(request.scope, id)
                if accepted { self.request = nil }
                return accepted
            },
            onClear: {
                clear(request)
                self.request = nil
            },
            onClose: { self.request = nil }
        )
    }
    private func openButton(_ title: String, label: String, _ next: Request) -> some View {
        Button { request = next } label: {
            HStack {
                Text(title).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            }
        }.accessibilityLabel(label).accessibilityValue(title)
    }
    private func stateRow(_ id: String) -> some View {
        let (text, color) = status(id)
        return Label(text, systemImage: "circle.fill").font(.caption.weight(.medium)).foregroundStyle(color)
            .lineLimit(2).accessibilityLabel("상태: \(text)")
    }
    private func note(_ text: String, _ color: Color = .secondary) -> some View {
        Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
    private func status(_ id: String) -> (String, Color) {
        guard home.ready else { return ("오프라인", .orange) }
        guard let item = home.entity(id) else { return ("기기를 찾을 수 없음", .red) }
        switch (haDomain(id), item.state) {
        case (_, "unavailable"): return ("기기 오프라인", .orange)
        case ("scene", _) where preset != nil: return ("실행 가능", .secondary)
        case (_, "unknown"): return ("상태 알 수 없음", .orange)
        case ("script", "on"): return ("실행 중", .green)
        case ("script", "off"): return ("대기 중", .secondary)
        case ("climate", let mode) where mode.hasPrefix("heat"): return (item.displayState, .orange)
        case ("climate", let mode) where mode != "off": return (item.displayState, .green)
        case (_, "on"): return (item.displayState, .green)
        default: return (item.displayState, .secondary)
        }
    }

    // MARK: - Names

    private func name(_ id: String) -> String {
        // Without a state row to say "offline", a stored key keeps its last known name.
        if isStored, !home.ready, let server = home.serverID, let title = model.entityTitle(of: id, on: server) {
            return title
        }
        return home.entity(id)?.name ?? "찾을 수 없는 항목"
    }
    /// Entity IDs from another server must not be looked up in this one.
    private func presetName(_ preset: ClimatePreset) -> String {
        home.ready && preset.serverID == home.serverID ? name(preset.item.entityID) : preset.item.title
    }
    private func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func autoName(_ item: HAEntity) -> String {
        let title = String(item.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "이름 없음" : title
    }
    /// The title an entity of the current server was given when it was picked.
    private func autoName(_ id: String?) -> String? { id.flatMap { home.entity($0) }.map { autoName($0) } }

    // MARK: - Edits

    /// Whether late input for `scope` may still change the slot.
    private func accepts(_ scope: Scope) -> Bool {
        scope == self.scope && !model.readOnly && model.draft.kind != .back && !isBlocked
    }
    private func belongs(_ preset: ClimatePreset) -> Bool {
        guard let source else { return false }
        return preset.serverID == source.serverID && preset.climateID == source.entityID
    }

    /// Returns false when the choice is stale, offline or rejected by DeckCore validation.
    private func select(_ scope: Scope, _ id: String) -> Bool {
        guard accepts(scope), home.ready, let server = home.serverID, let item = home.entity(id),
              !longPress || item.canTogglePower else { return false }
        if current?.entityID == id { return true }
        let next = HABinding.picked(id, on: server, replacing: binding)
        guard (try? next.validate(visible: false)) != nil else { return false }
        remember(item)
        var draft = model.draft
        draft.becomeRegular()
        if longPress {
            // Title, icon and visibility belong to the whole key, so an existing tap action keeps them.
            if draft.action == nil {
                draft.suggestHA(id, title: autoName(item), for: .ha(next),
                                replacing: binding?.entityID, oldTitle: autoName(current?.entityID))
            } else {
                draft.suggestTitle(autoName(item))
            }
            draft.bind(.ha(next), longPress: true)
        } else {
            draft.suggestHA(id, title: autoName(item), for: .ha(next),
                            replacing: binding?.entityID, oldTitle: autoName(current?.entityID))
            dropClimateLink(from: &draft, old: binding, next: next)
            hide(&draft)
            draft.action = .ha(next)
        }
        model.draft = draft
        return true
    }
    private func selectPreset(_ scope: Scope, _ id: String) -> Bool {
        guard accepts(scope), home.ready, let source, source.serverID == home.serverID,
              let item = home.entity(id), item.canRunAsPreset else { return false }
        let old = preset
        if let old, belongs(old), old.item.entityID == id { return true }
        remember(item)
        var draft = model.draft
        draft.becomeRegular()
        let oldID = old.flatMap { $0.serverID == home.serverID ? $0.item.entityID : nil }
        var next = ClimatePreset(serverID: source.serverID, climateID: source.entityID,
                                 item: HAPreset(entityID: id, title: draft.trimmedTitle))
        draft.suggestHA(id, title: autoName(item), for: .preset(next),
                        replacing: old?.item.entityID, oldTitle: autoName(oldID))
        next.item.title = isBlank(draft.title) ? autoName(item) : draft.trimmedTitle
        hide(&draft)
        draft.action = .preset(next)
        model.draft = draft
        return true
    }
    private func clear(_ request: Request) {
        guard accepts(request.scope), request.target == .preset ? preset != nil : binding != nil else { return }
        var draft = model.draft
        draft.bind(nil, longPress: longPress)
        model.draft = draft
    }
    private func setPower(_ scope: Scope, _ power: HAPower) {
        guard accepts(scope), current != nil else { return }
        var draft = model.draft
        draft.setPower(power, longPress: longPress)
        if draft != model.draft { model.draft = draft }
    }
    private func setDeviceLocked(_ scope: Scope, _ on: Bool) {
        guard accepts(scope), var ha = current else { return }
        ha.controlLocked = on && model.draft.visible && ha.canTogglePower
        guard ha != binding else { return }
        if longPress { model.draft.longAction = .ha(ha) } else { model.draft.action = .ha(ha) }
    }
    private func setPresetLocked(_ scope: Scope, _ on: Bool) {
        guard accepts(scope), var next = preset, belongs(next) else { return }
        var draft = model.draft
        if !isBlank(draft.title) { next.item.title = draft.trimmedTitle }
        next.item.visible = draft.visible
        next.item.controlLocked = on && draft.visible
        guard next != preset else { return }
        draft.action = .preset(next)
        model.draft = draft
    }

    /// Hides the key while locked, and drops the locked permissions of the long action that need it visible.
    private func hide(_ draft: inout TileDraft) {
        draft.visible = false
        switch draft.longAction {
        case .ha(var binding)?:
            binding.controlLocked = false
            draft.longAction = .ha(binding)
        case .discord(var binding)?:
            binding.muteWhileLocked = false
            draft.longAction = .discord(binding)
        default:
            break
        }
    }
    /// Unlinks a preset folder that belongs to the replaced climate, or to a climate other than the
    /// new one. Any other long action is left alone. The folder itself is kept.
    private func dropClimateLink(from draft: inout TileDraft, old: HABinding?, next: HABinding) {
        guard case .folder(let id)? = draft.longAction, let source = model.layout.climateSource(id) else { return }
        func isSource(_ binding: HABinding) -> Bool {
            binding.serverID == source.serverID && binding.entityID == source.entityID
        }
        guard !isSource(next) else { return }
        if haDomain(next.entityID) == "climate" || old.map({ isSource($0) }) == true { draft.longAction = nil }
    }
}

/// Caches matching IDs only; visible rows read live values through the O(1) lookup.
@MainActor
private struct HAEntityPicker: View {
    enum Filter {
        case all, controllable, presets

        func allows(_ item: HAEntity) -> Bool {
            switch self {
            case .all: true
            case .controllable: item.canTogglePower
            case .presets: item.canRunAsPreset
            }
        }
    }

    @ObservedObject var home: HomeAssistant
    let title: String, filter: Filter, selectedID: String?, canClear: Bool
    let onPick: (String) -> Bool
    let onClear: () -> Void
    let onClose: () -> Void
    @State private var query = ""
    @State private var applied: String?
    @State private var results: [String] = []
    @State private var highlight: String?
    @State private var failed = false
    @FocusState private var searching: Bool

    private struct Key: Hashable { let term: String, generation: UInt64, ready: Bool, revision: UInt64 }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var key: Key {
        Key(term: term, generation: home.generation, ready: home.ready, revision: home.catalogRevision)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.title2.bold())
                Spacer()
                Button("할당 해제", role: .destructive, action: onClear).disabled(!canClear)
                Button("닫기", action: onClose).keyboardShortcut(.cancelAction)
            }
            TextField("이름, ID로 검색", text: $query)
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($searching)
                .onSubmit(submit)
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
            Text(filter == .presets ? "장면·스크립트는 다른 기기도 조작할 수 있습니다." : haSwitchWarning)
                .font(.caption).foregroundStyle(.orange)
            if failed { Text("이 항목은 선택할 수 없습니다. 연결 상태를 확인하세요.").font(.caption).foregroundStyle(.red) }
            list.frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("\(results.count)개 · ↑↓ 이동 · Return 선택 · Esc 닫기").font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 520, idealHeight: 680)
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
            ContentUnavailableView("오프라인", systemImage: "wifi.slash", description: Text("연결 후 선택할 수 있습니다."))
        } else if applied != nil && results.isEmpty {
            ContentUnavailableView("항목 없음", systemImage: "magnifyingglass", description: Text("다른 이름이나 ID로 검색하세요."))
        } else {
            ScrollViewReader { proxy in
                List(results, id: \.self, selection: $highlight) { row($0) }
                    .onKeyPress(.return) { submit(); return .handled }
                    .onChange(of: highlight) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
    }
    private func row(_ id: String) -> some View {
        let item = home.entity(id)
        let active = filter == .presets ? item?.canRunAsPreset == true : item?.canTogglePower == true
        return Button { choose(id) } label: {
            HStack(spacing: 12) {
                Image(systemName: haSymbol(id)).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item?.name ?? "찾을 수 없는 항목").lineLimit(1)
                    Text(id).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(item?.displayState ?? "—").lineLimit(1)
                    Text("\(haDomainName(id)) · \(active ? (filter == .presets ? "실행 가능" : "제어 가능") : "상태 전용")")
                        .font(.caption).foregroundStyle(active ? Color.green : Color.secondary)
                }
                Image(systemName: "checkmark").opacity(id == selectedID ? 1 : 0).accessibilityHidden(true)
            }.padding(.vertical, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(item == nil)
        .accessibilityAddTraits(id == selectedID ? .isSelected : [])
    }

    private func refresh() {
        let term = self.term, changed = applied != term
        results = home.ready ? home.entities.compactMap { item in
            guard filter.allows(item), term.isEmpty || item.matches(term) else { return nil }
            return item.id
        } : []
        if changed || highlight.map({ !results.contains($0) }) == true {
            highlight = term.isEmpty ? nil : results.first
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
        guard term == applied, let item = home.entity(id), item.matches(term) else { refresh(); return }
        failed = !onPick(id)
    }
    private func move(_ delta: Int) -> KeyPress.Result {
        guard !results.isEmpty else { return .ignored }
        let index = highlight.flatMap { results.firstIndex(of: $0) }
        highlight = results[index.map { min(max($0 + delta, 0), results.count - 1) } ?? 0]
        return .handled
    }
}

private let haSwitchWarning = "스위치는 콘센트 외에 실제로 다른 기기를 조작할 수 있습니다. 연결된 기기를 확인하세요."
private func haDomain(_ id: String) -> String { String(id.prefix { $0 != "." }) }
private func haDomainName(_ id: String) -> String {
    let domain = haDomain(id)
    let names = ["climate": "에어컨·난방", "fan": "팬", "light": "조명", "switch": "스위치·콘센트", "sensor": "센서",
                 "binary_sensor": "감지 센서", "scene": "장면", "script": "스크립트", "lock": "잠금장치", "cover": "커버",
                 "camera": "카메라", "media_player": "미디어", "person": "사람", "weather": "날씨", "automation": "자동화"]
    return names[domain].map { "\($0) (\(domain))" } ?? domain
}
private func haSymbol(_ id: String) -> String {
    switch haDomain(id) {
    case "climate": "air.conditioner.horizontal.fill"
    case "fan": "fan.fill"
    case "light": "lightbulb.fill"
    case "switch": "powerplug.fill"
    case "sensor": "gauge"
    case "binary_sensor": "sensor.fill"
    case "scene": "sparkles"
    case "script": "play.rectangle.fill"
    case "lock": "lock.fill"
    case "cover": "blinds.horizontal.closed"
    case "camera": "video.fill"
    case "media_player": "hifispeaker.fill"
    case "person": "person.fill"
    case "weather": "cloud.sun.fill"
    case "automation": "gearshape.2.fill"
    default: "house.fill"
    }
}
