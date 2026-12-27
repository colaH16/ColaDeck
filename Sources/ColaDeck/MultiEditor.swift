import DeckCore
import SwiftUI

// MARK: - Names

extension MultiAction {
    static let symbol = "square.stack.3d.up.fill"

    /// The title suggested for a blank key.
    var suggestedTitle: String {
        String(name.prefix(DeckSpec.maxTitleLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private extension MultiCommand {
    /// Whether nothing may follow the step.
    var endsList: Bool {
        switch self {
        case .folder, .page: true
        default: false
        }
    }

    /// Asks the rules for whole lists about this command alone, so that they stay in one place.
    var passesAlone: Bool {
        let filler = MultiStep(command: .local(.media(.mute), wait: false))
        return MultiAction(name: "0", steps: [filler, MultiStep(command: self)]).isValid
    }
}

// MARK: - List input

/// Why a list cannot be saved yet. Never holds a name, path or ID.
enum MultiListProblem: Equatable {
    enum Step: Equatable {
        /// Opening a folder or page has to be the last step.
        case notLast
        /// No earlier step opens the app that gets the shortcut.
        case missingApp
        case missingFolder, missingPage
        case invalid

        var text: String {
            switch self {
            case .notLast: "폴더나 페이지 이동은 맨 마지막에 한 번만 둘 수 있습니다."
            case .missingApp: "이 단축키를 받을 앱을 여는 단계가 앞에 있어야 합니다. 순서를 바꾸거나 다시 고르세요."
            case .missingFolder: "이동할 폴더를 찾을 수 없습니다. 다시 고르세요."
            case .missingPage: "이동할 페이지를 찾을 수 없습니다. 다시 고르세요."
            case .invalid: "이 단계의 설정을 확인하세요."
            }
        }
    }

    case missingName, nameTooLong
    /// `index` starts at zero.
    case step(index: Int, Step)
    case tooFewSteps, tooManySteps, delayLimit
    /// A key in the folder at the end runs this list, or the folder would be too deep.
    case unreachableFolder
    case other

    /// Nothing is wrong; the list is only unfinished.
    var isNeutral: Bool { self == .tooFewSteps }

    var text: String {
        let counts = MultiListEdit.stepCounts
        switch self {
        case .missingName: return "이름을 입력하세요."
        case .nameTooLong: return "이름이 너무 깁니다. 줄여 주세요."
        case .step(let index, let problem): return "\(index + 1)번 단계: \(problem.text)"
        case .tooFewSteps: return "단계를 \(counts.lowerBound)개 이상 추가하세요."
        case .delayLimit: return "전체 실행 시간은 60초입니다. 기다리는 시간의 합을 60초 미만으로 줄이세요."
        case .tooManySteps: return "단계는 \(counts.upperBound)개까지 넣을 수 있습니다."
        case .unreachableFolder:
            return "이동할 폴더 안의 키가 이 다중 동작을 쓰거나 폴더가 너무 깊습니다. 다른 곳으로 이동하세요."
        case .other: return "이름과 단계를 확인하세요."
        }
    }
}

/// A multi-action being edited. Nothing reaches the board before it is saved as a whole.
struct MultiListEdit: Equatable {
    static let stepCounts = 2...10

    /// The stored list this started from, or nil for a new one. Saving compares it again.
    let original: MultiAction?
    private(set) var list: MultiAction
    /// Removing from the source is deferred until both lists are saved at once.
    var moving: StepMove?

    init(new name: String) {
        original = nil
        list = MultiAction(name: name, steps: [])
    }

    init(editing original: MultiAction) {
        self.original = original
        list = original
    }

    var name: String {
        get { list.name }
        set { list.name = newValue }
    }

    var steps: [MultiStep] { list.steps }

    /// What saving stores.
    var result: MultiAction {
        var result = list
        result.name = list.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }

    /// Whether closing would lose something.
    var isChanged: Bool { original.map { $0 != result } ?? !steps.isEmpty }
    var canAdd: Bool { steps.count < Self.stepCounts.upperBound }

    // MARK: Steps

    /// The steps before this one. A new step goes before a final move to a folder or page.
    func earlier(than id: UUID?) -> [MultiStep] {
        guard let id else { return Array(steps.prefix(newIndex)) }
        return Array(steps.prefix { $0.id != id })
    }

    private var newIndex: Int {
        steps.last?.command.endsList == true ? steps.count - 1 : steps.count
    }

    /// Replaces the step with the same ID in place, or adds a new one.
    mutating func apply(_ step: MultiStep) {
        if let index = steps.firstIndex(where: { $0.id == step.id }) {
            list.steps[index] = step
        } else if canAdd {
            list.steps.insert(step, at: step.command.endsList ? steps.count : newIndex)
        }
    }

    /// A list can move to a folder or page only once.
    func canDuplicate(_ step: MultiStep) -> Bool { canAdd && !step.command.endsList }

    /// Shortcuts that refer to the original step keep doing so.
    mutating func duplicate(_ id: UUID) {
        guard let index = steps.firstIndex(where: { $0.id == id }), canDuplicate(steps[index]) else { return }
        let step = steps[index]
        list.steps.insert(MultiStep(command: step.command, continueOnFailure: step.continueOnFailure), at: index + 1)
    }

    mutating func remove(_ id: UUID) {
        list.steps.removeAll { $0.id == id }
    }

    mutating func move(from source: IndexSet, to destination: Int) {
        list.steps.move(fromOffsets: source, toOffset: destination)
    }

    func canShift(_ id: UUID, by offset: Int) -> Bool {
        steps.firstIndex { $0.id == id }.map { steps.indices.contains($0 + offset) } ?? false
    }

    /// Moves a step without dragging.
    mutating func shift(_ id: UUID, by offset: Int) {
        guard canShift(id, by: offset), let index = steps.firstIndex(where: { $0.id == id }) else { return }
        list.steps.swapAt(index, index + offset)
    }

    /// The step to select once this one is gone: the one that takes its place, or the new last one.
    func neighbor(ofRemoved id: UUID) -> UUID? {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return nil }
        let rest = steps.filter { $0.id != id }
        return rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id
    }

    /// Where a step is now, for VoiceOver, with the problem that its new place may cause.
    func placement(of id: UUID, title: String, in board: Board) -> String? {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return nil }
        let place = "\(title), \(steps.count)개 중 \(index + 1)번째"
        return stepProblem(at: index, in: board).map { "\(place). \($0.text)" } ?? place
    }

    // MARK: Problems

    /// The first reason not to save. Apps, files and devices that are missing right now are not among them.
    func problem(in board: Board) -> MultiListProblem? {
        let result = self.result
        if result.name.isEmpty { return .missingName }
        for index in steps.indices {
            if let problem = stepProblem(at: index, in: board) { return .step(index: index, problem) }
        }
        if steps.count < Self.stepCounts.lowerBound { return .tooFewSteps }
        if steps.count > Self.stepCounts.upperBound { return .tooManySteps }
        let delayTenths = steps.reduce(0) { sum, step in
            guard case .delay(let tenths) = step.command else { return sum }
            return sum + min(100, max(0, tenths))
        }
        if delayTenths >= Int(MultiRunner.limit * 10) { return .delayLimit }
        guard result.isValid else {
            var renamed = result
            renamed.name = "0"
            return renamed.isValid ? .nameTooLong : .other
        }
        // Only a folder at the end can clash with the keys that run the list.
        if case .folder? = steps.last?.command {
            var trial = board
            do { try trial.saveMulti(result) } catch { return .unreachableFolder }
        }
        return nil
    }

    func stepProblem(at index: Int, in board: Board) -> MultiListProblem.Step? {
        let command = steps[index].command
        if command.endsList, index != steps.count - 1 { return .notLast }
        switch command {
        case .folder(let id): return board.folderName(id) == nil ? .missingFolder : nil
        case .page(let id): return board.pages.contains(id) ? nil : .missingPage
        case .shortcut(let chord, openedBy: let source):
            guard steps.prefix(index).contains(where: { $0.id == source && $0.command.openedAppPath != nil }) else {
                return .missingApp
            }
            return MultiCommand.local(.shortcut(ShortcutBinding(chord: chord)), wait: false).passesAlone ? nil : .invalid
        case .local, .delay, .ha, .discord, .obs: return command.passesAlone ? nil : .invalid
        }
    }

    /// Why a device may not react, as far as the connection can tell. Never blocks saving.
    static func deviceNotice(server: UUID, current: UUID?, ready: Bool, isKnown: Bool) -> String? {
        guard let current else { return "Home Assistant에 연결되지 않아 기기를 확인할 수 없습니다." }
        guard server == current else { return "다른 Home Assistant 서버의 기기입니다. 다시 고르세요." }
        guard ready else { return "Home Assistant 연결을 기다리는 중이라 기기를 확인할 수 없습니다." }
        return isKnown ? nil : "기기를 찾을 수 없습니다. 다시 고르세요."
    }
}

// MARK: - Links

extension TileDraft {
    /// Links a list by its ID, so later edits of the list reach the key. A title suggested for the
    /// replaced list is renewed, but not one the user chose.
    mutating func setMulti(_ list: MultiAction, replacing old: MultiAction?, longPress: Bool) {
        let new = KeyAction.multi(list.id)
        if !longPress, let old, title == old.suggestedTitle, followsTap(new) { title = "" }
        bind(new, longPress: longPress)
        suggest(title: list.suggestedTitle, symbol: MultiAction.symbol)
    }
}

/// One gesture as it was when an editor was opened for it.
struct MultiSlotLink: Equatable {
    let longPress: Bool
    fileprivate let page: UUID
    fileprivate let selection: Int
    fileprivate let revision: Int
    fileprivate let previous: KeyAction?

    @MainActor
    init(longPress: Bool, in model: EditorModel) {
        self.longPress = longPress
        page = model.page
        selection = model.selection
        revision = model.slotRevision
        previous = model.draft.shownAction(longPress: longPress)
    }
}

extension EditorModel {
    /// Links a stored list to the draft, unless the key or its action changed since `link` was taken.
    @discardableResult
    func linkMulti(_ id: UUID, at link: MultiSlotLink) -> Bool {
        guard !readOnly, link == MultiSlotLink(longPress: link.longPress, in: self),
              draft.kind != .back, !(link.longPress && draft.isHoldKey), let list = layout.multi(id) else { return false }
        guard link.previous != .multi(id) else { return true }
        guard linkableMultis.contains(where: { $0.id == id }) else { return false }
        var old: MultiAction?
        if case .multi(let oldID)? = link.previous { old = layout.multi(oldID) }
        var updated = draft
        updated.setMulti(list, replacing: old, longPress: link.longPress)
        draft = updated
        return true
    }

    /// Every saved place that runs the list.
    func multiUsage(_ id: UUID) -> [String] {
        layout.multiReferences(to: id).map { reference in
            let gesture = reference.isLong ? "길게 누르기" : "짧게 누르기"
            return "\(label(for: reference.page)) · \(reference.index + 1)번 키 · \(gesture)"
        }
    }

    /// Lists that a key on this page can run. One that ends in a folder leading back here is left out.
    var linkableMultis: [MultiAction] {
        let blocked = FolderLinks.panels(leadingTo: page, in: layout, drafts: draftEntries)
        return layout.multis.filter { list in
            guard case .folder(let id)? = list.steps.last?.command else { return true }
            return !blocked.contains(id)
        }
    }

    var newMultiName: String {
        let base = "새 다중 동작"
        let names = Set(layout.multis.map(\.name))
        var name = base
        var number = 2
        while names.contains(name) {
            name = "\(base) \(number)"
            number += 1
        }
        return name
    }
}

// MARK: - Shared views

private struct MultiNote: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The places from `multiUsage`. Folders with equal names can make two of them read the same.
private struct MultiUsageLines: View {
    let usage: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(usage.enumerated()), id: \.offset) { item in MultiNote(text: item.element) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Only informs. A sensitive list can be linked and saved like any other.
private struct MultiSensitiveNote: View {
    static let description = "앱 종료, 키 입력, 가전 제어, 마이크·소리 또는 녹화 변경 단계가 있습니다."

    var body: some View {
        Label {
            MultiNote(text: "\(Self.description) 키를 누르면 확인 없이 바로 실행됩니다.",
                      color: .orange)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
        }
    }
}

/// An open list editor.
private struct MultiEditRequest: Identifiable {
    let id = UUID()
    let edit: MultiListEdit
    /// The gesture that gets a new list once it is saved.
    var link: MultiSlotLink?
}

// MARK: - Slot editor

/// Chooses the multi-action of one gesture. ‘없음’ in the action menu unlinks it and keeps the list.
struct MultiTargetEditor: View {
    @ObservedObject var model: EditorModel
    let home: HomeAssistant
    let longPress: Bool
    @State private var request: MultiEditRequest?

    private var current: MultiAction? {
        guard case .multi(let id)? = model.draft.boundAction(longPress: longPress) else { return nil }
        return model.layout.multi(id)
    }

    private var isSaved: Bool {
        guard let current, let entry = model.selectedEntry else { return false }
        return (longPress ? entry.longAction : entry.action) == .multi(current.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            picker
            HStack(spacing: 6) {
                Button("새로 만들기…", action: create)
                if let current {
                    Button("편집…") { request = MultiEditRequest(edit: MultiListEdit(editing: current)) }
                }
            }
            .controlSize(.small)
            if let current { linked(current) }
            MultiNote(text: "잠금 중에는 실행되지 않습니다.")
        }
        .sheet(item: $request) { request in
            MultiListEditor(model: model, home: home, edit: request.edit) { id in
                if let link = request.link { model.linkMulti(id, at: link) }
            }
        }
    }

    /// The current list stays visible even if it could not be chosen again.
    private var choices: [MultiAction] {
        var lists = model.linkableMultis
        if let current, !lists.contains(where: { $0.id == current.id }) { lists.append(current) }
        return lists
    }

    @ViewBuilder private var picker: some View {
        let selected = current
        let choices = self.choices
        if choices.isEmpty {
            MultiNote(text: model.layout.multis.isEmpty ? "아직 다중 동작이 없습니다. 새로 만들면 이 키에 연결됩니다."
                : "이 폴더로 돌아오는 다중 동작은 여기에 연결할 수 없습니다.")
        } else {
            Picker("목록", selection: Binding(get: { selected?.id }, set: { choose($0) })) {
                if selected == nil { Text("다중 동작 선택").tag(nil as UUID?) }
                ForEach(choices) { list in
                    Text("\(list.name) · \(model.layout.multiReferences(to: list.id).count)곳").tag(Optional(list.id))
                }
            }
        }
    }

    @ViewBuilder private func linked(_ list: MultiAction) -> some View {
        let usage = model.multiUsage(list.id)
        Button("여기만 따로 복사") { model.copyMultiHere(longPress: longPress) }
            .controlSize(.small)
            .disabled(!isSaved || model.isDirty)
            .help("이 키만 쓰는 사본을 만들어 연결합니다. 먼저 키를 저장하세요.")
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(list.steps.enumerated()), id: \.element.id) { index, step in
                Text("\(index + 1). \(step.command.multiDetail(in: model.layout, home: home))")
                    .font(.caption)
                    .lineLimit(1)
            }
        }
        if list.sensitive { MultiSensitiveNote() }
        if !isSaved { MultiNote(text: "저장해야 이 키에 연결됩니다.", color: .orange) }
        if !usage.isEmpty {
            DisclosureGroup("쓰는 곳 \(usage.count)곳") { MultiUsageLines(usage: usage) }
                .font(.caption)
        }
        if usage.count > 1 || (!isSaved && !usage.isEmpty) {
            MultiNote(text: "여러 키가 함께 씁니다. 편집하면 모든 곳에 적용됩니다.")
        }
    }

    private func choose(_ id: UUID?) {
        guard let id else { return }
        model.linkMulti(id, at: MultiSlotLink(longPress: longPress, in: model))
    }

    private func create() {
        guard !model.readOnly else { return }
        request = MultiEditRequest(edit: MultiListEdit(new: model.newMultiName),
                                   link: MultiSlotLink(longPress: longPress, in: model))
    }
}

// MARK: - Library

/// All multi-actions of the board, including those that no key runs.
struct MultiLibrarySheet: View {
    @ObservedObject var model: EditorModel
    let home: HomeAssistant
    @Environment(\.dismiss) private var dismiss
    @State private var request: MultiEditRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            list
            Text(model.status.text)
                .font(.caption)
                .foregroundStyle(model.status.kind == .failure ? Color.red : Color.secondary)
                .lineLimit(2)
        }
        .padding(20)
        .frame(width: 620, height: 460)
        .sheet(item: $request) { request in
            MultiListEditor(model: model, home: home, edit: request.edit) { _ in }
        }
    }

    private var header: some View {
        HStack {
            Text("다중 동작 관리").font(.title2.bold())
            Spacer()
            Button {
                request = MultiEditRequest(edit: MultiListEdit(new: model.newMultiName))
            } label: {
                Label("새 다중 동작…", systemImage: "plus")
            }
            .disabled(model.readOnly)
            Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private var list: some View {
        if model.layout.multis.isEmpty {
            ContentUnavailableView("다중 동작 없음", systemImage: MultiAction.symbol,
                                   description: Text("여러 단계를 묶어 두고 키의 ‘입력’ 탭에서 연결하세요."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(model.layout.multis) { item in
                MultiLibraryRow(model: model, item: item) {
                    request = MultiEditRequest(edit: MultiListEdit(editing: item))
                }
            }
        }
    }
}

private struct MultiLibraryRow: View {
    @ObservedObject var model: EditorModel
    let item: MultiAction
    let onEdit: () -> Void
    @State private var confirmingDelete = false

    var body: some View {
        let usage = model.multiUsage(item.id)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: MultiAction.symbol).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).fontWeight(.medium).lineLimit(1)
                    Text("\(item.steps.count)단계").font(.caption).foregroundStyle(.secondary)
                    if item.sensitive {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .help(MultiSensitiveNote.description)
                            .accessibilityLabel("주의할 단계 있음")
                    }
                }
                if usage.isEmpty { MultiNote(text: "사용하지 않음") } else { MultiUsageLines(usage: usage) }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Button("편집…", action: onEdit).accessibilityLabel("편집, \(item.name)")
                Button("삭제", role: .destructive) { confirmingDelete = true }
                    .disabled(!usage.isEmpty)
                    .accessibilityLabel("삭제, \(item.name)")
                    .help(usage.isEmpty ? "다중 동작을 삭제합니다." : "연결된 키가 있어 삭제할 수 없습니다.")
            }
            .controlSize(.small)
            .disabled(model.readOnly)
        }
        .padding(.vertical, 5)
        .confirmationDialog("‘\(item.name)’ 다중 동작을 삭제할까요?", isPresented: $confirmingDelete,
                            titleVisibility: .visible) {
            Button("다중 동작 삭제", role: .destructive) {
                model.deleteMulti(item.id)
                Spoken.status(of: model)
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("키를 편집하면서 아직 저장하지 않은 연결도 사라집니다.")
        }
    }
}

