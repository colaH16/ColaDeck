import AppKit
import DeckCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Choices

/// The modifiers in the order macOS menus use.
enum ShortcutModifierKey: CaseIterable, Hashable, Sendable {
    case control, option, shift, command

    var flag: ShortcutModifiers {
        switch self {
        case .control: .control
        case .option: .option
        case .shift: .shift
        case .command: .command
        }
    }

    var title: String {
        switch self {
        case .control: "⌃ Control"
        case .option: "⌥ Option"
        case .shift: "⇧ Shift"
        case .command: "⌘ Command"
        }
    }
}

/// An app that may receive a shortcut. Only its name is ever shown.
struct ShortcutApp: Hashable, Sendable {
    let bundleID: String
    let path: String

    /// Nil if the app cannot be stored as a target.
    init?(bundleID: String?, path: String) {
        guard let bundleID else { return nil }
        self.bundleID = bundleID
        self.path = path
        let probe = ShortcutBinding(chord: ShortcutChord(keyCode: 0, modifiers: []), target: target)
        guard probe.isValid else { return nil }
    }

    init?(_ target: ShortcutTarget) {
        guard case .application(let bundleID, let path) = target else { return nil }
        self.init(bundleID: bundleID, path: path)
    }

    /// Reads the bundle, which can block on a slow volume. Never launches the app.
    init?(contentsOf url: URL) {
        guard url.isFileURL, LocalPath.state(of: .app(url.path)) == .usable else { return nil }
        self.init(bundleID: Bundle(url: url)?.bundleIdentifier, path: url.path)
    }

    var target: ShortcutTarget { .application(bundleID: bundleID, path: path) }

    var name: String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }

    /// Reads the bundle off the main thread.
    static func load(_ url: URL) async -> ShortcutApp? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: ShortcutApp(contentsOf: url))
            }
        }
    }
}

// MARK: - Draft

/// What the sheet edits. The key itself changes only when a complete draft is applied.
struct ShortcutDraft: Equatable, Sendable {
    enum Receiver: CaseIterable, Hashable, Sendable {
        case current, application

        var title: String {
            switch self {
            case .current: "현재 앱"
            case .application: "지정한 앱"
            }
        }

        var help: String {
            switch self {
            case .current:
                "키를 누르는 순간 맨 앞에 있는 앱으로 보냅니다. 실행되기 전에 맨 앞의 앱이 바뀌면 보내지 않습니다."
            case .application:
                "실행 중이면 뒤에 있어도 이 앱으로 보냅니다. 앱을 열거나 앞으로 가져오지 않으며, 실행 중이 아니면 보내지 않습니다. 뒤에 있을 때 단축키를 무시하는 앱도 있습니다."
            }
        }
    }

    enum Problem: Equatable, Sendable {
        case missingKey, missingApp

        var text: String {
            switch self {
            case .missingKey: "단축키를 직접 입력하거나 목록에서 키를 고르세요."
            case .missingApp: "단축키를 받을 앱을 고르세요."
            }
        }
    }

    private(set) var keyCode: UInt16?
    private(set) var modifiers: ShortcutModifiers = []
    var receiver = Receiver.current
    /// Kept while the current app is chosen, so that switching back does not ask again.
    var app: ShortcutApp?

    /// Starts from a saved shortcut. Parts that are no longer supported have to be chosen again.
    init(_ binding: ShortcutBinding? = nil) {
        guard let binding else { return }
        choose(binding.chord.keyCode)
        for key in ShortcutModifierKey.allCases { set(key, on: binding.chord.modifiers.contains(key.flag)) }
        if case .application = binding.target { receiver = .application }
        app = ShortcutApp(binding.target)
    }

    var chord: ShortcutChord? { keyCode.map { ShortcutChord(keyCode: $0, modifiers: modifiers) } }

    var problem: Problem? {
        if keyCode == nil { return .missingKey }
        if receiver == .application, app == nil { return .missingApp }
        return nil
    }

    /// Nil until the draft is complete.
    var binding: ShortcutBinding? {
        guard problem == nil, let chord else { return nil }
        let target = receiver == .application ? app?.target : .current
        guard let binding = target.map({ ShortcutBinding(chord: chord, target: $0) }), binding.isValid else { return nil }
        return binding
    }

    /// Whether the key can type or edit text instead of running a command.
    var canChangeText: Bool {
        guard let chord else { return false }
        return !chord.isFunctionKey && modifiers.isDisjoint(with: [.command, .control])
    }

    /// Takes the key and all modifiers at once. An unsupported recording changes nothing.
    mutating func record(_ chord: ShortcutChord) {
        guard chord.isSupportedKey else { return }
        keyCode = chord.keyCode
        modifiers = chord.modifiers
    }

