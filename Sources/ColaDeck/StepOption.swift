import DeckCore

/// AC-065. The two gestures stay distinct even when they do the same thing.
struct StepOption: Identifiable {
    let id: Bool // true for a long press
    let title: String
    let command: MultiCommand
}

extension EditorModel {
    /// A key supplies a single command, never its display, lock grants or cut intent.
    /// Check the saved source again when applying a choice from an open menu.
    func pasteOptions(for clip: EditorClip) -> [StepOption] {
        guard canUseClipboard, case .key(let slot, let entry, _) = clip,
              validClipKey(slot, entry: entry) else { return [] }

        return [false, true].compactMap { longPress in
            guard let command = entry.stepCommand(longPress: longPress) else { return nil }
            var detail = command.multiTitle
            switch command {
            case .folder(let id):
                guard let name = FolderLinks.names(in: layout)[id] else { return nil }
                detail += " · \(name)"
            case .ha(let server, let id, _):
                if let name = entityTitle(of: id, on: server) { detail += " · \(name)" }
            default: break
            }
            let gesture = longPress ? "길게 누르기" : "짧게 누르기"
            return StepOption(id: longPress, title: "\(gesture) · \(detail)", command: command)
        }
    }
}

private extension Entry {
    func stepCommand(longPress: Bool) -> MultiCommand? {
        if kind == .folder, !longPress { return child.map(MultiCommand.folder) }
        guard kind == .regular else { return nil }
        if longPress, let output = integratedOBS {
            // Only the built-in stop gesture is fixed. A tap depends on current output state.
            switch output {
            case .record: return .obs(.stopRecord)
            case .buffer: return .obs(.stopBuffer)
            case .launch: return nil
            }
        }
        switch longPress ? longAction : action {
        case .local(let action)?: return .local(action, wait: false)
        case .folder(let id)?: return .folder(id)
        case .ha(let binding)?:
            guard binding.canTogglePower else { return nil }
            return .ha(binding.serverID, binding.entityID, binding.power.multiPower)
        case .preset(let preset)?: return .ha(preset.serverID, preset.item.entityID, .run)
        // A toggle or relative navigation cannot be replaced by a fixed state or page.
        case .discord?, .obs?, .previousPage?, .nextPage?, .quota?, .multi?, nil: return nil
        }
    }
}
