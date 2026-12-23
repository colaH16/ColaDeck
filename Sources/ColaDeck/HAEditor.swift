import DeckCore
import SwiftUI

@MainActor
struct HAEditor: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var home: HomeAssistant
    @State private var expanded = false

    /// Captured at render time, so late callbacks cannot edit another key, device or server.
    private struct Scope: Hashable, Sendable {
        let page: UUID, selection: Int, server: UUID?, entityID: String?
    }
    private var scope: Scope {
        Scope(page: model.page, selection: model.selection, server: home.serverID, entityID: model.draft.ha?.entityID)
    }
    private var current: HABinding? {
        guard let ha = model.draft.ha, ha.serverID == home.serverID else { return nil }
        return ha
    }

    var body: some View {
        let scope = self.scope
        VStack(alignment: .leading, spacing: 10) {
            Text("Home Assistant").font(.headline)
            picker(scope)
            if let ha = current {
                stateRow(ha.entityID)
                Toggle("잠금 중 제어 허용", isOn: Binding(
                    get: { model.draft.visible && current?.controlLocked == true },
                    set: { on in edit(scope) { $0.controlLocked = on } }
                )).disabled(!model.draft.visible)
                if !model.draft.visible { note("‘잠금 중 표시’를 먼저 켜세요.") }
                if domain(ha.entityID) == "climate" {
                    DisclosureGroup("길게 누르기 · 프리셋 6개", isExpanded: $expanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            note("장면·스크립트는 다른 기기도 조작할 수 있습니다.", .orange)
                            ForEach(0..<6, id: \.self) { presetRow(scope, $0) }
                        }.padding(.top, 6)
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
    }

    private func picker(_ scope: Scope) -> some View {
        Menu {
            Button("없음") {
                guard scope == self.scope else { return }
                model.draft.ha = nil
            }
            ForEach(["climate", "fan"], id: \.self) { kind in
                Section(kind == "climate" ? "에어컨·난방" : "팬") {
                    ForEach(choices(kind), id: \.id) { item in
                        Button("\(item.name) · \(item.id)") { select(scope, item.id) }
                    }
                }
            }
        } label: {
            Text(model.draft.ha == nil ? "기기 선택" : current.map { name($0.entityID) } ?? "다시 선택 필요").lineLimit(1)
        }.accessibilityLabel("기기")
    }

    @ViewBuilder private func presetRow(_ scope: Scope, _ index: Int) -> some View {
        let preset = preset(index)
        VStack(alignment: .leading, spacing: 5) {
            Menu {
                Button("비우기") { edit(scope) { if $0.presets.indices.contains(index) { $0.presets[index] = nil } } }
                ForEach(["scene", "script"], id: \.self) { kind in
                    Section(kind == "scene" ? "장면" : "스크립트") {
                        ForEach(choices(kind), id: \.id) { item in
                            Button("\(item.name) · \(item.id)") { selectPreset(scope, index, item.id) }
                        }
                    }
                }
            } label: {
                Text("\(index + 1). " + (preset.map { name($0.entityID) } ?? "비어 있음")).lineLimit(1)
            }.accessibilityLabel("프리셋 \(index + 1)")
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
            .accessibilityLabel("상태: \(text)")
    }
    private func note(_ text: String, _ color: Color = .secondary) -> some View {
        Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
    private func status(_ id: String) -> (String, Color) {
        guard home.ready else { return ("오프라인", .orange) }
        guard let item = entity(id) else { return ("기기를 찾을 수 없음", .red) }
        if item.state == "unavailable" { return ("기기 오프라인", .orange) }
        switch (domain(id), item.state) {
        case ("scene", _): return ("실행 가능", .secondary)
        case ("script", "on"): return ("실행 중", .green)
        case ("script", "off"): return ("대기 중", .secondary)
        case ("fan", "on"): return ("켜짐", .green)
        case ("fan", "off"), ("climate", "off"): return ("꺼짐", .secondary)
        case ("climate", let mode):
            let names = ["cool": "냉방", "heat": "난방", "heat_cool": "냉난방", "auto": "자동", "dry": "제습", "fan_only": "송풍"]
            return names[mode].map { ($0, mode.hasPrefix("heat") ? .orange : .green) } ?? ("상태 알 수 없음", .orange)
        default: return ("상태 알 수 없음", .orange)
        }
    }

    private func domain(_ id: String) -> String { String(id.prefix { $0 != "." }) }
    private func entity(_ id: String) -> HAEntity? { home.entities.first { $0.id == id } }
    private func name(_ id: String) -> String { entity(id)?.name ?? "찾을 수 없는 항목" }
    private func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func autoName(_ item: HAEntity) -> String {
        let title = String(item.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
        return title.isEmpty ? "이름 없음" : title
    }
    private func preset(_ index: Int) -> HAPreset? {
        guard let list = current?.presets, list.indices.contains(index) else { return nil }
        return list[index]
    }
    private func canControl(_ index: Int) -> Bool {
        model.draft.visible && current?.controlLocked == true && preset(index)?.visible == true
    }
    /// Only connected entities whose IDs pass DeckCore validation are offered or accepted.
    private func choices(_ kind: String) -> [HAEntity] {
        guard home.ready, let server = home.serverID else { return [] }
        let isMain = kind == "climate" || kind == "fan"
        return home.entities.filter { item in
            guard domain(item.id) == kind, let mainID = isMain ? item.id : current?.entityID else { return false }
            var probe = HABinding(serverID: server, entityID: mainID)
            if !isMain { probe.presets[0] = HAPreset(entityID: item.id, title: autoName(item)) }
            return (try? probe.validate(visible: false)) != nil
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private func select(_ scope: Scope, _ id: String) {
        guard scope == self.scope, let server = home.serverID, current?.entityID != id,
              let item = choices(domain(id)).first(where: { $0.id == id }) else { return }
        var draft = model.draft
        let next = HABinding(serverID: server, entityID: id)
        draft.visible = false
        draft.symbol = domain(id) == "climate" ? "air.conditioner.horizontal.fill" : "fan.fill"
        draft.ha = normalized(next, visible: draft.visible)
        if isBlank(draft.title) { draft.title = autoName(item) }
        model.draft = draft
    }
    private func selectPreset(_ scope: Scope, _ index: Int, _ id: String) {
        guard preset(index)?.entityID != id, let item = choices(domain(id)).first(where: { $0.id == id }) else { return }
        edit(scope) {
            guard domain($0.entityID) == "climate", $0.presets.indices.contains(index) else { return }
            $0.presets[index] = HAPreset(entityID: id, title: autoName(item))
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
        guard scope == self.scope, var ha = current else { return }
        change(&ha)
        ha = normalized(ha, visible: model.draft.visible)
        if ha != model.draft.ha { model.draft.ha = ha }
    }
    private func normalized(_ binding: HABinding, visible: Bool) -> HABinding {
        var ha = binding
        ha.controlLocked = ha.controlLocked && visible
        for index in ha.presets.indices {
            guard var item = ha.presets[index] else { continue }
            item.visible = item.visible && visible
            item.controlLocked = item.controlLocked && item.visible && ha.controlLocked
            ha.presets[index] = item
        }
        return ha
    }
}