    /// Changes the key and keeps the modifiers.
    mutating func choose(_ keyCode: UInt16) {
        guard ShortcutChord.name(for: keyCode) != nil else { return }
        self.keyCode = keyCode
    }

    mutating func set(_ key: ShortcutModifierKey, on: Bool) {
        if on { modifiers.insert(key.flag) } else { modifiers.remove(key.flag) }
    }
}

// MARK: - Assignment

extension TileDraft {
    func shortcut(longPress: Bool) -> ShortcutBinding? {
        guard case .local(.shortcut(let binding))? = boundAction(longPress: longPress) else { return nil }
        return binding
    }
}

/// An open sheet and the key it was opened for.
struct ShortcutEdit: Identifiable, Equatable {
    let id = UUID()
    let longPress: Bool
    let binding: ShortcutBinding?
    fileprivate let page: UUID
    fileprivate let selection: Int
    fileprivate let slotRevision: Int
    fileprivate let previous: KeyAction?

    @MainActor
    init(longPress: Bool, in model: EditorModel) {
        self.longPress = longPress
        binding = model.draft.shortcut(longPress: longPress)
        page = model.page
        selection = model.selection
        slotRevision = model.slotRevision
        previous = model.draft.shownAction(longPress: longPress)
    }
}

extension EditorModel {
    /// False once another key is selected, the board is read only, or the action was changed elsewhere.
    func accepts(_ edit: ShortcutEdit) -> Bool {
        !readOnly && page == edit.page && selection == edit.selection && slotRevision == edit.slotRevision
            && draft.kind != .back && !(edit.longPress && draft.isHoldKey)
            && draft.shownAction(longPress: edit.longPress) == edit.previous
    }

    /// Assigns a complete shortcut to the key it was opened for. Otherwise the old action stays.
    func apply(_ shortcut: ShortcutDraft, to edit: ShortcutEdit) -> Bool {
        guard accepts(edit), let binding = shortcut.binding else { return false }
        let action = LocalAction.shortcut(binding)
        guard edit.previous != .local(action) else { return true }
        var updated = draft
        updated.setLocal(action, longPress: edit.longPress)
        draft = updated
        return true
    }
}

// MARK: - Inspector

/// Shows the shortcut of one gesture, and opens the sheet that changes it.
struct ShortcutActionEditor: View {
    @ObservedObject var model: EditorModel
    let longPress: Bool
    @State private var edit: ShortcutEdit?
    /// The state of the designated app. Nil while it is being checked.
    @State private var appState: LocalPath.State?

    private var binding: ShortcutBinding? { model.draft.shortcut(longPress: longPress) }
    private var app: ShortcutApp? { binding.flatMap { ShortcutApp($0.target) } }
    private var isStale: Bool { edit.map { !model.accepts($0) } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { edit = ShortcutEdit(longPress: longPress, in: model) } label: {
                HStack {
                    Text(binding?.chord.label ?? "단축키 설정…").lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "keyboard").foregroundStyle(.secondary)
                }
            }
            .disabled(model.readOnly)
            .accessibilityLabel("단축키 설정")
            .accessibilityValue(binding?.chord.label ?? "선택 안 함")
            if let binding {
                ShortcutNote("받는 앱: \(binding.target == .current ? "현재 앱" : app?.name ?? "다시 선택 필요")")
            }
            if let appState, let text = LocalKind.app.notice(for: appState) { ShortcutNote(text, .orange) }
            ShortcutNote(LocalAction.eventPermissionHelp)
            AccessibilitySettingsButton().controlSize(.small)
        }
        .task(id: app) {
            appState = nil
            guard let app else { return }
            let found = await LocalAction.app(app.path).targetState()
            if !Task.isCancelled { appState = found }
        }
        .onChange(of: isStale) { _, stale in if stale { edit = nil } }
        .sheet(item: $edit) { edit in
            ShortcutSheet(edit: edit, onApply: { draft in
                guard model.apply(draft, to: edit) else { return false }
                self.edit = nil
                return true
            }, onCancel: { self.edit = nil })
        }
    }
}

private struct ShortcutNote: View {
    let text: String
    let color: Color