// MARK: - List editor

/// Edits one list as a whole. Runs its steps only in a test that the user starts.
private struct MultiListEditor: View {
    /// An open step sheet. Without a step, it adds a new one.
    private struct StepRequest: Identifiable {
        let id = UUID()
        var step: MultiStep?
    }

    @ObservedObject var model: EditorModel
    let home: HomeAssistant
    let onSaved: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.multiTester) private var tester
    @State private var edit: MultiListEdit
    @State private var request: StepRequest?
    @State private var selection: UUID?
    @State private var failure: String?
    @State private var clipNotice: String?
    @State private var choosingKey: EditorClip?
    @State private var testing = false
    @State private var confirmingClose = false

    init(model: EditorModel, home: HomeAssistant, edit: MultiListEdit, onSaved: @escaping (UUID) -> Void) {
        self.model = model
        self.home = home
        self.onSaved = onSaved
        _edit = State(initialValue: edit)
    }

    var body: some View {
        let problem = edit.problem(in: model.layout)
        let moveProblem = edit.moveProblem(in: model.layout, clipboard: model.clipboard)
        VStack(alignment: .leading, spacing: 12) {
            Text(edit.original == nil ? "새 다중 동작" : "다중 동작 편집").font(.title2.bold())
            TextField("이름", text: $edit.name)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("다중 동작 이름")
            stepHeader
            steps.frame(maxWidth: .infinity, maxHeight: .infinity)
            MultiNote(text: "위에서부터 차례로 실행합니다. 대상이 막혔거나 결과를 알 수 없으면 실패 설정과 관계없이 멈춥니다.")
            if edit.list.sensitive { MultiSensitiveNote() }
            if let move = edit.moving { moveNotice(move) }
            impact
            if let tester {
                Divider()
                MultiTestBar(tester: tester, list: edit.result,
                             canRun: problem == nil && moveProblem == nil && !model.readOnly)
                    .onReceive(tester.$report) { testing = $0?.isRunning == true }
                Divider()
            }
            footer(problem, moveProblem: moveProblem)
        }
        .padding(20)
        .frame(width: 600, height: tester == nil ? 600 : 660)
        .background { ClipKeys(enabled: acceptsClip && choosingKey == nil) { handleClip($0) } }
        .confirmationDialog("붙여 넣을 키 동작을 선택하세요", isPresented: Binding(
            get: { choosingKey != nil }, set: { if !$0 { choosingKey = nil } }
        ), titleVisibility: .visible, presenting: choosingKey) { clip in
            ForEach(model.pasteOptions(for: clip)) { option in
                Button(option.title) { pasteKey(clip, option: option) }
            }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("원본 키는 그대로 두고 한 동작만 복사합니다.")
        }
        .onChange(of: edit) {
            failure = nil
            clipNotice = nil
            tester?.listChanged(to: edit.result)
        }
        .onDisappear { tester?.leave(edit.list.id) }
        .sheet(item: $request) { request in
            MultiStepSheet(step: request.step, earlier: edit.earlier(than: request.step?.id), board: model.layout,
                           home: home, model: model, onApply: { edit.apply($0) })
        }
    }

    private var stepHeader: some View {
        HStack {
            Text("단계 \(edit.steps.count)/\(MultiListEdit.stepCounts.upperBound)").font(.headline)
            Spacer()
            Menu("복사·이동") {
                clipButtons(selection)
                Divider()
                Button("붙여넣기  ⌘V / Ctrl+V") { handleClip(.paste) }
                    .disabled(model.clipboard == nil)
                if case .step(_, _, false)? = model.clipboard {
                    Button("이동하여 붙여넣기  ⌥⌘V") { handleClip(.move) }
                }
            }
            .fixedSize()
            .disabled(!acceptsClip)
            shiftButton("arrow.up", "위로 이동", "⌥⌘↑", by: -1).keyboardShortcut(.upArrow, modifiers: [.command, .option])
            shiftButton("arrow.down", "아래로 이동", "⌥⌘↓", by: 1).keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Button { request = StepRequest() } label: { Label("단계 추가…", systemImage: "plus") }
                .disabled(!edit.canAdd)
                .help(edit.canAdd ? "단계를 추가합니다." : MultiListProblem.tooManySteps.text)
        }
    }

    // MARK: Clipboard

    /// Keep per-row rendering free of console lookups. Check the session again
    /// at the point of use, including after the key choice dialog.
    private var acceptsClip: Bool {
        !testing && tester?.isRunning != true && !model.readOnly && request == nil && !confirmingClose
    }

    private var canUseClipboard: Bool { acceptsClip && model.canUseClipboard }

    @ViewBuilder private func clipButtons(_ id: UUID?) -> some View {
        Button("단계 복사  ⌘C / Ctrl+C") { handleClip(.copy, row: id) }.disabled(id == nil || !acceptsClip)
        Button("단계 잘라내기  ⌘X / Ctrl+X") { handleClip(.cut, row: id) }.disabled(id == nil || !acceptsClip)
    }

    private func clipFailure(_ message: String) {
        failure = message
        clipNotice = nil
        Spoken.say(message)
    }

    private func handleClip(_ command: ClipCommand, row: UUID? = nil) {
        guard acceptsClip, choosingKey == nil else { return }
        guard model.canUseClipboard else { return clipFailure("Mac 잠금을 해제한 뒤 다시 시도하세요.") }
        switch command {
        case .copy, .cut:
            guard let id = row ?? selection else { return clipFailure(MultiPasteProblem.missingStep.text) }
            let cut = command == .cut
            do {
                model.clipboard = try edit.stepClip(id, cut: cut, in: model.layout)
                selection = id
                failure = nil
                let message = cut ? "다른 목록에 붙여 넣고 저장하면 원본에서 이동합니다." : "단계를 복사했습니다. 다른 목록에 붙여 넣으세요."
                clipNotice = message
                Spoken.say(message)
            } catch { clipFailure(error.text) }
        case .paste, .move:
            guard let clip = model.clipboard else { return clipFailure("복사한 키나 단계가 없습니다.") }
            switch clip {
            case .key:
                guard !model.pasteOptions(for: clip).isEmpty else {
                    return clipFailure("붙여 넣을 수 있는 키 동작이 없습니다. 원본과 동작 종류를 확인하세요.")
                }
                choosingKey = clip
            case .step(let source, let id, let cut):
                let move = command == .move || cut
                do {
                    var next = edit
                    let inserted = try next.pasteStep(source, id: id, move: move, in: model.layout)
                    edit = next
                    selection = inserted
                    announce(inserted, in: next)
                } catch { clipFailure(error.text) }
            }
        }
    }

    private func pasteKey(_ clip: EditorClip, option: StepOption) {
        guard canUseClipboard, model.clipboard == clip,
              model.pasteOptions(for: clip).contains(where: { $0.id == option.id && $0.command == option.command }) else {
            return clipFailure("키가 바뀌어 붙여 넣지 않았습니다. 다시 복사하세요.")
        }
        let step = MultiStep(command: option.command)
        do {
            var next = edit
            try next.pasteSteps([step], in: model.layout)
            edit = next
            selection = step.id
            announce(step.id, in: next)
        } catch { clipFailure(error.text) }
    }

    private func moveNotice(_ move: StepMove) -> some View {
        let count = model.multiUsage(move.original.id).count
        let extra = move.inserted.count > 1 ? " 앱 열기는 양쪽에 남습니다." : ""
        return HStack {
            MultiNote(text: "저장하면 ‘\(move.original.name)’(연결 \(count)곳)에서 한 단계를 옮깁니다.\(extra)", color: .orange)
            Spacer()
            Button("원본 유지") { if canUseClipboard { edit.moving = nil } }
                .controlSize(.small)
                .disabled(!acceptsClip)
                .help("이동을 취소하고 이 목록에 남아 있는 단계는 복사본으로 유지합니다.")
        }
    }

    private func shiftButton(_ symbol: String, _ title: String, _ keys: String, by offset: Int) -> some View {
        Button { if let selection { shift(selection, by: offset) } } label: { Image(systemName: symbol) }
            .disabled(!(selection.map { edit.canShift($0, by: offset) } ?? false))
            .help(selection == nil ? "옮길 단계를 먼저 고르세요." : "고른 단계 \(title) (\(keys))")
            .accessibilityLabel("고른 단계 \(title)")
    }

    // MARK: Step actions

    private func shift(_ id: UUID, by offset: Int) {
        guard edit.canShift(id, by: offset) else { return }
        var next = edit
        next.shift(id, by: offset)
        edit = next
        selection = id
        announce(id, in: next)
    }

    private func duplicate(_ id: UUID) {
        var next = edit
        next.duplicate(id)
        guard next != edit, let index = next.steps.firstIndex(where: { $0.id == id }) else { return }
        edit = next
        let copy = next.steps[index + 1].id
        selection = copy
        announce(copy, in: next)
    }

    private func remove(_ id: UUID) {
        guard let index = edit.steps.firstIndex(where: { $0.id == id }) else { return }
        selection = edit.neighbor(ofRemoved: id)
        edit.remove(id)
        Spoken.say("\(index + 1)번 단계를 삭제했습니다.")
    }

    private func announce(_ id: UUID, in edit: MultiListEdit) {
        guard let step = edit.steps.first(where: { $0.id == id }) else { return }
        let title = step.command.multiDetail(in: model.layout, home: home)
        if let text = edit.placement(of: id, title: title, in: model.layout) { Spoken.say(text) }
    }

    /// Keys for the selected row, whose own buttons need the mouse without full keyboard access.
    private func press(_ key: KeyPress) -> KeyPress.Result {
        guard let step = edit.steps.first(where: { $0.id == selection }) else { return .ignored }
        if key.key == .return { request = StepRequest(step: step) } else { remove(step.id) }
        return .handled
    }

    @ViewBuilder private var steps: some View {
        if edit.steps.isEmpty {
            ContentUnavailableView("단계 없음", systemImage: "list.number",
                                   description: Text("앱 열기, 단축키, 기다리기 등을 순서대로 추가하세요."))
                .focusable()
                .accessibilityHint("복사한 키나 단계를 붙여 넣으려면 Command와 V를 누르세요.")
        } else {
            List(selection: $selection) {
                ForEach(Array(edit.steps.enumerated()), id: \.element.id) { index, step in
                    row(step, at: index).tag(step.id)
                }
                .onMove { edit.move(from: $0, to: $1) }
            }
            // Not repeated while held, so that one press never removes several steps.
            .onKeyPress(keys: [.return, .delete, KeyEquivalent("\u{7F}")], phases: .down) { press($0) }
            .accessibilityLabel("단계 순서")
            .accessibilityHint("Return으로 편집, Delete로 삭제합니다.")
        }
    }

    private func row(_ step: MultiStep, at index: Int) -> some View {
        MultiStepRow(home: home, board: model.layout, number: index + 1, step: step, origin: origin(of: step.command),
                     problem: edit.stepProblem(at: index, in: model.layout)?.text, tester: tester,
                     canDuplicate: edit.canDuplicate(step),
                     onEdit: { request = StepRequest(step: step) },
                     onDuplicate: { duplicate(step.id) },
                     onDelete: { remove(step.id) })
            .contextMenu {
                clipButtons(step.id)
                Divider()
                Button("위로 이동") { shift(step.id, by: -1) }.disabled(!edit.canShift(step.id, by: -1))
                Button("아래로 이동") { shift(step.id, by: 1) }.disabled(!edit.canShift(step.id, by: 1))
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(index + 1)번 단계")
            .accessibilityActions {
                if edit.canShift(step.id, by: -1) { Button("위로 이동") { shift(step.id, by: -1) } }
                if edit.canShift(step.id, by: 1) { Button("아래로 이동") { shift(step.id, by: 1) } }
            }
    }

    /// Which step opens the app that gets a shortcut. Only the list can tell.
    private func origin(of command: MultiCommand) -> String? {
        guard case .shortcut(_, openedBy: let source) = command,
              let index = edit.steps.firstIndex(where: { $0.id == source }) else { return nil }
        return "\(index + 1)번 단계에서 연 앱으로 보냄"
    }

    /// Everywhere the saved list already runs, so everywhere that saving changes.
    @ViewBuilder private var impact: some View {
        let usage = edit.original.map { model.multiUsage($0.id) } ?? []
        if !usage.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("저장하면 아래 \(usage.count)곳에 모두 적용됩니다.").font(.caption.weight(.semibold))
                ScrollView(.vertical) { MultiUsageLines(usage: usage) }
                    .frame(height: min(CGFloat(usage.count) * 17, 68))
            }
        }
    }

    private func footer(_ problem: MultiListProblem?, moveProblem: MultiPasteProblem?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let failure {
                MultiNote(text: failure, color: .red)
            } else if let moveProblem {
                MultiNote(text: moveProblem.text, color: .orange)
            } else if let problem {
                MultiNote(text: problem.text, color: problem.isNeutral ? .secondary : .orange)
            } else if let clipNotice {
                MultiNote(text: clipNotice)
            }
            Spacer(minLength: 8)
            Button("취소", role: .cancel) {
                if edit.isChanged { confirmingClose = true } else { close() }
            }
            .keyboardShortcut(.cancelAction)
            .confirmationDialog("바꾼 내용을 버릴까요?", isPresented: $confirmingClose, titleVisibility: .visible) {
                Button("버리기", role: .destructive) { close() }
                Button("계속 편집", role: .cancel) {}
            }
            Button("저장", action: save)
                .buttonStyle(.borderedProminent)
                .disabled(problem != nil || moveProblem != nil || !edit.isChanged || model.readOnly
                          || (edit.moving != nil && !acceptsClip))
                .help(model.readOnly ? "지금은 편집할 수 없습니다."
                      : moveProblem?.text ?? problem?.text ?? (edit.isChanged ? "다중 동작을 저장합니다." : "바뀐 내용이 없습니다."))
        }
    }

    private func save() {
        if edit.moving != nil, !canUseClipboard {
            return clipFailure("이동을 저장할 수 없습니다. 잠금과 편집 상태를 확인하세요.")
        }
        if let problem = edit.moveProblem(in: model.layout, clipboard: model.clipboard) {
            return clipFailure(problem.text)
        }
        let list = edit.result
        guard model.saveMulti(list, replacing: edit.original, moving: edit.moving) else {
            failure = model.status.text
            return Spoken.status(of: model)
        }
        Spoken.status(of: model)
        onSaved(list.id)
        close()
    }

    /// Ends a test at once. The sheet itself disappears only after its animation.
    private func close() {
        tester?.leave(edit.list.id)
        dismiss()
    }
}

