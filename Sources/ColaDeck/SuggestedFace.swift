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
        let symbol = face.symbol == draft.symbol ? nil : face.symbol
        guard title != nil || symbol != nil else { return nil }
        return FaceChange(page: page, index: selection, slotRevision: slotRevision, longPress: longPress, action: action,
                          currentTitle: draft.trimmedTitle, currentSymbol: draft.symbol, title: title, symbol: symbol)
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
        if let change = model.faceChange(longPress: longPress) {
            VStack(alignment: .leading, spacing: 6) {
                Text("추천 표시")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                if let title = change.title { titleRow(from: change.currentTitle, to: title) }
                if let symbol = change.symbol { symbolRow(from: change.currentSymbol, to: symbol) }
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

    private func symbolRow(from old: String, to new: String) -> some View {
        HStack(spacing: 6) {
            Text("아이콘").foregroundStyle(.secondary)
            if old.isEmpty { Text("없음") } else { Image(systemName: old) }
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
