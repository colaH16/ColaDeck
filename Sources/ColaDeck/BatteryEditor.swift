import DeckCore
import SwiftUI

enum BackgroundMode: Hashable { case plain, app, battery }

extension TileDraft {
    var backgroundMode: BackgroundMode {
        if battery?.background != nil { return .battery }
        return appBackground == nil ? .plain : .app
    }

    mutating func useBatteryIcon(savedTarget: BatteryTarget? = nil) {
        var rule = battery ?? BatteryRule(target: savedTarget)
        rule.icon = true
        battery = rule
        display = nil
        serviceDisplay = .fixed
        serviceBasis.origin = nil
        serviceLocked = false
    }

    mutating func removeBatteryIcon() {
        guard battery?.icon == true else { return }
        battery?.icon = false
        if battery?.background == nil { battery = nil }
    }

    mutating func useBatteryBackground(savedTarget: BatteryTarget? = nil) {
        var rule = battery ?? BatteryRule(target: savedTarget)
        if rule.background == nil { rule.background = BatteryPalette() }
        battery = rule
        appBackground = nil
    }

    mutating func removeBatteryBackground() {
        guard battery?.background != nil else { return }
        battery?.background = nil
        if battery?.icon != true { battery = nil }
    }

    mutating func usePlainBackground() {
        removeBatteryBackground()
        appBackground = nil
    }
}

extension EditorModel {
    /// Works for every key, whether or not the drawn deck has it. A late choice, or one that is not listed, is dropped.
    func chooseBattery(_ target: BatteryTarget?, replacing old: BatteryTarget?, scope: TargetPickScope,
                       among devices: [BatteryDevice]) {
        guard !readOnly, pickScope == scope, draft.battery?.target == old,
              let target, devices.contains(where: { $0.target == target }) else { return }
        draft.battery?.target = target
    }
}

/// Icon and background edit the same target and lock permission. A disconnected
/// choice stays selected; joining or leaving the list never selects a device.
@MainActor
struct BatteryEditor: View {
    @ObservedObject var model: EditorModel
    let editsBackground: Bool
    @ObservedObject private var monitor = BatteryMonitor.shared

    init(model: EditorModel, editsBackground: Bool) {
        self.model = model
        self.editsBackground = editsBackground
    }

    private var hidden: Bool {
        switch model.draft.kind {
        case .regular: !model.draft.visible
        case .folder: (model.draft.child ?? model.selectedEntry?.child).map {
            !EditorModel.showsFolderKey(for: $0, in: model.layout)
        } ?? true
        default: false
        }
    }

    var body: some View {
        if let rule = model.draft.battery {
            VStack(alignment: .leading, spacing: 8) {
                devicePicker(rule)
                if rule.target == nil {
                    Text("배터리를 표시할 기기를 골라야 저장할 수 있습니다.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if rule.icon && rule.background != nil {
                    note("아이콘과 배경에 같은 기기와 잠금 설정을 사용합니다.")
                }
                if editsBackground, let palette = rule.background {
                    color("21~100%", \.normal, palette, rule.target)
                    color("11~20%", \.low, palette, rule.target)
                    color("0~10%", \.critical, palette, rule.target)
                    note("잔량을 확인할 수 없으면 기본 배경으로 표시합니다.")
                }
                lockToggle(rule)
                if hidden && model.draft.kind == .folder {
                    note("잠금 중에 보이는 폴더에서만 공개할 수 있습니다.")
                } else {
                    note(hidden ? "‘잠금 중 표시’를 먼저 켜세요." : "기기를 바꾸면 잠금 중 배터리 공개가 꺼집니다.")
                }
            }
        }
    }

    private func devicePicker(_ rule: BatteryRule) -> some View {
        let scope = model.pickScope
        return Picker("기기", selection: Binding(
            get: { model.draft.battery?.target },
            set: { model.chooseBattery($0, replacing: rule.target, scope: scope, among: monitor.devices) }
        )) {
            Text("기기 선택").tag(nil as BatteryTarget?).disabled(true)
            if let target = rule.target, !monitor.devices.contains(where: { $0.target == target }) {
                Text("\(target.kind.title) · 연결 확인 불가").tag(Optional(target))
            }
            ForEach(monitor.devices, id: \.target) { device in
                Text(label(device, rule)).tag(Optional(device.target))
            }
        }
        .pickerStyle(.menu)
        .background {
            // Also for a key in the storage. Nothing else may read the devices, which would leave none to choose.
            Color.clear.onAppear { monitor.beginPicking() }.onDisappear { monitor.endPicking() }
        }
    }

    private func label(_ device: BatteryDevice, _ rule: BatteryRule) -> String {
        let duplicate = monitor.devices.contains { $0.name == device.name && $0.target != device.target }
        let suffix = duplicate ? " (\(device.target.id.prefix(6)))" : ""
        let name = (device.name.isEmpty ? device.target.kind.title : device.name) + suffix
        if model.isStorage(model.selection) { return name }
        if model.preview && (hidden || !rule.showLocked || device.target != rule.target) { return name }
        guard let percent = device.percent, BatteryLevel(percent) != nil else { return name + " · 미확인" }
        return "\(name) · \(percent)%"
    }

    private func lockToggle(_ rule: BatteryRule) -> some View {
        let scope = model.pickScope
        return Toggle("잠금 중 배터리 공개", isOn: Binding(
            get: { model.draft.battery?.showLocked == true },
            set: { allowed in
                guard !model.readOnly, !hidden, model.pickScope == scope,
                      let target = rule.target, model.draft.battery?.target == target else { return }
                model.draft.battery?.showLocked = allowed
            }
        ))
        .disabled(hidden || rule.target == nil)
    }

    private func color(_ label: String, _ key: WritableKeyPath<BatteryPalette, Int>,
                       _ palette: BatteryPalette, _ target: BatteryTarget?) -> some View {
        let scope = model.pickScope
        return ColorPicker(label, selection: Binding(
            get: { AppBackground.color(model.draft.battery?.background?[keyPath: key] ?? palette[keyPath: key]) },
            set: { color in
                guard !model.readOnly, model.pickScope == scope, model.draft.battery?.target == target,
                      let rgb = AppBackground.rgb(color) else { return }
                model.draft.battery?.background?[keyPath: key] = rgb
            }
        ), supportsOpacity: false)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
