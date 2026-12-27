import Foundation

/// AC-056. A repair recipe owned by an inactive key, never by the executable library.
/// A missing command is intentional. No source JSON, arbitrary diagnostic or guessed receiver.
public struct ImportDraftStep: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case shortcut, open, media, delay, unsupported
    }

    public let id: UUID
    public let kind: Kind
    public var command: MultiCommand?
    public let suggestedChord: ShortcutChord?

    public init(id: UUID, kind: Kind, command: MultiCommand?, suggestedChord: ShortcutChord? = nil) {
        self.id = id
        self.kind = kind
        self.command = command
        self.suggestedChord = suggestedChord
    }

    fileprivate var isValid: Bool {
        if let suggestedChord, kind != .shortcut || !suggestedChord.isSupportedKey { return false }
        guard let command else { return true }
        guard command.isValid else { return false }
        switch (kind, command) {
        case (.open, .local(.openApp, _)), (.open, .local(.file, _)), (.open, .local(.folder, _)),
             (.shortcut, .shortcut), (.shortcut, .local(.shortcut, _)),
             (.media, .local(.media, _)), (.delay, .delay):
            return true
        case (.open, .local(.url(let url), _)):
            return ElgatoImport.Mapping.acceptsDraftAddress(url)
        default: return false
        }
    }
}

public enum ImportDraft: Codable, Equatable, Sendable {
    case media(MediaAction?)
    case multi([ImportDraftStep])

    public var isValid: Bool {
        guard case .multi(let steps) = self else { return true }
        guard (2...10).contains(steps.count) else { return false }
        var seen = Set<UUID>(), apps = Set<UUID>()
        for step in steps {
            guard seen.insert(step.id).inserted, step.isValid else { return false }
            if case .shortcut(_, let id) = step.command, !apps.contains(id) { return false }
            if step.command?.openedAppPath != nil { apps.insert(step.id) }
        }
        return true
    }

    public var delayExceedsLimit: Bool {
        guard case .multi(let steps) = self else { return false }
        let total = steps.reduce(0) { sum, step in
            guard case .delay(let tenths) = step.command else { return sum }
            return sum + min(100, max(0, tenths))
        }
        return total >= MultiAction.timeoutSeconds * 10
    }

    public var isComplete: Bool {
        switch self {
        case .media(let action): action != nil
        case .multi(let steps): isValid && !delayExceedsLimit && steps.allSatisfy { $0.command != nil }
        }
    }

    public func matchesShape(of original: Self) -> Bool {
        switch (self, original) {
        case (.media, .media): true
        case (.multi(let steps), .multi(let other)):
            steps.elementsEqual(other) {
                $0.id == $1.id && $0.kind == $1.kind && $0.suggestedChord == $1.suggestedChord
            }
        default: false
        }
    }

    /// A new open target requires a fresh choice on every shortcut that depended on it.
    public func replacing(_ id: UUID, with command: MultiCommand) -> Self? {
        guard case .multi(var steps) = self, let index = steps.firstIndex(where: { $0.id == id }) else { return nil }
        let old = steps[index].command
        steps[index].command = command
        if old?.openedAppPath != nil, old != command {
            for i in steps.indices {
                if case .shortcut(_, let origin) = steps[i].command, origin == id { steps[i].command = nil }
            }
        }
        let next = Self.multi(steps)
        return next.isValid ? next : nil
    }

    /// This may read local metadata. Run off the UI thread before giving a key an action.
    public func validatesTargets() -> Bool {
        guard isComplete else { return false }
        guard case .multi(let steps) = self else { return true }
        return steps.allSatisfy { step in step.command.map(Self.targetIsAvailable) == true }
    }

    public static func targetIsAvailable(_ command: MultiCommand) -> Bool {
        guard case .local(let action, _) = command else { return true }
        switch action {
        case .openApp(let app):
            return ElgatoImport.PathKind.inspect(app.path) == .app && app.matchesDisk()
        case .file(let path):
            return ElgatoImport.PathKind.inspect(path) == .file
        case .folder(let path):
            return ElgatoImport.PathKind.inspect(path) == .folder
        case .shortcut(let binding):
            if case .application(let bundle, let path) = binding.target {
                return ElgatoImport.PathKind.inspect(path) == .app && AppTarget.inspect(path)?.bundleID == bundle
            }
            return true
        case .media, .url, .app, .quit: return true
        }
    }

    /// Each approved key gets its own list and a new namespace for step references.
    public func multiAction(name: String) -> MultiAction? {
        guard case .multi(let steps) = self, isComplete else { return nil }
        var ids: [UUID: UUID] = [:]
        var items: [MultiStep] = []
        for step in steps {
            guard var command = step.command else { return nil }
            if case .shortcut(let chord, let source) = command {
                guard let id = ids[source] else { return nil }
                command = .shortcut(chord, openedBy: id)
            }
            let item = MultiStep(command: command)
            ids[step.id] = item.id
            items.append(item)
        }
        var list = MultiAction(name: (try? Board.validName(name)) ?? "가져온 다중 동작", steps: items)
        list.requiresTargetPreflight = true
        return list.isValid ? list : nil
    }
}