    init(_ text: String, _ color: Color = .secondary) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(verbatim: text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Sheet

private struct ShortcutSheet: View {
    /// An app chosen in the panel, waiting for its bundle to be read.
    private struct Pick: Equatable {
        let id = UUID()
        let url: URL
    }

    private static let functionKeys = ShortcutChord.keys.filter(isFunctionKey)
    private static let otherKeys = ShortcutChord.keys.filter { !isFunctionKey($0) }

    let edit: ShortcutEdit
    /// Returns false if the key changed in the meantime.
    let onApply: (ShortcutDraft) -> Bool
    let onCancel: () -> Void
    @State private var draft: ShortcutDraft
    @State private var picked: Pick?
    @State private var failure: String?

    init(edit: ShortcutEdit, onApply: @escaping (ShortcutDraft) -> Bool, onCancel: @escaping () -> Void) {
        self.edit = edit
        self.onApply = onApply
        self.onCancel = onCancel
        _draft = State(initialValue: ShortcutDraft(edit.binding))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(edit.longPress ? "길게 누르기 단축키" : "짧게 누르기 단축키")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            keySection
            Divider()
            receiverSection
            Divider()
            notes
            footer
        }
        .padding(20)
        .frame(width: 460)
        .onChange(of: draft) { failure = nil }
        .task(id: picked) {
            guard let picked else { return }
            let app = await ShortcutApp.load(picked.url)
            guard !Task.isCancelled else { return }
            if let app { draft.app = app } else { failure = "이 앱은 쓸 수 없습니다. 다른 앱을 선택하세요." }
            self.picked = nil
        }
    }

    // MARK: Key

    private var keySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Text(draft.chord?.label ?? "선택 안 함")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(draft.chord == nil ? Color.secondary : Color.primary)
                    .accessibilityLabel("선택한 단축키")
                    .accessibilityValue(draft.chord?.label ?? "선택 안 함")
                Spacer(minLength: 12)
                ShortcutRecorder(chord: { draft.record($0) }).id(edit.id)
            }
            HStack(spacing: 6) {
                ForEach(ShortcutModifierKey.allCases, id: \.self) { key in
                    Toggle(key.title, isOn: Binding(
                        get: { draft.modifiers.contains(key.flag) }, set: { draft.set(key, on: $0) }
                    ))
                }
            }
            .toggleStyle(.button)
            Picker("키", selection: Binding(get: { draft.keyCode }, set: { if let code = $0 { draft.choose(code) } })) {
                if draft.keyCode == nil { Text("키 선택").tag(nil as UInt16?) }
                Section("기능 키") { options(Self.functionKeys) }
                Section("문자와 기타 키") { options(Self.otherKeys) }
            }
        }
    }

    private func options(_ keys: [UInt16]) -> some View {
        ForEach(keys, id: \.self) { Text(ShortcutChord.name(for: $0) ?? "").tag(Optional($0)) }
    }

    private nonisolated static func isFunctionKey(_ code: UInt16) -> Bool {
        ShortcutChord(keyCode: code, modifiers: []).isFunctionKey
    }

    // MARK: Receiver

    private var receiverSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("받는 앱", selection: $draft.receiver) {
                ForEach(ShortcutDraft.Receiver.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if draft.receiver == .application {
                Button(action: pickApp) {
                    HStack {
                        Text(draft.app?.name ?? "앱 선택…").lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Image(systemName: "ellipsis").foregroundStyle(.secondary)
                    }
                }
                .disabled(picked != nil)
                .accessibilityLabel("단축키를 받을 앱 선택")
                .accessibilityValue(draft.app?.name ?? "선택 안 함")
            }
            ShortcutNote(draft.receiver.help)
        }
    }

    private func pickApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
        panel.prompt = "선택"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        failure = nil
        picked = Pick(url: url)
    }

    // MARK: Notes

    private var notes: some View {
        VStack(alignment: .leading, spacing: 6) {
            if draft.canChangeText {
                ShortcutNote("⌘나 ⌃ 없이 보내면 편집 중인 문서에 글자가 입력되거나 내용이 바뀔 수 있습니다.", .orange)
            }
            ShortcutNote("macOS나 받는 앱이 이미 쓰는 단축키라면 다른 기능이 실행될 수 있습니다.")
            ShortcutNote("키 이름은 US 자판의 위치입니다. 다른 자판이나 입력 소스에서는 다른 글자가 될 수 있습니다.")
            ShortcutNote("\(LocalAction.eventPermissionHelp) 잠금 중이거나 암호를 입력하는 중에는 보내지 않습니다.")
            AccessibilitySettingsButton().controlSize(.small)
        }
    }

    /// Applying has no Return shortcut, because Return is also a key to choose.
    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let text = failure ?? draft.problem?.text { ShortcutNote(text, .orange) }
            HStack {
                Spacer()
                Button("취소", role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Button("적용") {
                    if !onApply(draft) { failure = "편집하던 키가 바뀌어 적용하지 않았습니다. 취소한 뒤 다시 여세요." }
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.binding == nil || picked != nil)
            }
        }
    }
}
