import DeckCore
import Foundation
import SwiftUI

/// What applying the suggestion for one gesture would change on the selected key, and nothing else.
struct FaceChange: Equatable, Sendable {
    let page: UUID
    let index: Int
    let slotRevision: Int
    let longPress: Bool
    let action: KeyAction
    let currentTitle: String
    let currentSymbol: String
    let currentIcon: AppIcon?
    /// Nil if the title stays.
    let title: String?
    /// Nil if the icon stays.
    let symbol: String?

    var buttonTitle: String {
        if title == nil { return "아이콘 적용" }
        return symbol == nil ? "이름 적용" : "이름·아이콘 적용"
    }
}

extension EditorModel {
    /// The title and icon that describe an action, or nil if what it runs is gone.
    func suggestion(for action: KeyAction) -> FaceSuggestion? {
        switch action {
        case .ha(let binding):
            return .device(binding.entityID, title: entityTitle(of: binding.entityID, on: binding.serverID))
        case .preset(let preset):
            return .device(preset.item.entityID, title: entityTitle(of: preset.item.entityID, on: preset.serverID))
        case .discord(let binding): return binding.action.face
        case .obs(let action): return action.face
        case .folder(let id): return layout.folderName(id).map { FaceSuggestion(title: $0, symbol: "folder.fill") }
        case .previousPage: return FaceSuggestion(title: "이전", symbol: "chevron.left")
        case .nextPage: return FaceSuggestion(title: "다음", symbol: "chevron.right")
        case .local(let action): return action.face
        case .quota(let binding):
            return FaceSuggestion(title: binding.target.suggestedTitle, symbol: QuotaTarget.symbol)
        case .multi(let id):
            return layout.multi(id).map { FaceSuggestion(title: $0.suggestedTitle, symbol: MultiAction.symbol) }
        }
    }

    /// Lets what was suggested for a replaced action of a new key follow the new one, whatever service
    /// either belongs to. Never touches a saved key, or what the user typed or picked.
    func renewSuggestions(in draft: inout TileDraft, replacing old: TileDraft) {
        guard !draft.faceBasis.isSaved else { return }
        for longPress in [false, true] {
            guard let before = old.shownAction(longPress: longPress),
                  let after = draft.shownAction(longPress: longPress),
                  before != after, draft.followsState(of: after),
                  let from = suggestion(for: before), let to = suggestion(for: after) else { continue }
            // App picks may fill unassigned fields only. Replacements require the preview buttons.
            if case .local(let local) = after, local.suggestsAppIcon { continue }
            let other = draft.shownAction(longPress: !longPress).flatMap { suggestion(for: $0) }
            draft.renew(from: from, to: to, besides: other)
        }
    }

    /// Nil if the key already looks as suggested, or if the gesture does nothing.
    func faceChange(longPress: Bool) -> FaceChange? {
        guard !readOnly else { return nil }
        let draft = self.draft
        guard draft.kind != .back, let action = draft.shownAction(longPress: longPress),
              let face = suggestion(for: action) else { return nil }
        let name = face.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = name == draft.trimmedTitle ? nil : name
        let symbol = face.symbol == draft.symbol && draft.appIcon == nil ? nil : face.symbol
        guard title != nil || symbol != nil else { return nil }
        return FaceChange(page: page, index: selection, slotRevision: slotRevision, longPress: longPress, action: action,
                          currentTitle: draft.trimmedTitle, currentSymbol: draft.symbol, currentIcon: draft.appIcon,
                          title: title, symbol: symbol)
    }

    /// Puts a previewed change into the draft as one step to undo. Returns false if the key is not as it
    /// was in the preview anymore. Saves nothing, and changes no input, information, color or permission.
    @discardableResult
    func applyFace(_ change: FaceChange) -> Bool {
        guard change == faceChange(longPress: change.longPress) else { return false }
        var updated = draft
        if let title = change.title { updated.title = title }
        if let symbol = change.symbol { updated.chooseIcon(symbol, isNew: selectedEntry == nil) }
        draft = updated
        return true
    }
}

