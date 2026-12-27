import Foundation

extension ElgatoImport.Mapping {
    /// Only a single sequential group. Never flatten nested or alternative groups.
    static func routine(_ actions: Any?, _ environment: ElgatoImport.Environment) -> Self {
        guard let groups = actions as? [[String: Any]], groups.count == 1,
              let items = groups[0]["Actions"] as? [[String: Any]], (2...10).contains(items.count) else {
            return .unsupported("다중 동작", "2~10단계인 하나의 순차 목록만 가져올 수 있습니다.")
        }
        var steps: [ImportDraftStep] = []
        var reasons: [ElgatoImport.Reason] = []
        for (index, item) in items.enumerated() {
            // Stable within this draft on reread. Each approved copy gets independent IDs.
            let id = UUID(uuid: (0, 0, 0, 0, 0, 0, 64, 0, 128, 0, 0, 0, 0, 0, 0, UInt8(index + 1)))
            let (step, details) = Self.step(item, id: id, environment)
            steps.append(step)
            for detail in details {
                reasons.append(.init(detail.kind, "\(index + 1)단계 · \(detail.message)",
                                     legacy: detail.legacyField, stepIndex: index))
            }
        }
        let draft = ImportDraft.multi(steps)
        guard draft.isValid else { return .unsupported("다중 동작", "목록 구성을 확인할 수 없습니다.") }
        if draft.delayExceedsLimit {
            reasons.append(.init(.unsupported, "대기 시간 합계를 60초 미만으로 줄이세요."))
        }
        let complete = draft.isComplete
        return Self(status: complete ? .review : .unsupported, plan: .draft(draft),
                    caption: complete ? "미승인: 다중 동작" : "미지원: 다중 동작",
                    after: "\(items.count)단계 · 모든 단계를 확인하고 승인해야 목록을 추가합니다.",
                    reasons: reasons, label: "다중 동작", symbol: "list.number")
    }

    private static func step(_ item: [String: Any], id: UUID, _ environment: ElgatoImport.Environment)
        -> (ImportDraftStep, [ElgatoImport.Reason]) {
        func unresolved(_ kind: ImportDraftStep.Kind, _ message: String, chord: ShortcutChord? = nil)
            -> (ImportDraftStep, [ElgatoImport.Reason]) {
            (.init(id: id, kind: kind, command: nil, suggestedChord: chord),
             [.init(.unsupported, message, legacy: .missing)])
        }

        guard let action = item["UUID"] as? String, item["Actions"] == nil else {
            return unresolved(.unsupported, "중첩되거나 형식을 확인할 수 없는 단계입니다.")
        }
        let settings = item["Settings"] as? [String: Any] ?? [:]
        let mapping: Self
        let kind: ImportDraftStep.Kind
        switch action {
        case "com.elgato.streamdeck.system.hotkey":
            let chord = suggestedChord(settings)
            let label = chord.map { " (\($0.label))" } ?? ""
            return unresolved(.shortcut, "단축키\(label)와 전송 대상을 지정하세요.", chord: chord)
        case "com.elgato.streamdeck.multiactions.delay":
            // Stream Deck delay is an integer in milliseconds. No implicit default or rounding.
            guard !isBoolean(settings["delay"]), let ms = settings["delay"] as? Int,
                  (100...10_000).contains(ms), ms.isMultiple(of: 100) else {
                return unresolved(.delay, "대기 시간을 확인할 수 없습니다. 0.1~10초 사이에서 0.1초 단위로 지정하세요.")
            }
            return (.init(id: id, kind: .delay, command: .delay(ms / 100)), [])
        case "com.elgato.streamdeck.system.openapp":
            kind = .open
            mapping = app(settings, environment)
        case "com.elgato.streamdeck.system.open":
            kind = .open
            mapping = open(settings, environment)
        case "com.elgato.streamdeck.system.website":
            kind = .open
            mapping = website(settings)
        case "com.elgato.streamdeck.system.multimedia":
            kind = .media
            mapping = media(settings, environment)
        default:
            return unresolved(.unsupported, "지원하지 않는 단계입니다. 이 목록 전체를 실행할 수 없습니다.")
        }
        let command: MultiCommand?
        switch mapping.plan {
        case .app(let link):
            guard !link.quit, !mapping.reasons.contains(where: { $0.kind == .actionLoss }) else {
                return unresolved(.unsupported, "길게 누르기가 있는 앱 동작은 순차 목록으로 옮길 수 없습니다.")
            }
            command = .local(.openApp(link.target), wait: false)
        case .action(.local(let action), suppressesLong: false):
            command = .local(action, wait: false)
        default:
            command = nil
        }
        let details = mapping.reasons.map { detail in
            guard detail.kind == .targetCheck else { return detail }
            return ElgatoImport.Reason(.targetCheck, mapping.after + " · " + detail.message, legacy: detail.legacyField)
        }
        return (.init(id: id, kind: kind, command: command), details)
    }

    /// Named, cross-platform unambiguous keys only. A key never establishes its recipient.
    private static func suggestedChord(_ settings: [String: Any]) -> ShortcutChord? {
        guard let press = settings["press"] as? [String: Any], let name = press["key"] as? String,
              let code = ShortcutChord.keys.first(where: { ShortcutChord.name(for: $0) == name }),
              let modifiers = (press["modifiers"] ?? [String]()) as? [String],
              modifiers.count <= 4, Set(modifiers).count == modifiers.count else { return nil }
        var flags: ShortcutModifiers = []
        for modifier in modifiers {
            switch modifier {
            case "Cmd": flags.insert(.command)
            case "Ctrl": flags.insert(.control)
            case "Opt": flags.insert(.option)
            case "Shift": flags.insert(.shift)
            default: return nil
            }
        }
        let chord = ShortcutChord(keyCode: code, modifiers: flags)
        let simple = name.count == 1 && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return chord.isFunctionKey || name == "Space" || simple ? chord : nil
    }
}
