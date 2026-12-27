import DeckCore
import SwiftUI
import UniformTypeIdentifiers

/// The left side selects one immutable snapshot. The right side never edits the live board.
struct BackupBrowser: View {
    @ObservedObject var coordinator: BackupCoordinator
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var url: URL?
    @State private var file: BackupRead?
    @State private var password = ""
    @State private var requestPassword = false
    @State private var choice = RestoreOptions()
    @State private var source: BoardRepair.Source?
    @State private var full = false
    @State private var acceptImpact = false
    @State private var preview: RestorePreview?
    @State private var warning: String?
    @State private var busy = false
    @State private var applying = false
    @State private var confirming = false
    @State private var revision = UUID()
    @State private var inspected = UUID()
    @State private var preferencePlans: [BackupPreferenceRepair] = []
    @State private var chosenSetting: BackupPreferenceRepair?
    private var repairing: Bool { model.diagnostic != nil }
    private var enabled: Bool {
        if let repair = preview?.repair {
            if repair.isFull && !full { return false }
            if repair.requiresExpandedConsent && !acceptImpact { return false }
        }
        return !busy && inspected == revision && (chosenSetting != nil || preview?.different == true)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(repairing ? "손상된 배치 복구" : "백업에서 복원").font(.title2.bold())
                Spacer()
                Button("파일에서 열기…", systemImage: "folder") { open() }.disabled(busy)
            }.padding(18)
            Divider()
            HStack(spacing: 0) {
                history.frame(width: 230)
                Divider()
                Form { content }.formStyle(.grouped)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .disabled(busy)
            }
            Divider()
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if let warning {
                    Text(warning).foregroundStyle(.orange).font(.callout)
                    if file != nil, let url {
                        Button("다시 비교") { Task { await load(url, retry: true) } }.disabled(busy)
                    }
                }
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                Button(repairing || chosenSetting != nil ? "복구…" : "복원…") { confirming = true }
                    .buttonStyle(.borderedProminent).disabled(!enabled)
            }.padding(16)
        }
        .frame(width: 745, height: 554)
        .interactiveDismissDisabled(applying)
        .onChange(of: choice) { old, new in
            if old.selection != new.selection {
                choice.display = false
                choice.dynamic = false
                choice.execution = false
            }
            invalidate()
        }
        .onChange(of: full) { source = nil; invalidate() }
        .onChange(of: source) { invalidate() }
        .task(id: revision) { await compare() }
        .task {
            await coordinator.refresh()
            if url == nil, let first = coordinator.status?.entries.first { await load(first.url) }
            while !Task.isCancelled {
                if coordinator.session() != .unlocked { password = ""; dismiss(); return }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
        .alert(repairing || chosenSetting != nil ? "선택한 내용으로 복구할까요?" : "비교한 내용으로 복원할까요?",
               isPresented: $confirming) {
            Button("취소", role: .cancel) {}
            Button("확인 후 적용", role: .destructive) { apply() }
        } message: {
            if let chosenSetting { Text(chosenSetting.summary + "\n손상된 설정 원본을 별도로 보관합니다.") }
            else if let preview {
                Text(preview.summary + (repairing
                     ? "\n손상 원본을 보관하고 확인한 범위만 복구합니다."
                     : "\n먼저 현재 배치를 보호 사본으로 보관합니다."))
            }
        }
    }

    private var history: some View {
        List {
            ForEach(coordinator.status?.entries ?? []) { entry in
                Button {
                    Task { await load(entry.url) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.date.formatted(date: .abbreviated, time: .standard)).fontWeight(.medium)
                        Text(entry.kind == .manual ? "수동" : entry.kind == .automatic ? "자동" : "복원 직전")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(url == entry.url ? Color.accentColor.opacity(0.22) : Color.clear)
            }
        }.listStyle(.sidebar).disabled(busy)
    }

    @ViewBuilder private var content: some View {
        if requestPassword, let url {
            Section("암호로 보호된 백업") {
                SecureField("백업 당시 암호", text: $password)
                Button("열기") { Task { await load(url, retry: true) } }.disabled(password.isEmpty)
            }
        } else if let file {
            Section {
                LabeledContent("백업 시각", value: file.date.formatted(date: .abbreviated, time: .standard))
                if !file.trusted {
                    Label("이 Mac에서 만든 사본으로 확인되지 않았습니다. 잠금 권한과 외부 동작을 다시 지정하세요.",
                          systemImage: "lock.shield").foregroundStyle(.orange)
                }
                Text("로그인 정보, macOS 권한과 키체인은 복원하지 않습니다.").font(.caption)
            }
            if repairing { repairChoices(file.payload.board) }
            else if !preferencePlans.isEmpty {
                Section("손상된 설정부터 복구") {
                    ForEach(preferencePlans) { item in
                        Button { chosenSetting = item } label: {
                            Label(item.summary, systemImage: chosenSetting == item ? "checkmark.circle.fill" : "circle")
                        }
                    }
                }
            } else { normalChoices(file) }
            if let preview {
                Section("적용 전 비교") {
                    Text(preview.summary).textSelection(.enabled)
                    if let repair = preview.repair {
                        if repair.requiresExpandedConsent {
                            if repair.isFull && !full {
                                Text("일부만 복구할 수 없습니다. 배치 전체를 교체하려면 위에서 선택하세요.").foregroundStyle(.orange)
                            } else {
                                Toggle("공유 항목과 정상 키에도 미치는 영향을 확인했습니다", isOn: $acceptImpact)
                            }
                        }
                        if let source = repair.source { sourceInfo(source, file.payload.board) }
                    }
                    if let plan = preview.plan {
                        ForEach(Array(plan.warnings.enumerated()), id: \.offset) { Text($0.element).foregroundStyle(.orange) }
                    }
                    ForEach(Array(preview.targets.enumerated()), id: \.offset) { Text($0.element).foregroundStyle(.orange) }
                }
                if let plan = preview.plan, file.trusted {
                    grants("잠금 중 키 표시", plan.displayChanges, $choice.display)
                    grants("잠금 중 동적 정보", plan.dynamicChanges, $choice.dynamic)
                    grants("잠금 중 동작 실행", plan.executionChanges, $choice.execution)
                }
            }
        } else {
            Section { Text("왼쪽에서 백업을 선택하거나 저장한 백업 파일을 열어 주세요.") }
        }
    }

    @ViewBuilder private func normalChoices(_ file: BackupRead) -> some View {
        let board = file.payload.board
        Section("배치") {
            Picker("적용 방식", selection: $choice.scope) {
                ForEach(RestoreOptions.Scope.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented)
            if choice.scope == .selected {
                ForEach(board.pages, id: \.self) { id in
                    Toggle(board.pageLabel(id), isOn: membership(id, in: $choice.pages))
                }
            }
        }
        Section("일반 설정 · 선택한 항목만 적용") {
            ForEach(BackupGeneral.Group.allCases, id: \.self) { group in
                Toggle(isOn: membership(group, in: $choice.groups)) {
                    VStack(alignment: .leading) {
                        Text(group.rawValue)
                        Text(BackupGeneral(coordinator.defaults).label(group) + " → " + file.payload.settings.label(group))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Text("로그인 시 실행 등록은 이 Mac의 시작 설정에서 따로 확인하세요.").font(.caption)
        }
    }

    @ViewBuilder private func grants(_ title: String, _ items: [String], _ binding: Binding<Bool>) -> some View {
        if !items.isEmpty || binding.wrappedValue {
            Section {
                Toggle(title + " 확대 허용", isOn: binding)
                if !items.isEmpty { Text(items.joined(separator: "\n")).font(.caption) }
            }
        }
    }

    @ViewBuilder private func repairChoices(_ board: Board) -> some View {
        Section("복구 범위") {
            Toggle("배치 전체 교체", isOn: $full)
            if !full && (preview?.repair?.requiresSource == true || source != nil) {
                Text("동일한 버튼인지 확인되지 않았습니다. 손상된 위치에 넣을 키를 직접 고르세요.").foregroundStyle(.orange)
                Picker("백업 키", selection: $source) {
                    Text("직접 선택").tag(BoardRepair.Source?.none)
                    ForEach(board.pages + board.folderIDs, id: \.self) { panel in
                        ForEach(Array(board.slots(panel).enumerated()), id: \.offset) { index, key in
                            if let key, key.kind != .back {
                                Text("\(board.pageLabel(panel)) · \(index + 1)번 \(key.tile.title)")
                                    .tag(Optional(BoardRepair.Source(panel: panel, index: index)))
                            }
                        }
                    }
                }
            }
        }
    }

    private func sourceInfo(_ source: BoardRepair.Source, _ board: Board) -> some View {
        let entry = board.slots(source.panel)[source.index]
        func label(_ action: KeyAction?) -> String {
            switch action {
            case .folder(let id): board.pageLabel(id)
            case .multi(let id): board.multi(id)?.name ?? "다중 동작"
            case .local(let action): MultiCommand.title(action, wait: false)
            case .ha(let target): target.entityID
            case .some(let value): model.summary(of: value)
            case .none: "없음"
            }
        }
        return Text("백업 위치 · \(board.pageLabel(source.panel)) \(source.index + 1)번\n기본 입력 · \(label(entry?.action))\n길게 누르기 · \(label(entry?.longAction))")
    }

    private func membership<T: Hashable>(_ id: T, in set: Binding<Set<T>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(id) }, set: { include in
            if include { set.wrappedValue.insert(id) } else { set.wrappedValue.remove(id) }
        })
    }

    private func open() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "coladeckbackup") ?? .data]
        if panel.runModal() == .OK, let url = panel.url { Task { await load(url) } }
    }

    private func invalidate() { preview = nil; acceptImpact = false; revision = UUID() }

    private func load(_ url: URL, retry: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if !retry { password = "" }
        self.url = url
        warning = nil
        file = nil
        preferencePlans = []
        chosenSetting = nil
        requestPassword = false
        full = false
        choice = RestoreOptions()
        source = nil
        invalidate()
        do {
            let loaded = try await coordinator.read(url, password: password)
            guard coordinator.session() == .unlocked else { return }
            file = loaded
            invalidate()
        } catch BackupArchiveError.password { requestPassword = true; warning = "백업 암호를 확인하세요." }
        catch BackupArchiveError.keychain { requestPassword = true; warning = "키체인 대신 암호를 직접 입력하세요." }
        catch BackupProblem.password { requestPassword = true }
        catch { warning = "백업을 읽을 수 없습니다. 파일과 다운로드 상태를 확인하세요." }
    }

    private func compare() async {
        guard let file, let url else { return }
        let id = revision
        let before = BackupPayload(board: model.layout, settings: BackupGeneral(coordinator.defaults))
        let store = model.store, repair = repairing, options = choice, selected = source, replace = full
        do {
            warning = nil
            preferencePlans = repair ? [] : try BackupPreferenceRepair.plans(defaults: coordinator.defaults, from: file.payload.settings)
            if !preferencePlans.isEmpty { inspected = id; return }
            let result = try await Task.detached(priority: .userInitiated) {
                var item = try repair
                    ? RestorePreview.damaged(url: url, file: file, before: before, store: store, source: selected, full: replace)
                    : RestorePreview.normal(url: url, file: file, before: before, choice: options)
                item.targets = item.targetWarnings()
                return item
            }.value
            guard revision == id, !Task.isCancelled else { return }
            preview = result
            inspected = id
        } catch {
            guard revision == id else { return }
            warning = "이 범위로는 복원할 수 없습니다. 백업과 참조 대상을 확인하세요."
        }
    }

    private func apply() {
        guard enabled else { return }
        busy = true
        applying = true
        Task {
            defer { busy = false; applying = false }
            do {
                if let chosenSetting, let file, let url {
                    try await coordinator.fixSetting(chosenSetting, file: file, url: url, password: password, model: model)
                } else if let preview {
                    try await coordinator.apply(preview, to: model, password: password)
                } else { return }
                dismiss()
            } catch {
                inspected = UUID()
                warning = (error as? BackupProblem)?.errorDescription ?? "복원에 실패했습니다. 원본과 백업을 다시 확인하세요."
            }
        }
    }
}