/// Offers the title and icon that fit one gesture of the selected key. Shows nothing if they fit already.
struct SuggestedFace: View {
    @ObservedObject var model: EditorModel
    let longPress: Bool

    var body: some View {
        if !model.readOnly, case .local(let local)? = model.draft.shownAction(longPress: longPress),
           local.suggestsAppIcon {
            // Another key may run the same app, but its icon may have another size.
            AppSuggestion(model: model, longPress: longPress, action: local)
                .id(AppSuggestionScope(key: model.modeScope, action: local))
        } else if let change = model.faceChange(longPress: longPress) {
            VStack(alignment: .leading, spacing: 6) {
                Text("추천 표시")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                if let title = change.title { titleRow(from: change.currentTitle, to: title) }
                if let symbol = change.symbol { symbolRow(from: change.currentSymbol, icon: change.currentIcon, to: symbol) }
                Button(change.buttonTitle) { model.applyFace(change) }
                    .controlSize(.small)
                    .help("입력 중인 내용에만 적용합니다. 저장해야 키가 바뀝니다.")
                Text("둘째 줄, 색, 동적 정보와 잠금 설정은 그대로입니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func titleRow(from old: String, to new: String) -> some View {
        let current = old.isEmpty ? "없음" : old
        return HStack(spacing: 6) {
            Text("이름").foregroundStyle(.secondary)
            Text(verbatim: current).lineLimit(1)
            arrow
            Text(verbatim: new).fontWeight(.medium).lineLimit(1)
        }
        .font(.caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("이름 변경: \(current)에서 \(new)")
    }

    private func symbolRow(from old: String, icon: AppIcon?, to new: String) -> some View {
        HStack(spacing: 6) {
            Text("아이콘").foregroundStyle(.secondary)
            if let icon { Image(nsImage: icon.image).resizable().scaledToFit().frame(width: 18, height: 18) }
            else if old.isEmpty { Text("없음") } else { Image(systemName: old) }
            arrow
            Image(systemName: new)
        }
        .font(.caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(old.isEmpty ? "추천 아이콘 추가" : "추천 아이콘으로 변경")
    }

    private var arrow: some View {
        Image(systemName: "arrow.right").foregroundStyle(.secondary)
    }
}

enum AppFacePart: CaseIterable {
    /// `both` is the name and icon without the background. It has no button of its own.
    case name, icon, background, all, both

    static let offered: [AppFacePart] = [.name, .icon, .background, .all]

    var button: String {
        switch self {
        case .name: "이름만"
        case .icon: "앱 아이콘만"
        case .background: "동적 배경 적용"
        case .all: "전부 적용"
        case .both: "이름과 앱 아이콘"
        }
    }

    var changesName: Bool { self == .name || self == .both || self == .all }
    var changesIcon: Bool { self == .icon || self == .both || self == .all }
    var changesBackground: Bool { self == .background || self == .all }
}

extension LocalAction {
    /// The app whose icon and running state fit this action, or nil if it is gone or was replaced.
    /// Keys from before app identities were stored have a path only, so their app is inspected now.
    func suggestedTarget(
        inspect: @escaping @Sendable (String) -> AppTarget? = AppTarget.inspect,
        matches: @escaping @Sendable (AppTarget) -> Bool = { $0.matchesDisk() }
    ) async -> AppTarget? {
        await localLookup {
            if case .app(let path) = self {
                guard let target = inspect(path), target.isValid else { return nil }
                return target
            }
            guard let target = selectedApp, matches(target) else { return nil }
            return target
        }
    }
}

struct AppFaceChange {
    let scope: ModeScope
    let before: TileDraft
    let title: String?
    let icon: AppIcon?
    /// The app whose running state the background would show. Does not depend on the icon.
    let background: AppTarget?

    var replacesBattery: Bool { before.backgroundMode == .battery }

    @MainActor init?(in model: EditorModel, action: LocalAction, longPress: Bool, icon: AppIcon?,
                     background: AppTarget? = nil) {
        guard !model.readOnly, action.suggestsAppIcon,
              model.draft.shownAction(longPress: longPress) == .local(action) else { return nil }
        scope = model.modeScope
        before = model.draft
        title = action.face.title
        self.icon = icon
        self.background = background
    }

    func allows(_ part: AppFacePart) -> Bool {
        (!part.changesName || title != nil) && (!part.changesIcon || icon != nil)
            && (!part.changesBackground || background != nil)
    }

    /// Changes the draft once, so that every part is a single step to undo.
    @MainActor @discardableResult
    func apply(_ part: AppFacePart, in model: EditorModel) -> Bool {
        guard allows(part), !model.readOnly, model.modeScope == scope, model.draft == before else { return false }
        var draft = model.draft
        if part.changesName, let title {
            draft.title = title
            draft.faceBasis.ownsTitle = !model.isSelectionOccupied
        }
        if part.changesIcon, let icon { draft.chooseAppIcon(icon, isNew: !model.isSelectionOccupied) }
        // Keeps custom colors. Another app is not shown on the lock screen until the user allows it.
        if part.changesBackground, let background { draft.selectBackground(background) }
        model.draft = draft
        return true
    }
}

struct AppSuggestionScope: Hashable {
    let key: ModeScope
    let action: LocalAction
}

private struct AppSuggestion: View {
    @ObservedObject var model: EditorModel
    let longPress: Bool
    let action: LocalAction
    @State private var icon: AppIcon?
    @State private var target: AppTarget?
    @State private var loaded = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        if let change = AppFaceChange(in: model, action: action, longPress: longPress, icon: icon,
                                      background: target) {
            VStack(alignment: .leading, spacing: 6) {
                Text("추천 표시").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                HStack {
                    if let icon { Image(nsImage: icon.image).resizable().scaledToFit().frame(width: 30, height: 30) }
                    if let title = change.title { Text(verbatim: title).lineLimit(2) }
                }
                if loaded && target == nil {
                    note("앱을 확인할 수 없어 아이콘과 동적 배경을 적용할 수 없습니다.", .orange)
                } else if loaded && icon == nil {
                    note("앱 아이콘을 가져올 수 없습니다. 이름과 동적 배경은 적용할 수 있습니다.", .orange)
                }
                ViewThatFits(in: .horizontal) {
                    buttons(change, columns: 4)
                    buttons(change, columns: 2)
                    buttons(change, columns: 1)
                }.controlSize(.small)
                if change.replacesBattery {
                    note("동적 배경을 적용하면 현재 배터리 배경을 대체합니다.", .orange)
                }
                note("누른 항목만 초안에 바로 적용합니다. 동적 배경은 이 앱의 실행 여부를 표시합니다. 둘째 줄과 동적 정보는 유지됩니다.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .task(id: isEnabled) {
                // The hidden input tab remains mounted. Only read artwork for a visible suggestion.
                guard isEnabled, !loaded else { return }
                let scope = model.modeScope, limit = model.grid.iconLimit(at: scope.index)
                let found = await action.suggestedTarget()
                guard !Task.isCancelled, model.modeScope == scope else { return }
                // The background is available before the icon, and without it.
                target = found
                if let found {
                    let result = await AppIcon.load(from: found, limit: limit)
                    guard !Task.isCancelled, model.modeScope == scope else { return }
                    icon = result
                }
                loaded = true
            }
        }
    }

    private func buttons(_ change: AppFaceChange, columns: Int) -> some View {
        let parts = AppFacePart.offered
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(stride(from: 0, to: parts.count, by: columns)), id: \.self) { start in
                HStack(spacing: 5) {
                    ForEach(parts[start..<min(start + columns, parts.count)], id: \.self) { part in
                        Button(part.button) { change.apply(part, in: model) }
                            .disabled(!change.allows(part))
                            .accessibilityLabel("추천 표시 적용, \(part.button)")
                    }
                }
            }
        }
    }

    private func note(_ text: String, _ color: Color = .secondary) -> some View {
        Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}