private struct MultiStepRow: View {
    @ObservedObject var home: HomeAssistant
    let board: Board
    let number: Int
    let step: MultiStep
    let origin: String?
    let problem: String?
    let tester: MultiTester?
    let canDuplicate: Bool
    let onEdit: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void
    /// The state of an app, file or folder on this Mac. Nil while it is being checked.
    @State private var state: LocalPath.State?

    private var local: LocalAction? {
        if case .local(let action, wait: _) = step.command { action } else { nil }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)").monospacedDigit().foregroundStyle(.secondary).frame(width: 20, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.command.multiDetail(in: board, home: home)).lineLimit(1)
                if let origin { MultiNote(text: origin) }
                MultiNote(text: step.continueOnFailure ? "실패해도 계속" : "실패하면 중지")
                if let problem {
                    MultiNote(text: problem, color: .red)
                } else if let notice {
                    MultiNote(text: notice, color: .orange)
                }
                if let tester { MultiTestLine(tester: tester, step: step.id) }
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                icon("pencil", "단계 편집", onEdit)
                icon("plus.square.on.square", "단계 복제", onDuplicate).disabled(!canDuplicate)
                icon("trash", "단계 삭제", onDelete)
            }
        }
        .padding(.vertical, 4)
        .task(id: local) {
            state = nil
            guard let local, local.path != nil else { return }
            let found = await local.targetState()
            if !Task.isCancelled { state = found }
        }
    }

    private func icon(_ symbol: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.borderless)
            .help(title)
            .accessibilityLabel("\(number)번 \(title)")
    }

    private var notice: String? {
        if let local, let state { return local.kind.notice(for: state) }
        guard case .ha(let server, let entity, _) = step.command else { return nil }
        return MultiListEdit.deviceNotice(server: server, current: home.serverID, ready: home.ready,
                                          isKnown: home.entity(entity) != nil)
    }
}
