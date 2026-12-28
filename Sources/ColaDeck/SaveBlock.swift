import DeckCore
import SwiftUI

/// Why the selected key cannot be saved right now. Never holds a title, path or address.
enum SaveBlock: Equatable, Sendable {
    /// Where in the inspector the problem is corrected.
    enum Place: String, Sendable {
        case display = "표시"
        case input = "입력"
    }

    /// The file changed elsewhere.
    case conflict
    /// The board could not be loaded.
    case unavailable
    case preview
    case unchanged
    /// The input mode was switched, but the draft has no action for it yet.
    case awaitsAction
    /// A service was opened without choosing its target, and nothing else changed.
    case awaitsTarget
    /// Neither a caption nor an icon. The default icon of a new key does not count.
    case missingTitle(isNew: Bool)
    /// The same, with only spaces in the title.
    case whitespaceTitle
    case titleTooLong(excess: Int)
    /// Few characters, but too many bytes.
    case titleTooLarge
    case subtitleTooLong(excess: Int)
    case subtitleTooLarge
    case missingSensor, missingBattery
    case invalidThreshold
    case invalidTarget(LocalKind, longPress: Bool)
    /// The multi-action is not in the library anymore.
    case missingMulti(longPress: Bool)
    case invalidIcon
    /// The draft is invalid for a reason that has no message of its own.
    case other

    var place: Place? {
        switch self {
        case .conflict, .unavailable, .preview, .unchanged, .other: return nil
        case .awaitsAction, .awaitsTarget, .invalidTarget, .missingMulti: return .input
        case .missingTitle, .whitespaceTitle, .titleTooLong, .titleTooLarge, .subtitleTooLong, .subtitleTooLarge,
             .missingSensor, .missingBattery, .invalidThreshold, .invalidIcon: return .display
        }
    }

    /// Nothing is wrong; there is only nothing to save yet.
    var isNeutral: Bool {
        switch self {
        case .preview, .unchanged, .awaitsTarget, .missingTitle(isNew: true): return true
        default: return false
        }
    }

    var text: String {
        place.map { "‘\($0.rawValue)’ 탭 · \(message)" } ?? message
    }

    private var message: String {
        switch self {
        case .conflict: return "다른 곳에서 파일이 바뀌었습니다. 아래 ‘편집 취소 후 다시 불러오기’를 누르세요."
        case .unavailable: return "배치를 열지 못해 저장할 수 없습니다. 배치를 다시 불러오세요."
        case .preview: return "잠금 미리보기에서는 저장할 수 없습니다. 미리보기를 닫고 편집하세요."
        case .unchanged: return "저장할 변경 사항이 없습니다."
        case .awaitsAction: return "바꾼 입력 방식에 맞는 동작을 고르거나 이전 방식으로 돌아가세요."
        case .awaitsTarget: return "고르던 동작의 대상을 아직 정하지 않아 바뀐 내용이 없습니다."
        case .missingTitle(let isNew):
            return isNew ? "이름을 입력하거나 아이콘을 고르면 추가할 수 있습니다."
                : "이름과 아이콘이 모두 없습니다. 이름을 입력하거나 아이콘을 고르세요."
        case .whitespaceTitle: return "이름에 공백만 있습니다. 글자를 입력하거나 다른 아이콘을 고르세요."
        case .titleTooLong(let excess):
            return "이름은 \(DeckSpec.maxTitleLength)자까지 쓸 수 있습니다. \(excess)자를 줄이세요."
        case .titleTooLarge: return "이름의 데이터가 너무 큽니다. 특수 문자나 이모지를 줄이세요."
        case .subtitleTooLong(let excess):
            return "둘째 줄은 \(DeckSpec.maxTitleLength)자까지 쓸 수 있습니다. \(excess)자를 줄이거나 비우세요."
        case .subtitleTooLarge: return "둘째 줄의 데이터가 너무 큽니다. 특수 문자나 이모지를 줄이세요."
        case .missingBattery: return "배터리 잔량을 표시할 기기를 고르세요."
        case .missingSensor: return "표시할 센서를 고르세요."
        case .invalidThreshold:
            let range = KeyDisplay.alertHourRange
            return "기준 시간을 \(range.lowerBound)~\(range.upperBound) 사이의 숫자로 입력하세요."
        case .invalidTarget(let kind, let longPress):
            let slot = longPress ? "길게 누르기" : "짧게 누르기"
            switch kind {
            case .url: return "‘\(slot)’에 https://example.com처럼 전체 웹 주소를 입력하세요."
            case .app: return "‘\(slot)’에서 열 앱을 다시 고르세요."
            case .quit: return "‘\(slot)’에서 종료할 앱을 다시 고르세요."
            case .file: return "‘\(slot)’에서 열 파일을 다시 고르세요."
            case .folder: return "‘\(slot)’에서 열 Finder 폴더를 다시 고르세요."
            case .media: return "‘\(slot)’의 미디어 동작을 다시 고르세요."
            case .shortcut: return "‘\(slot)’의 단축키와 받는 앱을 다시 고르세요."
            }
        case .missingMulti(let longPress):
            return "‘\(longPress ? "길게 누르기" : "짧게 누르기")’의 다중 동작을 찾을 수 없습니다. 다시 고르세요."
        case .invalidIcon: return "아이콘과 강조 색을 다시 고르세요."
        case .other: return "저장할 수 없는 설정이 있습니다. 표시와 입력 설정을 확인하세요."
        }
    }
}

