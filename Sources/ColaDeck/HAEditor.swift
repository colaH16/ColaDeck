import DeckCore
import SwiftUI

@MainActor
struct HAEditor: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var home: HomeAssistant
    @State private var request: Request?

    /// Captured at render time, so late callbacks cannot edit another key, device or connection.
    private struct Scope: Hashable, Sendable {
        let page: UUID, selection: Int, server: UUID?, generation: UInt64, entityID: String?
    }
    /// An open search sheet. `preset == nil` means the key's main entity.
    private struct Request: Identifiable {
        let id = UUID(), scope: Scope, preset: Int?
    }
    private var scope: Scope {
        Scope(page: model.page, selection: model.selection, server: home.serverID,
              generation: home.generation, entityID: model.draft.ha?.entityID)
    }
    private var current: HABinding? {
        guard let ha = model.draft.ha, ha.serverID == home.serverID else { return nil }
        return ha
    }

    var body: some View {
        let scope = self.scope
        VStack(alignment: .leading, spacing: 10) {
            if !model.editingPresets {
                Text("Home Assistant").font(.headline)
                openButton(model.draft.ha == nil ? "기기 선택" : current.map { name($0.entityID) } ?? "다시 선택 필요",
                           label: "기기", Request(scope: scope, preset: nil))
            }
            if model.editingPresets {
                Text("프리셋 할당").font(.headline)
                note("장면·스크립트는 다른 기기도 조작할 수 있습니다.", .orange)
                ForEach(0..<6, id: \.self) { index in
                    if index > 0 { Divider() }
                    presetRow(scope, index)
                }
            } else if let ha = current {
                stateRow(ha.entityID)
                if haDomain(ha.entityID) == "switch" { note(haSwitchWarning, .orange) }
                if ha.canTogglePower {
                    Toggle("잠금 중 제어 허용", isOn: Binding(
                        get: { model.draft.visible && current?.controlLocked == true },
                        set: { on in edit(scope) { $0.controlLocked = on } }
                    )).disabled(!model.draft.visible)
                    if !model.draft.visible { note("‘잠금 중 표시’를 먼저 켜세요.") }
                } else {
                    note("상태만 표시합니다. 이 키를 눌러도 기기는 작동하지 않습니다.")
                }
                if ha.canTogglePower && haDomain(ha.entityID) == "climate" {
                    Button { model.beginPresets() } label: {
                        Label("길게 누르기 편집", systemImage: "square.grid.3x3")
                    }
                }
            } else if model.draft.ha != nil {
                note(home.serverID == nil ? "서버에 연결되지 않아 편집할 수 없습니다."
                    : "이전 서버의 기기입니다. 다시 선택하세요.", .orange)
            }
            if !home.ready { note("오프라인: 연결 후 기기를 선택할 수 있습니다.", .orange) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(scope)
        .onChange(of: scope) { request = nil }
        .sheet(item: $request) { sheet($0) }
    }

    private func sheet(_ request: Request) -> some View {
        let selected = request.preset.map { preset($0)?.entityID } ?? model.draft.ha?.entityID
        return HAEntityPicker(
            home: home,
            title: request.preset.map { "프리셋 \($0 + 1) 선택" } ?? "기기 선택",
            presetsOnly: request.preset != nil,
            selectedID: selected,
            onPick: { id in
                let accepted = request.preset.map { selectPreset(request.scope, $0, id) } ?? select(request.scope, id)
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

    @ViewBuilder private func presetRow(_ scope: Scope, _ index: Int) -> some View {
        let preset = preset(index)
        VStack(alignment: .leading, spacing: 5) {
            openButton("\(index + 1). " + (preset.map { name($0.entityID) } ?? "비어 있음"),
                       label: "프리셋 \(index + 1)", Request(scope: scope, preset: index))
            if let preset {
                let id = preset.entityID
                stateRow(id)
                TextField("이름 (최대 16자)", text: Binding(
                    get: { self.preset(index)?.title ?? "" },
                    set: { text in editPreset(scope, index, id) { $0.title = String(text.prefix(16)) } }
                )).textFieldStyle(.roundedBorder)
                if isBlank(preset.title) { note("이름을 입력하세요.", .red) }
                Toggle("잠금 중 표시", isOn: Binding(
                    get: { model.draft.visible && self.preset(index)?.visible == true },
                    set: { on in editPreset(scope, index, id) { $0.visible = on } }
                )).disabled(!model.draft.visible)
                Toggle("잠금 중 제어 허용", isOn: Binding(
                    get: { canControl(index) && self.preset(index)?.controlLocked == true },
                    set: { on in editPreset(scope, index, id) { $0.controlLocked = on } }
                )).disabled(!canControl(index))
            }
        }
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
        case ("scene", _) where id != current?.entityID: return ("실행 가능", .secondary)
        case (_, "unknown"): return ("상태 알 수 없음", .orange)
        case ("script", "on"): return ("실행 중", .green)
        case ("script", "off"): return ("대기 중", .secondary)
        case ("climate", let mode) where mode.hasPrefix("heat"): return (item.displayState, .orange)
        case ("climate", let mode) where mode != "off": return (item.displayState, .green)
        case (_, "on"): return (item.displayState, .green)
        default: return (item.displayState, .secondary)
        }
    }

    private func name(_ id: String) -> String { home.entity(id)?.name ?? "찾을 수 없는 항목" }
    private func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func autoName(_ item: HAEntity) -> String {
        let title = String(item.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
        return title.isEmpty ? "이름 없음" : title
    }
    private func preset(_ index: Int) -> HAPreset? {
        guard let list = model.draft.ha?.presets, list.indices.contains(index) else { return nil }
        return list[index]
    }
    private func canControl(_ index: Int) -> Bool {
        model.draft.visible && current?.controlLocked == true && preset(index)?.visible == true
    }

    /// Returns false when the choice is stale, offline or rejected by DeckCore validation.
    private func select(_ scope: Scope, _ id: String) -> Bool {
        guard scope == self.scope, home.ready, let server = home.serverID,
              let item = home.entity(id) else { return false }
        if current?.entityID == id { return true }
        let next = HABinding(serverID: server, entityID: id)
        guard (try? next.validate(visible: false)) != nil else { return false }
        var draft = model.draft
        draft.visible = false
        draft.symbol = haSymbol(id)
        draft.ha = normalized(next, visible: false)
        if isBlank(draft.title) { draft.title = autoName(item) }
        model.draft = draft
        return true
    }
    private func selectPreset(_ scope: Scope, _ index: Int, _ id: String) -> Bool {
        guard scope == self.scope, home.ready, let ha = current, haDomain(ha.entityID) == "climate",
              ha.presets.indices.contains(index), let item = home.entity(id), item.canRunAsPreset else { return false }
        if preset(index)?.entityID == id { return true }
        let next = HAPreset(entityID: id, title: autoName(item))
        var probe = HABinding(serverID: ha.serverID, entityID: ha.entityID)
        probe.presets[index] = next
        guard (try? probe.validate(visible: false)) != nil else { return false }
        edit(scope) { $0.presets[index] = next }
        return true
    }
    private func clear(_ request: Request) {
        guard request.scope == self.scope else { return }
        if let index = request.preset {
            edit(request.scope) { if $0.presets.indices.contains(index) { $0.presets[index] = nil } }
        } else {
            model.draft.ha = nil
        }
    }
    private func editPreset(_ scope: Scope, _ index: Int, _ id: String, _ change: (inout HAPreset) -> Void) {
        edit(scope) {
            guard $0.presets.indices.contains(index), var item = $0.presets[index], item.entityID == id else { return }
            change(&item)
            $0.presets[index] = item
        }
    }
    private func edit(_ scope: Scope, _ change: (inout HABinding) -> Void) {
        guard scope == self.scope, var ha = model.draft.ha else { return }
        change(&ha)
        ha = normalized(ha, visible: model.draft.visible)
        if ha != model.draft.ha { model.draft.ha = ha }
    }
    private func normalized(_ binding: HABinding, visible: Bool) -> HABinding {
        var ha = binding
        ha.controlLocked = ha.controlLocked && visible && ha.canTogglePower
        for index in ha.presets.indices {
            guard var item = ha.presets[index] else { continue }
            item.visible = item.visible && visible
            item.controlLocked = item.controlLocked && item.visible && ha.controlLocked
            ha.presets[index] = item
        }
        return ha
    }
}

/// Caches matching IDs only; visible rows read live values through the O(1) lookup.
@MainActor
private struct HAEntityPicker: View {
    @ObservedObject var home: HomeAssistant
    let title: String, presetsOnly: Bool, selectedID: String?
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
                Button("할당 해제", role: .destructive, action: onClear).disabled(selectedID == nil)
                Button("닫기", action: onClose).keyboardShortcut(.cancelAction)
            }
            TextField("이름, ID로 검색", text: $query)
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($searching)
                .onSubmit(submit)
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
            Text(presetsOnly ? "장면·스크립트는 다른 기기도 조작할 수 있습니다." : haSwitchWarning)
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
        let active = presetsOnly ? item?.canRunAsPreset == true : item?.canTogglePower == true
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
                    Text("\(haDomainName(id)) · \(active ? (presetsOnly ? "실행 가능" : "제어 가능") : "상태 전용")")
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
            guard !presetsOnly || item.canRunAsPreset, term.isEmpty || item.matches(term) else { return nil }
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
