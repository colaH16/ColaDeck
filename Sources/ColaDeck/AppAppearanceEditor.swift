import AppKit
import DeckCore
import SwiftUI
import UniformTypeIdentifiers

extension TileDraft {
    var nameSummary: String {
        let first = trimmedTitle.isEmpty ? "이름 없음" : trimmedTitle
        return trimmedSubtitle.isEmpty ? first : "\(first) / \(trimmedSubtitle)"
    }

    func iconSummary(symbolName: String) -> String {
        if battery?.icon == true { return "동적 · 배터리" }
        if let display { return "동적 · \(display.kind.menuTitle)" }
        if let service = effectiveService, service != .fixed { return "동적 · \(service.editorTitle)" }
        if appIcon != nil { return "정적 · 앱 아이콘" }
        return symbol.isEmpty ? "정적 · 아이콘 없음" : "정적 · \(symbolName)"
    }

    var backgroundSummary: String {
        if battery?.background != nil { return "배터리" }
        guard let appBackground else { return "기본" }
        return "앱 실행 여부 · \(MultiStepOrigin.appName(appBackground.target.path))"
    }

    mutating func selectBackground(_ target: AppTarget) {
        removeBatteryBackground()
        if appBackground == nil { appBackground = AppBackground(target: target) }
        else { appBackground?.target = target }
    }
}

/// Keep a delayed result tied to both the selected slot and the fields it would replace.
struct AppearancePick: Equatable {
    let scope: TargetPickScope
    let draft: TileDraft
    let path: String

    @MainActor init(in model: EditorModel, path: String) {
        scope = model.pickScope
        draft = model.draft
        self.path = path
    }

    @MainActor func isCurrent(in model: EditorModel) -> Bool {
        !model.readOnly && scope == model.pickScope && draft == model.draft
    }

    /// Both the panel and Finder start the same asynchronous inspection.
    @MainActor func selecting(_ url: URL, in model: EditorModel) -> AppearancePick? {
        guard isCurrent(in: model), case .app(let path)? = LocalKind.app.action(for: url) else { return nil }
        return AppearancePick(in: model, path: path)
    }

    @MainActor static func choose(in model: EditorModel, message: String) -> AppearancePick? {
        guard !model.readOnly else { return nil }
        let previous = AppearancePick(in: model, path: "")
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
        panel.prompt = "선택"
        panel.message = message
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return previous.selecting(url, in: model)
    }

    func inspect() async -> AppTarget? {
        await localLookup { AppTarget.inspect(path) }
    }
}

struct AppIconEditor: View {
    @ObservedObject var model: EditorModel
    @State private var pick: AppearancePick?
    @State private var candidate: AppIcon?
    @State private var failed = false

    var body: some View {
        let origin = AppearancePick(in: model, path: "")
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let current = model.draft.appIcon {
                    Image(nsImage: current.image).resizable().scaledToFit().frame(width: 26, height: 26)
                        .accessibilityLabel("선택한 앱 아이콘")
                }
                Button("앱 아이콘 가져오기…") {
                    pick = AppearancePick.choose(in: model, message: "일반 앱 또는 Safari 웹 앱을 선택하세요. 웹 앱은 홈 폴더의 응용 프로그램에 있습니다.")
                    candidate = nil
                    failed = false
                }
                .disabled(pick != nil)
            }
            .finderDrop(kind: .app, enabled: !model.readOnly && pick == nil, scope: origin) { url in
                guard pick == nil, let dropped = origin.selecting(url, in: model) else { return }
                candidate = nil
                failed = false
                pick = dropped
            }
            if let pick, pick.isCurrent(in: model) {
                HStack {
                    if let candidate {
                        Image(nsImage: candidate.image).resizable().scaledToFit().frame(width: 32, height: 32)
                            .accessibilityLabel(MultiStepOrigin.appName(pick.path))
                        Button("아이콘 적용") {
                            guard pick.isCurrent(in: model) else { return }
                            let isNew = !model.isSelectionOccupied
                            model.draft.chooseAppIcon(candidate, isNew: isNew)
                            clear()
                        }
                    } else {
                        Text("가져오는 중…").font(.caption)
                    }
                    Button("취소", action: clear)
                }
            }
            if failed {
                Text("아이콘을 가져올 수 없어 기존 표시를 유지했습니다.").font(.caption).foregroundStyle(.orange)
            }
        }
        .onChange(of: model.draft) { clear() }
        .onChange(of: model.pickScope) { clear() }
        .task(id: pick) {
            guard let pick else { return }
            let target = await pick.inspect()
            guard !Task.isCancelled, self.pick == pick, pick.isCurrent(in: model) else { return }
            // For the key that was picked for, which is checked again once the icon is there.
            let limit = model.grid.iconLimit(at: pick.scope.key.index)
            let icon = if let target { await AppIcon.load(from: target, limit: limit) } else { nil as AppIcon? }
            guard !Task.isCancelled, self.pick == pick, pick.isCurrent(in: model) else { return }
            candidate = icon
            if icon == nil { failed = true; self.pick = nil }
        }
    }

    private func clear() {
        pick = nil
        candidate = nil
        failed = false
    }
}