extension EditorModel {
    /// Nil exactly when the key can be saved. Only explains `canSave`, and never decides it.
    /// A missing target does not block other changes, because the draft keeps its previous action.
    func saveBlock(awaitsAction: Bool, awaitsTarget: Bool = false) -> SaveBlock? {
        guard !canSave || awaitsAction else { return nil }
        if isProtected { return diagnostic == nil ? .conflict : .unavailable }
        if preview { return .preview }
        if awaitsAction { return .awaitsAction }
        guard isDirty else {
            guard isSelectionOccupied else { return .missingTitle(isNew: true) }
            return awaitsTarget ? .awaitsTarget : .unchanged
        }
        // Only the board knows its multi-actions, so the draft is valid without them.
        if draft.isValid, let longPress = [false, true].first(where: { runsMissingMulti(longPress: $0) }) {
            return .missingMulti(longPress: longPress)
        }
        return draft.firstProblem(isNew: !isSelectionOccupied)
    }
}

private extension TileDraft {
    /// The first problem of a draft that is not valid, from the top of the display settings down.
    func firstProblem(isNew: Bool) -> SaveBlock {
        if let problem = titleProblem(isNew: isNew) ?? subtitleProblem { return problem }
        if let display, !display.isReadyToSave {
            return display.entityID.isEmpty ? .missingSensor : .invalidThreshold
        }
        if let battery, battery.target == nil { return .missingBattery }
        if !hasValidIcon { return .invalidIcon }
        for longPress in [false, true] {
            if case .local(let target)? = boundAction(longPress: longPress), !target.isValid {
                return .invalidTarget(target.kind, longPress: longPress)
            }
        }
        return .other
    }

    /// Asks `isValid` about the title alone, so the limits stay in one place.
    private func titleProblem(isNew: Bool) -> SaveBlock? {
        if lacksFace(isNew: isNew) { return title.isEmpty ? .missingTitle(isNew: isNew) : .whitespaceTitle }
        var probe = Self.blank
        probe.title = title
        guard !probe.isValid else { return nil }
        let excess = trimmedTitle.count - DeckSpec.maxTitleLength
        return excess > 0 ? .titleTooLong(excess: excess) : .titleTooLarge
    }

    private var subtitleProblem: SaveBlock? {
        var probe = TileDraft(title: "0", symbol: Self.blank.symbol, colorIndex: Self.blank.colorIndex)
        probe.subtitle = subtitle
        guard !probe.isValid else { return nil }
        let excess = trimmedSubtitle.count - DeckSpec.maxTitleLength
        return excess > 0 ? .subtitleTooLong(excess: excess) : .subtitleTooLarge
    }

    private var hasValidIcon: Bool {
        TileDraft(title: "0", symbol: symbol, colorIndex: colorIndex).isValid
    }
}

/// The reason above the inspector's buttons. Wraps instead of truncating.
struct SaveBlockNote: View {
    let block: SaveBlock

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: block.isNeutral ? "info.circle" : "exclamationmark.circle")
            Text(block.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption)
        .foregroundStyle(block.isNeutral ? Color.secondary : Color.orange)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("저장 안내. \(block.text)")
    }
}