extension AppBackground {
    static func color(_ rgb: Int) -> Color {
        Color(.sRGB, red: Double(rgb >> 16 & 255) / 255,
              green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    static func rgb(_ color: Color) -> Int? {
        guard let value = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func byte(_ channel: CGFloat) -> Int { Int((max(0, min(1, channel)) * 255).rounded()) }
        return byte(value.redComponent) << 16 | byte(value.greenComponent) << 8 | byte(value.blueComponent)
    }
}

struct AppBackgroundEditor: View {
    @ObservedObject var model: EditorModel
    @State private var pick: AppearancePick?
    @State private var failure: String?

    var body: some View {
        let origin = AppearancePick(in: model, path: "")
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("배경 조건", selection: Binding(
                    get: { model.draft.backgroundMode },
                    set: { mode in
                        guard !model.readOnly else { return }
                        switch mode {
                        case .plain: model.draft.usePlainBackground()
                        case .app: choose()
                        case .battery: model.draft.useBatteryBackground(savedTarget: model.selectedEntry?.battery?.target)
                        }
                    }
                )) {
                    Text("기본").tag(BackgroundMode.plain)
                    Text("앱 실행 여부").tag(BackgroundMode.app)
                    Text("배터리").tag(BackgroundMode.battery)
                }.pickerStyle(.segmented).labelsHidden().disabled(pick != nil)
                if let background = model.draft.appBackground {
                    Button(action: choose) {
                        HStack {
                            Text(MultiStepOrigin.appName(background.target.path)).lineLimit(1)
                            Spacer()
                            Text("앱 변경…")
                        }
                    }.help(background.target.path).disabled(pick != nil)
                }
            }
            .finderDrop(kind: .app, enabled: !model.readOnly && pick == nil, scope: origin) { url in
                guard pick == nil, let dropped = origin.selecting(url, in: model) else { return }
                failure = nil
                pick = dropped
            }
            if model.draft.battery?.background != nil {
                BatteryEditor(model: model, editsBackground: true)
            } else if let background = model.draft.appBackground {
                color("실행 중", \.running, background)
                color("미실행", \.stopped, background)
                Toggle("잠금 중 앱 실행 상태 공개", isOn: Binding(
                    get: { model.draft.appBackground?.showLocked == true },
                    set: { model.draft.appBackground?.showLocked = $0 }
                ))
                .disabled(model.draft.kind == .regular && !model.draft.visible)
                Text("키가 잠금 중에도 보일 때 배경색으로 실행 여부를 표시합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if pick != nil {
                HStack {
                    Text("앱 확인 중…").font(.caption)
                    Button("취소") { pick = nil }
                }
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.orange) }
        }
        .onChange(of: model.pickScope) { pick = nil; failure = nil }
        .onChange(of: model.draft) { pick = nil; failure = nil }
        .task(id: pick) {
            guard let pick else { return }
            let target = await pick.inspect()
            guard !Task.isCancelled, self.pick == pick, pick.isCurrent(in: model) else { return }
            self.pick = nil
            guard let target else { failure = "앱을 확인할 수 없습니다. 다시 선택하세요."; return }
            model.draft.selectBackground(target)
        }
    }

    private func choose() {
        failure = nil
        pick = AppearancePick.choose(in: model, message: "실행 여부를 표시할 일반 앱 또는 Safari 웹 앱을 선택하세요.")
    }

    private func color(_ label: String, _ key: WritableKeyPath<AppBackground, Int>, _ value: AppBackground) -> some View {
        let scope = model.pickScope
        return ColorPicker(label, selection: Binding(
            get: { AppBackground.color(model.draft.appBackground?[keyPath: key] ?? value[keyPath: key]) },
            set: { color in
                guard !model.readOnly, scope == model.pickScope, model.draft.appBackground?.target == value.target,
                      let rgb = AppBackground.rgb(color) else { return }
                model.draft.appBackground?[keyPath: key] = rgb
            }
        ), supportsOpacity: false)
    }
}
